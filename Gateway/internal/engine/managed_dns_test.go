//go:build with_gvisor

package engine

import (
	"context"
	"encoding/binary"
	"io"
	"net/netip"
	"slices"
	"strings"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	boxjson "github.com/sagernet/sing/common/json"
)

const fileDNSConfig = `{
	"dns":{"servers":[{"type":"hosts","tag":"static","predefined":{"printer.home.test":"192.168.1.100"}}]},
	"outbounds":[{"type":"direct","tag":"ordinary"},{"type":"direct","tag":"chosen"}],
	"route":{"find_neighbor":true,"rules":[{"port":8443,"outbound":"chosen"}],"final":"ordinary"}
}`

func fileDNSSettings() *pb.Settings {
	return &pb.Settings{Port: "en99", Vm: "192.168.1.2", Host: "192.168.1.9", Router: "192.168.1.1",
		Dns: "192.168.1.1", Prefix: 24, Ipv6: true, Devices: map[string]*pb.Policy{clientA: {Managed: true}}}
}

func TestFileDNSStandaloneNeighborMode(t *testing.T) {
	f := newFixture(t)
	c := fileDNSSettings()
	c.Vm, c.Dns = "", "2001:db8::53"
	in := profile.Input{Local: true, FileRouting: true}
	raw, book, err := profile.BuildTraced(c, fileDNSConfig, in)
	if err != nil {
		t.Fatal(err)
	}
	config := strings.Replace(raw, "en99", "memory-lan", 1)
	if err := f.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	if len(book.Neighbors) != 0 || len(book.LocalSources) != 2 || f.active.Load().core.Router().NeighborResolver() == nil {
		t.Fatal("standalone neighbor policy was not configured")
	}
	echo(t, f.dial(t, "udp", book.LocalSources[0], "192.0.2.8", 8443), []byte("Mac IPv4"))
	echo(t, f.dial(t, "udp", book.LocalSources[1], "2001:db8::8", 8443), []byte("Mac IPv6"))
	book.Neighbors = map[string]string{"2001:db8::1": clientA}
	if err := f.StartTraced(config, book); err == nil {
		t.Fatal("standalone tunnel accepted a household source")
	}
	book.Neighbors = nil
	book.LocalSources[0] = "192.168.1.12"
	if err := f.StartTraced(config, book); err == nil {
		t.Fatal("standalone tunnel accepted mismatched local sources")
	}
}

func TestFileDNSAddressesAreLimitedToTheCurrentMode(t *testing.T) {
	addr := netip.MustParseAddr
	for _, tc := range []struct {
		local, shared, ipv6 bool
		want                []netip.Addr
	}{
		{true, false, true, []netip.Addr{addr("172.19.0.2"), addr("fdfe:dcba:9876::2")}},
		{true, false, false, []netip.Addr{addr("172.19.0.2"), addr("fdfe:dcba:9876::2")}},
		{false, false, true, []netip.Addr{addr("192.168.1.2"), addr("fd00:1::53")}},
		{false, true, false, []netip.Addr{addr("172.19.0.2"), addr("fdfe:dcba:9876::2"), addr("192.168.1.2")}},
		{false, true, true, []netip.Addr{addr("172.19.0.2"), addr("fdfe:dcba:9876::2"), addr("192.168.1.2"), addr("fd00:1::53")}},
	} {
		c := fileDNSSettings()
		c.Ipv6 = tc.ipv6
		raw, book, err := profile.BuildTraced(c, fileDNSConfig, profile.Input{
			FileRouting: true, Local: tc.local, Shared: tc.shared, DNS6: addr("fd00:1::53"),
		})
		if err != nil {
			t.Fatal(err)
		}
		opts, err := boxjson.UnmarshalExtendedContext[option.Options](include.Context(context.Background()), []byte(raw))
		if err != nil {
			t.Fatal(err)
		}
		in := opts.Inbounds[0].Options.(*option.TunInboundOptions)
		if !slices.Equal(in.DNSAddress, tc.want) || len(opts.Route.Rules) != 1 || len(book.Rules) != 1 ||
			book.Rules[0].Kind != "profile" || book.Rules[0].Number != 1 {
			t.Fatalf("changed native rules or selected wrong resolver addresses %v", in.DNSAddress)
		}
		if err := appendManagedDNS(&opts); err != nil || len(opts.Route.Rules) != 2 {
			t.Fatalf("runtime fallback: %v", err)
		}
		in.DNSAddress = []netip.Addr{addr("192.0.2.53")}
		if err := appendManagedDNS(&opts); err == nil {
			t.Fatal("external DNS destination accepted as an internal service")
		}
	}
}

