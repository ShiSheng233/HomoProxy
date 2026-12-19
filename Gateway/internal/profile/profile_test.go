package profile_test

import (
	"context"
	"net/netip"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	boxrule "github.com/sagernet/sing-box/route/rule"
	boxjson "github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
)

const (
	tv      = "02:00:00:00:00:aa"
	phone   = "02:00:00:00:00:bb"
	printer = "02:00:00:00:00:cc"
	direct  = `{"outbounds":[{"type":"direct","tag":"direct"}]}`
	policy  = `{
	  "log":{"level":"warn"},
	  "dns":{"servers":[{"type":"udp","server":"192.0.2.53","tag":"trusted"}],"final":"trusted"},
	  "outbounds":[
		{"type":"selector","tag":"choose","outbounds":["one","two"],"default":"one"},
		{"type":"socks","tag":"one","server":"proxy.example","server_port":1080},
		{"type":"http","tag":"two","server":"203.0.113.25","server_port":8080,"headers":{"User-Agent":"HomoProxy"}},
		{"type":"direct","tag":"direct"}],
	  "route":{"final":"choose","auto_detect_interface":true,"rules":[
		{"domain_suffix":"native.example","outbound":"two"},
		{"port":22,"action":"reject"}
	  ]}
	}`
)

var ip = netip.MustParseAddr

func settings() *control.Settings {
	return &control.Settings{
		Port: "en5", Prefix: 24, Host: "192.168.1.10", Vm: "192.168.1.2", Router: "192.168.1.1", Dns: "192.168.1.1", Ipv6: true,
		Devices: map[string]*control.Policy{
			tv:      {Managed: true, Fixed: "192.168.1.50"},
			phone:   {Managed: true},
			printer: {Managed: false},
		},
	}
}

func sources() profile.Input {
	return profile.Input{
		DNS6: ip("fd00:1::53"),
		Sources: map[string][]netip.Addr{
			tv:      {ip("192.168.1.20"), ip("2001:db8:1::ff"), ip("2001:db8:1::cc"), ip("fe80::1")},
			phone:   {ip("192.168.1.21"), ip("2001:db8:1::44")},
			printer: {ip("192.168.1.22")},
		},
	}
}

// These are the actual sing-box option registry and condition evaluator.
// No box, network manager, resolver, interface, or listener is started.
func compile(t *testing.T, c *control.Settings, raw string, in profile.Input) option.Options {
	t.Helper()
	out, err := profile.Build(c, raw, in)
	if err != nil {
		t.Fatal(err)
	}
	again, err := profile.Build(c, raw, in)
	if err != nil || again != out {
		t.Fatalf("non-deterministic profile: %v", err)
	}
	ctx := include.Context(context.Background())
	opt, err := boxjson.UnmarshalExtendedContext[option.Options](ctx, []byte(out))
	if err != nil {
		t.Fatalf("sing-box rejected generated profile: %v", err)
	}
	return opt
}

// Match using only supplied packet metadata, without establishing any
// network connection or executing a sniff operation.
func route(t *testing.T, opt option.Options, source, destination, domain string, port uint16) string {
	t.Helper()
	meta := metadata(source, destination, domain, port)
	ctx := context.Background()
	for i, raw := range opt.Route.Rules {
		r, err := boxrule.NewRule(ctx, nil, raw, true)
		if err != nil {
			t.Fatalf("constructing rule %d: %v", i, err)
		}
		meta.ResetRuleCache()
		if !r.Match(&meta) || r.Action().Type() == "sniff" {
			continue
		}
		if a, ok := r.Action().(*boxrule.RuleActionRoute); ok {
			return a.Outbound
		}
		return r.Action().Type()
	}
	return opt.Route.Final
}

func metadata(source, dest, domain string, port uint16) adapter.InboundContext {
	version := uint8(4)
	if ip(dest).Is6() {
		version = 6
	}
	return adapter.InboundContext{
		Source: M.Socksaddr{Addr: ip(source), Port: 46000}, Destination: M.Socksaddr{Addr: ip(dest), Port: port},
		IPVersion: version, Network: "tcp", Domain: domain, Inbound: "tun-in", InboundType: "tun",
	}
}

