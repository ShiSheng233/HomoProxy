//go:build with_gvisor

package engine

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport/hosts"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/service"
)

// sing-box starts its 300 ms sniff deadline before the simulated TCP
// handshake finishes. Race instrumentation can consume that window before
// the HTTP Host header arrives. Only this fixture needs a longer deadline.
func coexistenceConfig(t *testing.T, compiled string) string {
	t.Helper()
	var doc map[string]any
	if err := json.Unmarshal([]byte(compiled), &doc); err != nil {
		t.Fatal(err)
	}
	route, _ := doc["route"].(map[string]any)
	rules, _ := route["rules"].([]any)
	var sniff map[string]any
	for _, raw := range rules {
		rule, _ := raw.(map[string]any)
		if rule["action"] == "sniff" {
			if sniff != nil {
				t.Fatal("expected a single sniff action in the coexistence fixture")
			}
			sniff = rule
		}
	}
	if sniff == nil {
		t.Fatal("missing sniff action in the compiled profile")
	}
	sniff["timeout"] = "2s"
	data, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// Send authenticated Mac and household traffic into one running core. The
// only protocol registrations in this fixture are a local TUN
// stack, memory-only echo outbounds and static DNS. No real resolver or NIC.
func TestCompiledHouseholdAndMacTogether(t *testing.T) {
	const raw = `{
        "outbounds":[{"type":"selector","tag":"media","outbounds":["one","two"]},
        {"type":"direct","tag":"one"},{"type":"direct","tag":"two"}],
        "route":{"final":"one"}
    }`
	cfg := &pb.Settings{
		Port: "en99", Prefix: 24, Host: "192.168.1.9", Router: "192.168.1.1", Vm: "192.168.1.2", Dns: "192.168.1.1", Ipv6: true,
		Devices: map[string]*pb.Policy{
			clientA: {Managed: true, Outbound: "media"}, clientB: {Managed: true},
		},
		Selections: map[string]string{"media": "two"},
		Rules: []*pb.Rule{
			{Mac: "local", Kind: "domain_suffix", Value: "video.example", Outbound: "one"},
			{Mac: clientB, Kind: "domain_suffix", Value: "video.example", Outbound: "two"},
		},
	}
	ip := netip.MustParseAddr
	home := newFixture(t)
	{
		f := home
		base := isolatedHost()
		f.host.context = func(p *platform) context.Context {
			ctx := base.context(p)
			registry := service.FromContext[adapter.DNSTransportRegistry](ctx).(*dns.TransportRegistry)
			dns.RegisterTransport[option.RemoteDNSServerOptions](registry, "udp", func(ctx context.Context, l log.ContextLogger, tag string, _ option.RemoteDNSServerOptions) (adapter.DNSTransport, error) {
				return hosts.NewTransport(ctx, l, tag, option.HostsDNSServerOptions{Path: []string{"/dev/null"}})
			})
			return ctx
		}
		f.host.lookup = func(name string) (*net.Interface, error) {
			if name != "en99" {
				return nil, errors.New("unexpected egress")
			}
			return &net.Interface{Index: 99, Name: name, MTU: 1500, Flags: net.FlagUp | net.FlagRunning | net.FlagBroadcast}, nil
		}
		f.host.describe = func(n net.Interface) (control.Interface, error) {
			return control.InterfaceFromNetAddrs(n, []netip.Prefix{netip.MustParsePrefix("192.168.1.9/24")}), nil
		}
	}
	in := profile.Input{Shared: true, DNS6: ip("fd00:1::53"), DynamicNeighbors: true,
		Sources: map[string][]netip.Addr{clientA: {ip("192.168.1.10")}}}
	apply := func() {
		t.Helper()
		config, book, err := profile.BuildTraced(cfg, raw, in)
		if err != nil {
			t.Fatal(err)
		}
		if len(book.LocalSources) != 2 || book.LocalSources[0] != "172.19.0.1" || book.LocalSources[1] != "fdfe:dcba:9876::1" {
			t.Fatal("local sources missing from the shared profile")
		}
		if err = home.StartTraced(coexistenceConfig(t, config), book); err != nil {
			t.Fatal(err)
		}
	}
	apply()
	worker := home.active.Load()
	if !worker.core.Router().NeedFindNeighbor() {
		t.Fatal("household identities unavailable in shared mode")
	}
	payload := []byte("GET / HTTP/1.1\r\nHost: video.example\r\n\r\n")
	verify := func(src, dst, tag, kind, owner string) net.Conn {
		t.Helper()
		conn := home.dial(t, "tcp", src, dst, 80)
		echo(t, conn, payload)
		s := home.Snapshot()
		if len(s.Connections) == 0 {
			t.Fatal("no recorded flow")
		}
		record := s.Connections[0]
		if record.Domain != "video.example" {
			t.Fatalf("HTTP domain from %s: got %q, want %q (outbound %q)", src, record.Domain, "video.example", record.Outbound)
		}
		rule := record.Trace.GetRule()
		if record.Outbound != tag || rule.GetKind() != kind || rule.GetMac() != owner {
			t.Fatalf("route from %s: got outbound=%q rule=%q owner=%q, want outbound=%q rule=%q owner=%q",
				src, record.Outbound, rule.GetKind(), rule.GetMac(), tag, kind, owner)
		}
		return conn
	}
	tv := verify("192.168.1.10", "203.0.113.8", "two", "device", clientA)
	laptop := verify("172.19.0.1", "203.0.113.8", "one", "exception", "local")
	laptop6 := verify("fdfe:dcba:9876::1", "2001:db8:2::8", "one", "exception", "local")
	in.Sources[clientB] = []netip.Addr{ip("2001:db8:1::55")}
	apply()
	phone := verify("2001:db8:1::55", "2001:db8:2::8", "two", "exception", clientB)
	cfg.Selections["media"] = "one"
	apply()
	if home.active.Load() != worker {
		t.Fatal("live update replaced an engine")
	}
	verify("192.168.1.10", "203.0.113.9", "one", "device", clientA)
	for _, conn := range []net.Conn{tv, phone, laptop, laptop6} {
		if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
			t.Fatal(err)
		}
		echo(t, conn, []byte("still connected"))
	}
	if history := home.Snapshot().Connections; len(history) != 5 || history[4].Outbound != "two" ||
		len(history[4].Trace.Hops) != 1 || history[4].Trace.Hops[0].Selected != "two" {
		t.Fatalf("historical group decision changed: %v", history)
	}
	// Switching to a file without a MAC rule removes the lookup table
	// without removing the household's packet source from the daemon.
	in.FileRouting = true
	config, book, err := profile.BuildTraced(cfg, raw, in)
	if err != nil || len(book.GetRules()) != 0 || len(book.GetNeighbors()) != 0 {
		t.Fatalf("file routing acquired extra policies: %v", err)
	}
	if err := home.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	for _, src := range []string{"192.168.1.10", "172.19.0.1"} {
		echo(t, home.dial(t, "tcp", src, "203.0.113.9", 80), payload)
		flow := home.Snapshot().Connections[0]
		if flow.Outbound != "one" || flow.Trace.GetRule().GetKind() != "default" {
			t.Fatal("a disabled policy overrode the file")
		}
	}
	in.FileRouting = false
	apply()
	verify("172.19.0.1", "203.0.113.8", "one", "exception", "local")
}
