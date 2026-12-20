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

// Feed two independent sing-box instances the actual output of the profile
// compiler. The only protocol registrations in this fixture are a local TUN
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
	mac := newPacketFixture(t, NewPacketFlow, fixtureConfig)
	for _, f := range []*fixture{home, mac} {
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
	in := profile.Input{DNS6: ip("fd00:1::53"), DynamicNeighbors: true,
		Sources: map[string][]netip.Addr{clientA: {ip("192.168.1.10")}}}
	apply := func(f *fixture, local bool) {
		t.Helper()
		input := in
		input.Local = local
		config, book, err := profile.BuildTraced(cfg, raw, input)
		if err != nil {
			t.Fatal(err)
		}
		if local && len(book.Neighbors) != 0 {
			t.Fatal("local profile contains household addresses")
		}
		if err = f.StartTraced(coexistenceConfig(t, config), book); err != nil {
			t.Fatal(err)
		}
	}
	apply(mac, true)
	apply(home, false)
	worker := home.active.Load()
	localWorker := mac.active.Load()
	if worker == localWorker || localWorker.core.Router().NeedFindNeighbor() || !worker.core.Router().NeedFindNeighbor() {
		t.Fatal("crossed engines")
	}
	payload := []byte("GET / HTTP/1.1\r\nHost: video.example\r\n\r\n")
	verify := func(f *fixture, src, dst, tag, kind, owner string) net.Conn {
		t.Helper()
		conn := f.dial(t, "tcp", src, dst, 80)
		echo(t, conn, payload)
		s := f.Snapshot()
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
	tv := verify(home, "192.168.1.10", "203.0.113.8", "two", "device", clientA)
	laptop := verify(mac, "172.19.0.1", "203.0.113.8", "one", "exception", "local")
	in.Sources[clientB] = []netip.Addr{ip("2001:db8:1::55")}
	apply(home, false)
	phone := verify(home, "2001:db8:1::55", "2001:db8:2::8", "two", "exception", clientB)
	cfg.Selections["media"] = "one"
	apply(home, false)
	apply(mac, true)
	if home.active.Load() != worker || mac.active.Load() != localWorker {
		t.Fatal("live update replaced an engine")
	}
	verify(home, "192.168.1.10", "203.0.113.9", "one", "device", clientA)
	for _, conn := range []net.Conn{tv, phone, laptop} {
		if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
			t.Fatal(err)
		}
		echo(t, conn, []byte("still connected"))
	}
	if history := home.Snapshot().Connections; len(history) != 3 || history[2].Outbound != "two" ||
		len(history[2].Trace.Hops) != 1 || history[2].Trace.Hops[0].Selected != "two" {
		t.Fatalf("historical group decision changed: %v", history)
	}
	if err := mac.Close(); err != nil {
		t.Fatal(err)
	}
	if err := tv.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	echo(t, tv, []byte("local tunnel stopped"))
}