func TestNativeTunAndDNS(t *testing.T) {
	c := settings()
	for _, local := range []bool{false, true} {
		in := sources()
		in.Local = local
		opt := compile(t, c, direct, in)
		if len(opt.Inbounds) != 1 || opt.Inbounds[0].Type != "tun" {
			t.Fatal("unexpected listener")
		}
		tun := opt.Inbounds[0].Options.(*option.TunInboundOptions)
		if tun.Stack != "gvisor" || tun.MTU != 1500 || tun.AutoRoute || tun.AutoRedirect || tun.Platform != nil || tun.DNSMode != "disabled" {
			t.Fatal(tun)
		}
		v4, v6 := "192.168.1.2/24", "fd00:1::53/64"
		if local {
			v4, v6 = "172.19.0.1/30", "fdfe:dcba:9876::1/126"
		}
		if len(tun.Address) != 2 || tun.Address[0].String() != v4 || tun.Address[1].String() != v6 {
			t.Fatal(tun.Address)
		}
		if opt.Route.DefaultInterface != c.Port || opt.Route.AutoDetectInterface || !opt.Log.Disabled || len(opt.DNS.Servers) != 1 {
			t.Fatal("invalid network ownership")
		}
		resolver := opt.DNS.Servers[0].Options.(*option.RemoteDNSServerOptions)
		if resolver.Server != c.Dns || opt.Route.DefaultDomainResolver.Server != opt.DNS.Servers[0].Tag {
			t.Fatal("bad upstream")
		}
		if got := route(t, opt, "192.168.1.20", "192.168.1.2", "", 53); got != "hijack-dns" {
			t.Fatal(got)
		}
	}
	c.Vm, c.Router, c.Host, c.Ipv6 = "172.19.0.2", "172.19.0.1", "172.19.0.5", false
	in := profile.Input{Local: true}
	tun := compile(t, c, direct, in).Inbounds[0].Options.(*option.TunInboundOptions)
	if len(tun.Address) != 2 || tun.Address[0].String() != "10.253.255.1/30" || tun.Address[1].String() != "fdfe:dcba:9876::1/126" {
		t.Fatal(tun.Address)
	}
}

func TestRoutePriorityAndSelection(t *testing.T) {
	c := settings()
	c.Devices[tv].Outbound = "one"
	c.Selections = map[string]string{"choose": "two"}
	c.Rules = []*control.Rule{
		{Kind: "domain_suffix", Value: "native.example", Outbound: "direct"},
		{Mac: tv, Kind: "domain", Value: "tv.native.example", Outbound: "two"},
		{Mac: "local", Kind: "domain", Value: "tv.native.example", Outbound: "one"},
		{Mac: phone, Kind: "ip_cidr", Value: "198.51.100.22/24", Outbound: "one"},
	}
	in := sources()
	opt := compile(t, c, policy, in)
	if got := opt.Outbounds[0].Options.(*option.SelectorOutboundOptions).Default; got != "two" {
		t.Fatal(got)
	}
	for _, v := range []struct {
		src, dst, domain string
		port             uint16
		want             string
	}{
		{"192.168.1.20", "203.0.113.2", "tv.native.example", 443, "two"},
		{"192.168.1.20", "203.0.113.2", "news.native.example", 443, "one"},
		{"2001:db8:1::cc", "2001:db8:2::f", "tv.native.example", 443, "two"},
		{"2001:db8:1::ff", "2001:db8:2::f", "news.native.example", 443, "one"},
		{"192.168.1.21", "203.0.113.2", "tv.native.example", 443, "direct"},
		{"192.168.1.21", "198.51.100.99", "news.native.example", 443, "one"},
		{"192.168.1.21", "203.0.113.2", "unrelated.example", 443, "choose"},
		{"192.168.1.21", "203.0.113.2", "", 22, "reject"},
		{"192.168.1.20", "192.168.1.2", "", 53, "hijack-dns"},
		{"192.168.1.50", "203.0.113.2", "unrelated.example", 443, "choose"},
	} {
		if got := route(t, opt, v.src, v.dst, v.domain, v.port); got != v.want {
			t.Errorf("route %+v -> %s", v, got)
		}
	}
	in.Local = true
	local := compile(t, c, policy, in)
	if got := route(t, local, "172.19.0.1", "203.0.113.2", "tv.native.example", 443); got != "one" {
		t.Fatal(got)
	}
	if got := route(t, local, "192.168.1.20", "203.0.113.2", "free.example", 443); got != "choose" {
		t.Fatal("LAN override leaked into local tun", got)
	}
}