func TestFileDNSFallbackWithSharedCore(t *testing.T) {
	f := newFixture(t)
	ip := netip.MustParseAddr
	in := profile.Input{FileRouting: true, Shared: true, DNS6: ip("fd00:1::53"),
		Sources: map[string][]netip.Addr{clientA: {ip("192.168.1.10"), ip("fd00:1::10")}}}
	install := func(raw string) {
		t.Helper()
		config, book, err := profile.BuildTraced(fileDNSSettings(), raw, in)
		if err != nil {
			t.Fatal(err)
		}
		// Swap only the simulated port. No host dialer or real DNS transport
		// is registered in this fixture.
		if err := f.StartTraced(strings.Replace(config, "en99", "memory-lan", 1), book); err != nil {
			t.Fatal(err)
		}
	}
	install(fileDNSConfig)
	current := f.active.Load()
	resolver := current.core.Router().NeighborResolver()
	if resolver == nil || current.routes.count != 1 || len(current.core.Router().Rules()) != 2 {
		t.Fatal("native find_neighbor or rule provenance lost")
	}
	if mac, ok := resolver.LookupMAC(ip("192.168.1.10")); !ok || mac.String() != clientA {
		t.Fatal("file-only neighbor lookup did not receive the household table")
	}
	for _, pair := range [][2]string{
		{"192.168.1.10", "192.168.1.2"}, {"fd00:1::10", "fd00:1::53"},
		{"172.19.0.1", "172.19.0.2"}, {"fdfe:dcba:9876::1", "fdfe:dcba:9876::2"},
	} {
		for _, network := range []string{"tcp", "udp"} {
			conn := f.dial(t, network, pair[0], pair[1], 53)
			msg := new(dns.Msg).SetQuestion("printer.home.test.", dns.TypeA)
			query, err := msg.Pack()
			if err != nil {
				t.Fatal(err)
			}
			if network == "tcp" {
				query = append(binary.BigEndian.AppendUint16(nil, uint16(len(query))), query...)
			}
			if _, err := conn.Write(query); err != nil {
				t.Fatal(err)
			}
			var packet []byte
			if network == "tcp" {
				var n uint16
				if err := binary.Read(conn, binary.BigEndian, &n); err != nil {
					t.Fatal(err)
				}
				packet = make([]byte, n)
				if _, err := io.ReadFull(conn, packet); err != nil {
					t.Fatal(err)
				}
			} else {
				packet = make([]byte, 2048)
				n, err := conn.Read(packet)
				if err != nil {
					t.Fatal(err)
				}
				packet = packet[:n]
			}
			var answer dns.Msg
			if err := answer.Unpack(packet); err != nil || !answer.Response || answer.Id != msg.Id ||
				len(answer.Answer) != 1 || !strings.HasSuffix(answer.Answer[0].String(), "192.168.1.100") {
				t.Fatalf("unexpected %s DNS response at %s", network, pair[1])
			}
		}
	}
	if len(f.Snapshot().Connections) != 0 {
		t.Fatal("virtual DNS request escaped to an outbound")
	}
	// Neither an external DNS address nor a non-DNS port on the virtual
	// server is eligible for interception by the fallback.
	for _, network := range []string{"tcp", "udp"} {
		echo(t, f.dial(t, network, "192.168.1.10", "192.0.2.53", 53), []byte("ordinary"))
		if f.Snapshot().Connections[0].Outbound != "ordinary" {
			t.Fatal("external DNS bypassed the file")
		}
	}
	echo(t, f.dial(t, "tcp", "172.19.0.1", "172.19.0.2", 8443), []byte("other port"))
	if c := f.Snapshot().Connections[0]; c.Outbound != "chosen" || c.Trace.GetIndex() != 1 {
		t.Fatal("other port or rule index consumed by DNS fallback")
	}
	install(strings.Replace(fileDNSConfig, "8443", "53", 1))
	echo(t, f.dial(t, "udp", "192.168.1.10", "192.168.1.2", 53), []byte("explicit policy"))
	if c := f.Snapshot().Connections[0]; c.Outbound != "chosen" || c.Trace.GetIndex() != 1 || c.Trace.GetRule().GetKind() != "profile" {
		t.Fatal("file rule did not precede the service fallback")
	}
}
