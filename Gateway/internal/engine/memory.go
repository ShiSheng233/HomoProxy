package engine

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"

	"github.com/sagernet/gvisor/pkg/buffer"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	tun "github.com/sagernet/sing-tun"
)

var ErrInvalidPacket = errors.New("expected a unicast IPv4 or IPv6 packet")

// This is the Go-level GVisorTun contract. No file descriptor or Ethernet
// peer is shared between clients. The VM layer owns ARP, NDP and MAC lookup.
type memoryTun struct {
	name      string
	owner     *Engine
	link      *packetLink
	broadcast netip.Addr
	neighbors *neighborMonitor
	ingress   sync.Mutex
	egress    sync.RWMutex
	closed    bool
}

// gVisor calls WritePackets for TCP and ordinary UDP. sing-tun also calls
// WritePacket directly for DNS and pre-match replies. Both use the same sink.
type packetLink struct {
	*channel.Endpoint
	dev *memoryTun
}

func newMemoryTun(opts *tun.Options, owner *Engine) *memoryTun {
	dev := &memoryTun{name: opts.Name, owner: owner, broadcast: tun.BroadcastAddr(opts.Inet4Address)}
	dev.link = &packetLink{Endpoint: channel.New(0, opts.MTU, ""), dev: dev}
	return dev
}

func (d *memoryTun) NewEndpoint() (stack.LinkEndpoint, stack.NICOptions, error) {
	return d.link, stack.NICOptions{}, nil
}

func (d *memoryTun) Name() (string, error) { return d.name, nil }

func (d *memoryTun) Start() error {
	if !d.link.IsAttached() {
		return errors.New("sing-box did not attach its IP stack to the LAN")
	}
	return nil
}

// A memory link is push-only and never owns the system routing table.
func (*memoryTun) Read([]byte) (int, error)             { return 0, errors.ErrUnsupported }
func (*memoryTun) UpdateRouteOptions(tun.Options) error { return errors.ErrUnsupported }

func (d *memoryTun) inject(data []byte) error {
	if len(data) == 0 {
		return ErrInvalidPacket
	}
	var proto tcpip.NetworkProtocolNumber
	var src, dst netip.Addr
	switch data[0] >> 4 {
	case 4:
		ip := header.IPv4(data)
		if !ip.IsValid(len(data)) {
			return ErrInvalidPacket
		}
		proto = header.IPv4ProtocolNumber
		src = netip.AddrFrom4(ip.SourceAddress().As4())
		dst = netip.AddrFrom4(ip.DestinationAddress().As4())
		data = data[:ip.TotalLength()]
	case 6:
		ip := header.IPv6(data)
		if !ip.IsValid(len(data)) {
			return ErrInvalidPacket
		}
		proto = header.IPv6ProtocolNumber
		src = netip.AddrFrom16(ip.SourceAddress().As16())
		dst = netip.AddrFrom16(ip.DestinationAddress().As16())
		data = data[:header.IPv6MinimumSize+int(ip.PayloadLength())]
	default:
		return ErrInvalidPacket
	}
	// The upstream link filter writes non-unicast input straight back. Such
	// traffic belongs to the LAN service, never to this routed packet path.
	if !src.IsGlobalUnicast() || !dst.IsGlobalUnicast() || dst == d.broadcast || src == d.broadcast ||
		src.Is4In6() || dst.Is4In6() || len(data) > int(d.link.MTU()) {
		return ErrInvalidPacket
	}
	// The forwarding dispatcher assumes one receiver per queue. Serialize
	// ingestion even if the VM driver delivers multiple concurrent batches.
	d.ingress.Lock()
	defer d.ingress.Unlock()
	if d.closed {
		return net.ErrClosed
	}
	// sing-box can infer a MAC from an unknown IPv6 EUI-64 address. Only
	// Ethernet owners confirmed by the gateway may reach its resolver.
	if d.neighbors != nil && !d.neighbors.known(src) {
		return ErrInvalidPacket
	}
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(data)})
	defer pkt.DecRef()
	pkt.NetworkProtocolNumber = proto
	d.link.InjectInbound(proto, pkt)
	return nil
}

func (d *memoryTun) Write(data []byte) (int, error) {
	d.egress.RLock()
	defer d.egress.RUnlock()
	if d.closed {
		return 0, net.ErrClosed
	}
	if err := d.owner.write(data); err != nil {
		return 0, d.owner.fail(fmt.Errorf("write LAN reply: %w", err))
	}
	return len(data), nil
}

func (d *memoryTun) WritePacket(packet *stack.PacketBuffer) (int, error) {
	view := packet.ToView()
	defer view.Release()
	return d.Write(view.AsSlice())
}

func (l *packetLink) WritePackets(packets stack.PacketBufferList) (int, tcpip.Error) {
	for n, packet := range packets.AsSlice() {
		if _, err := l.dev.WritePacket(packet); err != nil {
			if errors.Is(err, net.ErrClosed) {
				return n, &tcpip.ErrClosedForSend{}
			}
			return n, &tcpip.ErrNoBufferSpace{}
		}
	}
	return packets.Len(), nil
}

func (d *memoryTun) retire() {
	d.ingress.Lock()
	d.egress.Lock()
	d.closed = true
	d.egress.Unlock()
	d.ingress.Unlock()
}

func (d *memoryTun) Close() error {
	d.retire()
	d.link.Close()
	return nil
}
