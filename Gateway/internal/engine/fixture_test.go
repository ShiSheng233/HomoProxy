//go:build with_gvisor

package engine

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/sagernet/gvisor/pkg/buffer"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/certificate"
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/adapter/inbound"
	"github.com/sagernet/sing-box/adapter/outbound"
	boxService "github.com/sagernet/sing-box/adapter/service"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport/hosts"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/protocol/group"
	boxTun "github.com/sagernet/sing-box/protocol/tun"
	tun "github.com/sagernet/sing-tun"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

const fixtureConfig = `{
	"log":{"disabled":true},
	"dns":{"servers":[{"type":"hosts","tag":"static","path":"/dev/null",
		"predefined":{"printer.home.test":["192.168.1.100","fd00:1::100"]}}],"final":"static"},
	"inbounds":[{"type":"tun","tag":"gateway","stack":"gvisor","mtu":1500,
		"address":["192.168.1.2/24","fd00:1::2/64"],"auto_route":false,"dns_mode":"disabled"}],
	"outbounds":[{"type":"selector","tag":"proxy","outbounds":["alpha","beta"],"default":"alpha"},
		{"type":"direct","tag":"alpha"},{"type":"direct","tag":"beta"}],
	"route":{"default_interface":"memory-lan","final":"proxy","rules":[
		{"port":53,"action":"hijack-dns"},
		{"source_ip_cidr":["192.168.1.11/32","fd00:1::11/128"],"action":"route","outbound":"beta"}
	]}
}`

// No TUN device, real NIC, listener, DNS resolver or remote node is used.
// Only the two echo outbounds can be dialed by this instance of sing-box.
func isolatedHost() host {
	return host{
		context: func(p *platform) context.Context {
			in := inbound.NewRegistry()
			boxTun.RegisterInbound(in)
			out := outbound.NewRegistry()
			group.RegisterSelector(out)
			// Use valid profile syntax for the selector comparison. The real
			// direct dialer is never registered in this test environment.
			outbound.Register(out, "direct", func(_ context.Context, _ adapter.Router, _ log.ContextLogger, tag string, _ struct{}) (adapter.Outbound, error) {
				return &echoOutbound{Adapter: outbound.NewAdapter("echo", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil)}, nil
			})
			resolvers := dns.NewTransportRegistry()
			hosts.RegisterTransport(resolvers)
			ctx := box.Context(context.Background(), in, out, endpoint.NewRegistry(), resolvers, boxService.NewRegistry(), certificate.NewRegistry())
			return service.ContextWith[adapter.PlatformInterface](ctx, p)
		},
		lookup: func(name string) (*net.Interface, error) {
			if name != "memory-lan" {
				return nil, errors.New("no such in-memory interface")
			}
			return &net.Interface{Name: name, MTU: 1500, Index: 1, Flags: net.FlagUp | net.FlagRunning | net.FlagBroadcast}, nil
		},
	}
}

type echoOutbound struct {
	outbound.Adapter
	dial func(context.Context, M.Socksaddr) (net.Conn, error)
}

func (o *echoOutbound) DialContext(ctx context.Context, _ string, addr M.Socksaddr) (net.Conn, error) {
	if o.dial != nil {
		return o.dial(ctx, addr)
	}
	local, remote := net.Pipe()
	go func() {
		stop := context.AfterFunc(ctx, func() { _ = remote.Close() })
		defer stop()
		defer remote.Close()
		buf := make([]byte, 65535)
		for {
			n, err := remote.Read(buf)
			if err != nil {
				return
			}
			if _, err := remote.Write(buf[:n]); err != nil {
				return
			}
		}
	}()
	return local, nil
}

func (o *echoOutbound) ListenPacket(ctx context.Context, addr M.Socksaddr) (net.PacketConn, error) {
	conn, err := o.DialContext(ctx, N.NetworkUDP, addr)
	if err != nil {
		return nil, err
	}
	return &echoPacketConn{Conn: conn, peer: addr.UDPAddr()}, nil
}

// net.Pipe transfers a single write to a pending read when the buffer fits.
type echoPacketConn struct {
	net.Conn
	peer net.Addr
}

func (c *echoPacketConn) WriteTo(payload []byte, addr net.Addr) (int, error) {
	if addr.String() != c.peer.String() {
		return 0, errors.New("unexpected datagram destination")
	}
	return c.Write(payload)
}

func (c *echoPacketConn) ReadFrom(payload []byte) (int, net.Addr, error) {
	n, err := c.Read(payload)
	return n, c.peer, err
}

// The single-source fixture only exists in isolated compatibility tests.
func NewPacketFlow(writer func([]byte) error) *Engine {
	return &Engine{host: isolatedHost(), write: writer, local: true}
}

type fixture struct {
	*Engine
	client *stack.Stack
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	return newPacketFixture(t, New, fixtureConfig)
}

func newPacketFixture(t *testing.T, create func(func([]byte) error) *Engine, config string) *fixture {
	t.Helper()
	return newWiredFixture(t, create, config, (*Engine).Input)
}

// Tests can insert an Ethernet link on the client-to-engine path.
func newWiredFixture(t *testing.T, create func(func([]byte) error) *Engine, config string, deliver func(*Engine, []byte) error) *fixture {
	t.Helper()
	link := channel.New(256, 1500, "")
	client, err := tun.NewGVisorStack(link)
	if err != nil {
		t.Fatal(err)
	}
	e := create(func(ip []byte) error {
		proto := header.IPv4ProtocolNumber
		if ip[0]>>4 == 6 {
			proto = header.IPv6ProtocolNumber
		}
		pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(ip)})
		defer pkt.DecRef()
		link.InjectInbound(proto, pkt)
		return nil
	})
	e.host = isolatedHost()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			pkt := link.ReadContext(ctx)
			if pkt == nil {
				return
			}
			view := pkt.ToView()
			pkt.DecRef()
			_ = deliver(e, view.AsSlice())
			view.Release()
		}
	}()
	t.Cleanup(func() {
		cancel()
		<-done
		if err := e.Close(); err != nil {
			t.Errorf("close: %v", err)
		}
		client.Close()
		link.Close()
	})
	if err := e.StartOrReload(config); err != nil {
		t.Fatal(err)
	}
	return &fixture{Engine: e, client: client}
}

func (f *fixture) dial(t *testing.T, network, source, destination string, port uint16) net.Conn {
	t.Helper()
	src, dst := netip.MustParseAddr(source), netip.MustParseAddr(destination)
	protocol := header.IPv4ProtocolNumber
	if src.Is6() {
		protocol = header.IPv6ProtocolNumber
	}
	local := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tun.AddressFromAddr(src)}
	remote := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tun.AddressFromAddr(dst), Port: port}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	var conn net.Conn
	var err error
	if network == N.NetworkTCP {
		conn, err = gonet.DialTCPWithBind(ctx, f.client, local, remote, protocol)
	} else {
		conn, err = gonet.DialUDP(f.client, &local, &remote, protocol)
	}
	if err != nil {
		t.Fatalf("dial %s from %s to %s: %v", network, source, destination, err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	if err := conn.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	return conn
}