func TestSourceMACBindingAndRotation(t *testing.T) {
	c := settings()
	raw := `{
		"dns":{"servers":[{"type":"udp","tag":"up","server":"192.0.2.1"}],
            "rules":[{"source_mac_address":"02:00:00:00:00:aa","server":"up"}]},
		"outbounds":[{"type":"direct","tag":"direct"},{"type":"socks","tag":"proxy","server":"node.example","server_port":1080}],
		"route":{"final":"direct","rules":[
			{"type":"logical","mode":"or","outbound":"proxy","rules":[
				{"source_mac_address":["02:00:00:00:00:AA"],"source_ip_cidr":"192.168.1.0/24"},
				{"source_mac_address":"02:00:00:00:00:cc"}
			]},
			{"source_mac_address":"02:00:00:00:00:aa","domain_suffix":"dual.example","outbound":"proxy"}
		]}
	}`
	in := sources()
	assert := func(source, domain, want string) {
		t.Helper()
		opt := compile(t, c, raw, in)
		if got := route(t, opt, source, "198.51.100.1", domain, 443); got != want {
			t.Errorf("%s/%s: want %s; got %s", source, domain, want, got)
		}
		r, err := boxrule.NewDNSRule(context.Background(), nil, opt.DNS.Rules[0], true, false)
		if err != nil {
			t.Fatal(err)
		}
		md := metadata(source, "198.51.100.1", domain, 53)
		if r.Match(&md) != (source == "192.168.1.20" && want == "proxy" || source == "192.168.1.30" || strings.Contains(source, ":")) {
			t.Fatal("wrong DNS ownership", source)
		}
	}
	assert("192.168.1.20", "a.example", "proxy")
	assert("192.168.1.21", "a.example", "direct")
	assert("192.168.1.22", "a.example", "direct")
	assert("2001:db8:1::ff", "dual.example", "proxy")
	assert("2001:db8:1::ff", "a.example", "direct")
	in.Sources[phone] = append(in.Sources[phone], ip("192.168.1.20"))
	if _, err := profile.Build(c, raw, in); err == nil {
		t.Fatal("accepted two simultaneous owners")
	}
	in.Sources[tv] = []netip.Addr{ip("192.168.1.30")}
	assert("192.168.1.20", "dual.example", "direct")
	assert("192.168.1.30", "a.example", "proxy")
	delete(in.Sources, tv)
	assert("192.168.1.20", "dual.example", "direct")
	in.Local = true
	assert("172.19.0.1", "dual.example", "direct")
}

func TestRemoteRuleSetAndResolverParsingOnly(t *testing.T) {
	c := settings()
	raw := `{
	  "dns":{"servers":[{"type":"https","tag":"secure","server":"resolver.example","path":"/dns-query","tls":{"enabled":true}}],
		"final":"secure","rules":[{"rule_set":"home","server":"secure"}]},
	  "outbounds":[{"type":"direct","tag":"direct"}],
	  "route":{"final":"direct","rule_set":[
		{"type":"inline","tag":"home","rules":[{"domain_suffix":"home.example"}]},
		{"type":"remote","tag":"geo","format":"binary","url":"https://rules.example/geo.srs","update_interval":"24h","http_client":{"detour":"direct"}}
	  ],"rules":[{"rule_set":["home","geo"],"outbound":"direct"}]}
	}`
	opt := compile(t, c, raw, sources())
	if len(opt.Route.RuleSet) != 2 || opt.Route.RuleSet[1].RemoteOptions.URL != "https://rules.example/geo.srs" || opt.DNS.Final != "secure" {
		t.Fatal("lost native rule set or DNS")
	}
	https := opt.DNS.Servers[0].Options.(*option.RemoteHTTPSDNSServerOptions)
	if https.DomainResolver.Server != opt.DNS.Servers[1].Tag {
		t.Fatal("recursive DNS bootstrap")
	}
}
