package profile_test

import (
	"context"
	"net/netip"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/internal/engine"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/httpclient"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/service"
)

const namedHTTP = `{
  "outbounds":[{"type":"direct","tag":"direct"},{"type":"socks","tag":"proxy","server":"192.0.2.5","server_port":1080}],
  "dns":{"servers":[{"type":"udp","tag":"resolver","server":"192.0.2.53"}]},
  "http_clients":[
    {"tag":"direct","version":1,"detour":"direct","headers":{"X-List":["a","b"]}},
    {"tag":"files","version":2,"engine":"go","detour":"proxy",
     "domain_resolver":{"server":"resolver","strategy":"prefer_ipv4"},
     "tls":{"enabled":true,"server_name":"rules.example","min_version":"1.2"}}],
  "route":{"default_http_client":"files","rule_set":[
    {"type":"remote","tag":"a","url":"https://rules.example/a.srs","http_client":"files"},
    {"type":"remote","tag":"b","url":"https://rules.example/b.srs",
     "http_client":{"version":1,"domain_resolver":"resolver","headers":{"Host":"rules.example"}}},
    {"type":"remote","tag":"c","url":"https://rules.example/c.srs"},
    {"type":"remote","tag":"d","url":"https://rules.example/d.srs","download_detour":"proxy"}],
    "rules":[{"rule_set":"a","outbound":"proxy"}]}}`

func TestHTTPClientNamesAndNativeOptions(t *testing.T) {
	for _, file := range []bool{false, true} {
		in := sources()
		in.FileRouting = file
		opt := compile(t, settings(), namedHTTP, in)
		if len(opt.HTTPClients) != 2 || opt.HTTPClients[0].Tag != "direct" || opt.Route.DefaultHTTPClient != "files" ||
			opt.Route.DefaultInterface != "en5" || opt.Route.AutoDetectInterface {
			t.Fatal("client order, default or outbound port changed")
		}
		client := opt.HTTPClients[1]
		if client.Detour != "proxy" || client.DomainResolver.Server != "resolver" || client.TLS.ServerName != "rules.example" ||
			client.TLS.MinVersion != "1.2" || client.Version != 2 || len(opt.HTTPClients[0].Headers.Build().Values("X-List")) != 2 {
			t.Fatal("named client settings were lost")
		}
		sets := opt.Route.RuleSet
		if len(sets) != 4 || sets[0].RemoteOptions.HTTPClient.Tag != "files" ||
			sets[1].RemoteOptions.HTTPClient.DomainResolver.Server != "resolver" || sets[1].RemoteOptions.HTTPClient.Version != 1 ||
			sets[2].RemoteOptions.HTTPClient != nil || sets[3].RemoteOptions.DownloadDetour != "proxy" {
			t.Fatal("lost named, inline, default or legacy download policy")
		}
		first := compile(t, settings(), strings.Replace(namedHTTP, `"default_http_client":"files",`, "", 1), in)
		if first.Route.DefaultHTTPClient != "" || first.HTTPClients[0].Tag != "direct" {
			t.Fatal("implicit first-client selection changed")
		}
		compiled, err := profile.Build(settings(), namedHTTP, in)
		if err != nil || engine.Check(compiled) != nil {
			t.Fatal("native configuration could not be constructed without starting the transport")
		}
	}
	// Client declarations remain identical across a manual node selection.
	before := strings.Replace(namedHTTP, `"outbounds":[`, `"outbounds":[{"type":"selector","tag":"choice","outbounds":["direct","proxy"],"default":"direct"},`, 1)
	after := strings.Replace(before, `"default":"direct"`, `"default":"proxy"`, 1)
	if !engine.CanSwitchSelector(before, after) || engine.CanSwitchSelector(before, strings.Replace(after, "prefer_ipv4", "prefer_ipv6", 1)) {
		t.Fatal("HTTP client edits were confused with a selector-only change")
	}
}

// Only construct the official transports. All host interfaces, DNS exchanges
// and dials are unavailable. There is deliberately no request or core.Start.
type httpTestNetwork struct {
	adapter.NetworkManager
	requests int
}

func (m *httpTestNetwork) InterfaceFinder() control.InterfaceFinder { return nil }
func (m *httpTestNetwork) DefaultOptions() adapter.NetworkOptions {
	m.requests++
	return adapter.NetworkOptions{BindInterface: "en5", DomainResolver: "resolver"}
}
func (*httpTestNetwork) AutoDetectInterface() bool                { return false }
func (*httpTestNetwork) AutoRedirectOutputMarkFunc() control.Func { return nil }

