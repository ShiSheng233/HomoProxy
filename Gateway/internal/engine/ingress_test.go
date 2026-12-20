//go:build with_gvisor && with_wireguard && with_tailscale

package engine

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"testing"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	boxrule "github.com/sagernet/sing-box/route/rule"
	"github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"
)

type peerFixtureRouter struct {
	adapter.Router
	rules []adapter.Rule
}

func (r *peerFixtureRouter) Rules() []adapter.Rule { return r.rules }

func TestEndpointAdmissionBeforeNativeRules(t *testing.T) {
	const raw = `{"route":{"rules":[
	    {"inbound":"mesh","port":8080,"network":"tcp","action":"route","outbound":"local"},
	    {"inbound":"mesh","action":"route","outbound":"internet"}]}}`
	ctx := include.Context(context.Background())
	opts, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	router := new(peerFixtureRouter)
	for _, rule := range opts.Route.Rules {
		compiled, err := boxrule.NewRule(ctx, nil, rule, true)
		if err != nil {
			t.Fatal(err)
		}
		router.rules = append(router.rules, compiled)
	}
	instance := &instance{platform: new(platform), routes: newRouteTracker(&accounting{}, router.rules)}
	peer := &peerRouter{Router: router, platform: instance.platform, tag: "mesh", exit: true}
	peer.index(opts.Route.Rules)
	ok := func(ip string, port uint16, network string) bool {
		t.Helper()
		m := adapter.InboundContext{Inbound: "mesh", Network: network, Destination: M.SocksaddrFrom(netip.MustParseAddr(ip), port)}
		return peer.allows(m)
	}
	if ok("127.0.0.1", 8080, "tcp") || ok("203.0.113.7", 443, "tcp") {
		t.Fatal("a subscription was able to open an endpoint by itself")
	}
	book := &api.RouteBook{AllowEndpointAccess: true, Rules: []*api.RuleSource{{Kind: "profile"}, {Kind: "profile"}},
		EndpointProtected: []string{"192.168.1.2", "192.168.1.9", "192.168.1.0/24", "203.0.113.80/28", "172.19.0.0/30"}}
	if err := instance.setBook(book, nil); err != nil {
		t.Fatal(err)
	}
	if !ok("127.0.0.1", 8080, "tcp") || !ok("::1", 8080, "tcp") || ok("127.0.0.1", 22, "tcp") ||
		ok("127.0.0.1", 8080, "udp") || !ok("203.0.113.7", 443, "tcp") || !ok("2001:db8::8", 443, "udp") {
		t.Fatal("explicit local port or public exit policy failed")
	}
	for _, addr := range []string{"203.0.113.81", "192.168.1.77", "10.0.0.34", "172.19.0.1", "100.70.0.2", "fd00::c", "fe80::1"} {
		if ok(addr, 443, "tcp") {
			t.Fatalf("exit node implicitly exposed a private destination: %s", addr)
		}
	}
	peer.subnets = []netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")}
	if !ok("192.168.1.77", 443, "tcp") || ok("192.168.1.2", 443, "tcp") || ok("192.168.1.9", 443, "udp") {
		t.Fatal("subnet transit exposed the VM or Mac")
	}
	book.EndpointProtected = append(book.EndpointProtected, "192.168.1.77")
	if err := instance.setBook(book, instance); err != nil || ok("192.168.1.77", 443, "tcp") {
		t.Fatal("protected addresses were not refreshed with the same routing configuration")
	}
	book.AllowEndpointAccess = false
	if err := instance.setBook(book, instance); err != nil || ok("127.0.0.1", 8080, "tcp") {
		t.Fatal("revoked local access was retained")
	}
}

type capturedEndpoints struct {
	adapter.EndpointRegistry
	ctx   context.Context
	guard *peerRouter
}

func (c *capturedEndpoints) Create(ctx context.Context, r adapter.Router, _ log.ContextLogger, _, _ string, _ any) (adapter.Endpoint, error) {
	c.ctx, c.guard = ctx, r.(*peerRouter)
	return nil, nil
}

type syntheticDNS struct{ adapter.DNSRouter }

func (*syntheticDNS) Exchange(_ context.Context, m *dns.Msg, _ adapter.DNSQueryOptions) (*dns.Msg, error) {
	return new(dns.Msg).SetReply(m), nil
}

func TestEndpointPeerAPIAndTaildropBoundaries(t *testing.T) {
	// Verify the exact argument shape used by sing-box's registry but stop
	// before constructing an endpoint or accessing any real directories.
	parent := service.ContextWith[adapter.DNSRouter](context.Background(), &syntheticDNS{})
	capture := new(capturedEndpoints)
	p := new(platform)
	registry := &guardedEndpoints{EndpointRegistry: capture, platform: p}
	opts := &option.TailscaleEndpointOptions{AdvertiseExitNode: true, TaildropDirectory: "/synthetic/inbox"}
	if _, err := registry.Create(parent, nil, nil, "mesh", "tailscale", opts); err != nil || !capture.guard.exit {
		t.Fatal("Tailscale guard not installed", err)
	}
	files := service.FromContext[filemanager.Manager](capture.ctx)
	if service.FromContext[filemanager.Manager](parent) != nil || files == nil {
		t.Fatal("endpoint file restrictions were not isolated")
	}
	if err := files.MkdirAll(opts.TaildropDirectory, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := files.OpenRoot(opts.TaildropDirectory); !errors.Is(err, os.ErrPermission) {
		t.Fatal("endpoint could access received files")
	}
	query := func() int {
		ctx := adapter.WithContext(capture.ctx, &adapter.InboundContext{Inbound: "mesh", InboundType: "tailscale"})
		resolver := service.FromContext[adapter.DNSRouter](ctx)
		response, err := resolver.Exchange(ctx, new(dns.Msg).SetQuestion("unit.example.", dns.TypeA), adapter.DNSQueryOptions{})
		if err != nil {
			t.Fatal(err)
		}
		return response.Rcode
	}
	if query() != dns.RcodeRefused {
		t.Fatal("exit DNS ran before authorization")
	}
	p.peers.Store(&peerGrant{})
	if query() != dns.RcodeSuccess {
		t.Fatal("approved exit DNS was unavailable")
	}
	capture.guard.exit = false
	if query() != dns.RcodeRefused {
		t.Fatal("ordinary endpoint exposed a DNS service")
	}
}