type httpTestResolver struct {
	adapter.DNSTransportManager
	requests int
}

func (m *httpTestResolver) Transport(tag string) (adapter.DNSTransport, bool) {
	m.requests++
	return nil, tag == "resolver"
}

func TestHTTPClientOfflineTransportConstruction(t *testing.T) {
	opt := compile(t, settings(), namedHTTP, sources())
	link := new(httpTestNetwork)
	dns := new(httpTestResolver)
	ctx := service.ContextWith[adapter.NetworkManager](context.Background(), link)
	ctx = service.ContextWith[adapter.DNSTransportManager](ctx, dns)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, struct{ adapter.OutboundManager }{})
	clients := []option.HTTPClientOptions{
		opt.HTTPClients[0].Options(), opt.HTTPClients[1].Options(),
		*opt.Route.RuleSet[1].RemoteOptions.HTTPClient,
	}
	if C.WithQUIC {
		h3 := compile(t, settings(), strings.Replace(namedHTTP, `"version":2`, `"version":3`, 1), sources())
		clients = append(clients, h3.HTTPClients[1].Options())
	}
	for _, client := range clients {
		transport, err := httpclient.NewTransport(ctx, logger.NOP(), "fixture", client)
		if err != nil {
			t.Fatal(err)
		}
		transport.CloseIdleConnections()
	}
	if link.requests == 0 || dns.requests < 2 {
		t.Fatal("transport ignored the default port or explicit DNS resolver")
	}
	manager := httpclient.NewManager(ctx, logger.NOP(), opt.HTTPClients, opt.Route.DefaultHTTPClient)
	for _, ruleSet := range opt.Route.RuleSet[:2] {
		client, err := manager.ResolveTransport(ctx, logger.NOP(), *ruleSet.RemoteOptions.HTTPClient)
		if err != nil {
			t.Fatal(err)
		}
		client.CloseIdleConnections()
	}
	out, resolvers := manager.References()
	if len(out) != 1 || out[0] != "proxy" || len(resolvers) != 2 || resolvers[0] != "resolver" || resolvers[1] != "resolver" {
		t.Fatal("native manager lost the named detour or resolver during lookup")
	}
}

func TestHTTPClientRejectConflicts(t *testing.T) {
	bad := func(old, replacement string) string { return strings.Replace(namedHTTP, old, replacement, 1) }
	for name, raw := range map[string]string{
		"duplicate":            bad(`"tag":"files"`, `"tag":"direct"`),
		"untagged":             bad(`"tag":"files",`, ""),
		"missing default":      bad(`"default_http_client":"files"`, `"default_http_client":"missing"`),
		"unknown client":       bad(`"http_client":"files"`, `"http_client":"other"`),
		"wrong shortcut":       bad(`"http_client":"files"`, `"http_client":{"tag":"files"}`),
		"two policies":         bad(`"http_client":"files"`, `"http_client":"files","download_detour":"direct"`),
		"unknown detour":       bad(`"detour":"proxy"`, `"detour":"missing"`),
		"unknown resolver":     bad(`"server":"resolver"`, `"server":"missing"`),
		"inline resolver":      bad(`"domain_resolver":"resolver"`, `"domain_resolver":"unknown"`),
		"bad type":             bad(`"http_client":"files"`, `"http_client":true`),
		"extra listener":       bad(`"engine":"go"`, `"engine":"apple"`),
		"extra files":          bad(`"min_version":"1.2"`, `"certificate_path":"SecretMarker"`),
		"wrong interface":      bad(`"engine":"go"`, `"bind_interface":"utun8"`),
		"wrong client address": bad(`"domain_resolver":"resolver"`, `"inet4_bind_address":"192.168.1.2"`),
		"unknown version":      bad(`"version":2`, `"version":4`),
		"system TLS and HTTP3": bad(`"http_client":"files"`, `"http_client":{"version":3,"tls":{"engine":"apple"}}`),
		"loopback":             bad("rules.example/a.srs", "127.0.0.1/a.srs"),
		"bad port":             bad("rules.example/a.srs", "rules.example:70000/a.srs"),
		"host":                 bad("rules.example/a.srs", "203.0.113.42/a.srs"),
	} {
		t.Run(name, func(t *testing.T) {
			in := sources()
			in.HostAddresses = []netip.Addr{ip("203.0.113.42")}
			expectError(t, settings(), raw, in)
		})
	}
}
