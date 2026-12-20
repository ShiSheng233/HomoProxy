//go:build with_gvisor

package engine

import (
	"context"
	"fmt"
	"io"
	"net/netip"
	"strings"
	"sync"
	"testing"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	tun "github.com/sagernet/sing-tun"
	M "github.com/sagernet/sing/common/metadata"
	"google.golang.org/protobuf/proto"
)

// The first two port rules deliberately have equal predicates and different
// origins. Text comparison would not be able to identify both correctly.
const traceConfig = `{
	"log":{"disabled":true},
	"dns":{"servers":[{"type":"hosts","tag":"static","path":"/dev/null"}],"final":"static"},
	"inbounds":[{"type":"tun","tag":"gateway","stack":"gvisor","mtu":1500,
		"address":["192.168.1.2/24"],"auto_route":false,"dns_mode":"disabled"}],
	"outbounds":[
		{"type":"selector","tag":"family","outbounds":["pool","beta"],"default":"pool"},
		{"type":"selector","tag":"pool","outbounds":["alpha","beta"],"default":"alpha"},
		{"type":"direct","tag":"alpha"},{"type":"direct","tag":"beta"}],
	"route":{"default_interface":"memory-lan","final":"family","rules":[
		{"port":53,"action":"hijack-dns"},
		{"port":8080,"action":"route","outbound":"family"},
		{"port":8080,"action":"route","outbound":"alpha"},
		{"port":8443,"action":"route","outbound":"family"},
		{"source_ip_cidr":["192.168.1.11/32"],"action":"route","outbound":"alpha"}
	]}
}`

func traceBook() *api.RouteBook {
	return &api.RouteBook{
		Manual: map[string]string{"family": "pool"},
		Rules: []*api.RuleSource{
			{Kind: "builtin", Match: "hijack-dns"},
			{Kind: "exception", Number: 7, Match: "port", Value: "8080"},
			{Kind: "profile", Number: 1, Match: "port", Value: "8080"},
			{Kind: "profile", Number: 2, Match: "port", Value: "8443"},
			{Kind: "device", Mac: "02:00:00:00:00:11"},
		},
	}
}

func expectTrace(t *testing.T, c Connection, index int32, kind string, number int32, leaf, reason string) {
	t.Helper()
	trace := c.Trace
	if trace == nil || trace.Index != index || trace.Rule.GetKind() != kind ||
		trace.Rule.GetNumber() != number || trace.FinalType != "echo" || c.Outbound != leaf {
		t.Fatalf("unexpected connection origin: %v", trace)
	}
	if reason == "" {
		if len(trace.Hops) != 0 {
			t.Fatalf("unexpected policy groups: %v", trace.Hops)
		}
		return
	}
	if len(trace.Hops) != 2 || trace.Hops[0].Tag != "family" || trace.Hops[0].Type != "selector" ||
		trace.Hops[0].Selected != "pool" || trace.Hops[0].Reason != "manual" ||
		trace.Hops[1].Tag != "pool" || trace.Hops[1].Type != "selector" ||
		trace.Hops[1].Selected != leaf || trace.Hops[1].Reason != reason {
		t.Fatalf("wrong group chain: %v", trace.Hops)
	}
}

func TestTraceLiveRulesAndHistoricalSelection(t *testing.T) {
	f := newFixture(t)
	book := traceBook()
	if err := f.StartTraced(traceConfig, book); err != nil {
		t.Fatal(err)
	}
	first := f.active.Load()
	book.Manual["family"] = "beta"
	book.Rules[1].Number = 99
	connect := func(src string, network string, port uint16) Connection {
		t.Helper()
		c := f.dial(t, network, src, "203.0.113.81", port)
		echo(t, c, []byte("trace me"))
		return f.Snapshot().Connections[0]
	}
	tcp := f.dial(t, "tcp", "192.168.1.10", "203.0.113.81", 8080)
	echo(t, tcp, []byte("original"))
	before := f.Snapshot().Connections[0]
	expectTrace(t, before, 2, "exception", 7, "alpha", "default")
	before.Trace.Hops[0].Reason = "modified"
	before.Trace.Rule.Number = 87
	expectTrace(t, f.Snapshot().Connections[0], 2, "exception", 7, "alpha", "default")
	expectTrace(t, connect("192.168.1.10", "udp", 8443), 4, "profile", 2, "alpha", "default")
	expectTrace(t, connect("192.168.1.10", "tcp", 9000), 0, "default", 0, "alpha", "default")
	device := connect("192.168.1.11", "udp", 3232)
	expectTrace(t, device, 5, "device", 0, "alpha", "")
	if device.Trace.Rule.Mac != "02:00:00:00:00:11" {
		t.Fatal("device identity missing")
	}
	next := strings.Replace(traceConfig, `"default":"alpha"`, `"default":"beta"`, 1)
	short := traceBook()
	short.Rules = short.Rules[:1]
	for _, config := range []string{traceConfig, next, strings.Replace(next, "1500", "1400", 1)} {
		if err := f.StartTraced(config, short); err == nil || f.active.Load() != first || f.Snapshot().CurrentNode != "alpha" {
			t.Fatal("mismatched rule book displaced the active profile")
		}
	}
	reselected := traceBook()
	reselected.Manual["pool"] = "beta"
	if err := f.StartTraced(next, reselected); err != nil || f.active.Load() != first {
		t.Fatalf("live edit failed: %v", err)
	}
	echo(t, tcp, []byte("original still active"))
	expectTrace(t, connect("192.168.1.10", "tcp", 8080), 2, "exception", 7, "beta", "manual")
	reselected.Rules[1].Number = 11
	if err := f.StartTraced(next, reselected); err != nil || f.active.Load() != first {
		t.Fatalf("book-only edit failed: %v", err)
	}
	expectTrace(t, connect("192.168.1.10", "udp", 8080), 2, "exception", 11, "beta", "manual")
	history := f.Snapshot().Connections
	expectTrace(t, history[1], 2, "exception", 7, "beta", "manual")
	expectTrace(t, history[len(history)-1], 2, "exception", 7, "alpha", "default")
	full := strings.Replace(next, "1500", "1400", 1)
	if err := f.StartTraced(full, reselected); err != nil || f.active.Load() == first {
		t.Fatalf("full reload failed: %v", err)
	}
	expectTrace(t, connect("192.168.1.10", "udp", 8443), 4, "profile", 2, "beta", "manual")
	history = f.Snapshot().Connections
	expectTrace(t, history[len(history)-1], 2, "exception", 7, "alpha", "default")
}

// This group deliberately cannot supply a current choice. The captured
// outbound chain is the only evidence of the URL test result for this flow.
type historicalGroup struct{ echoOutbound }

func (*historicalGroup) All() []string                     { panic("read live group") }
func (*historicalGroup) Selected(string) adapter.Outbound  { panic("queried live group") }
func (*historicalGroup) AttachConnection(io.Closer) func() { panic("attached test connection") }

func TestTraceRoutedFlowUsesRuleIdentityAndCapturedChain(t *testing.T) {
	f := newFixture(t)
	if err := f.StartTraced(traceConfig, traceBook()); err != nil {
		t.Fatal(err)
	}
	current := f.active.Load()
	rules := current.core.Router().Rules()
	root, _ := current.core.Outbound().Outbound("family")
	end, _ := current.core.Outbound().Outbound("beta")
	auto := &historicalGroup{echoOutbound{Adapter: outbound.NewAdapter("urltest", "automatic", []string{"udp"}, nil)}}
	m := adapter.InboundContext{
		Network: "udp", Source: M.SocksaddrFrom(netip.MustParseAddr("192.168.1.10"), 3000),
		Destination: M.SocksaddrFrom(netip.MustParseAddr("203.0.113.1"), 8080),
		RouteRule:   "private-test-raw-rule", OutboundChain: []adapter.Outbound{root, auto, end},
	}
	r := current.routes.RoutedFlow(context.Background(), m, rules[2], end)
	r.CountForward(123)
	r.CountReverse(456)
	r.CloseFlow(tun.FlowCloseFinished)
	clear(m.OutboundChain)
	c := f.Snapshot().Connections[0]
	tr := c.Trace
	if c.Active || c.UploadBytes != 123 || c.DownloadBytes != 456 || tr.Index != 3 || tr.Rule.GetKind() != "profile" ||
		tr.Rule.Number != 1 || len(tr.Hops) != 2 || tr.Hops[0].Selected != "automatic" ||
		tr.Hops[1].Reason != "urltest" || tr.Hops[1].Selected != "beta" || tr.FinalType != "echo" {
		t.Fatalf("flow capture was not tied to its actual routing event: %v", tr)
	}
	if strings.Contains(fmt.Sprint(c), m.RouteRule) {
		t.Fatal("retained raw rule description")
	}
	// A rule from a differently constructed router has the same text and
	// position, but is not one of this tracker's rule objects.
	other, err := prepare(traceConfig, f.Engine)
	if err != nil {
		t.Fatal(err)
	}
	defer other.close()
	alien := current.routes.trace(other.core.Router().Rules()[2], []adapter.Outbound{root})
	if alien.Index != 0 || alien.Rule.Kind != "unknown" || len(alien.Hops) != 1 || alien.Hops[0].Reason != "unknown" {
		t.Fatalf("guessed an unobserved rule or selection: %v", alien)
	}
}

func TestTraceConcurrentBookRefreshAndRedaction(t *testing.T) {
	f := newFixture(t)
	book := traceBook()
	book.Rules[1].Value = "https://user:private-test-key@example.test/config"
	book.Rules[1].ProtoReflect().SetUnknown([]byte{0x62, 0x02, 'x', 'x'})
	if err := f.StartTraced(traceConfig, book); err != nil {
		t.Fatal(err)
	}
	current := f.active.Load()
	rule := current.core.Router().Rules()[1]
	root, _ := current.core.Outbound().Outbound("family")
	next, _ := current.core.Outbound().Outbound("pool")
	leaf, _ := current.core.Outbound().Outbound("alpha")
	chain := []adapter.Outbound{root, next, leaf}
	var wg sync.WaitGroup
	wg.Go(func() {
		for i := 0; i < 50; i++ {
			b := proto.CloneOf(book)
			if i%2 == 0 {
				b.Rules[1].Number = 8
				b.Manual = nil
			}
			if err := f.StartTraced(traceConfig, b); err != nil {
				t.Error(err)
				return
			}
		}
	})
	wg.Go(func() {
		for range 100 {
			tr := current.routes.trace(rule, chain)
			if tr.Rule.Value != "" || len(tr.Rule.ProtoReflect().GetUnknown()) != 0 ||
				(tr.Rule.Number == 7 && tr.Hops[0].Reason != "manual") ||
				(tr.Rule.Number == 8 && tr.Hops[0].Reason != "default") {
				t.Error("mixed book revisions or leaked private fields")
				return
			}
		}
	})
	wg.Wait()
	if err := f.StartOrReload(traceConfig); err != nil {
		t.Fatal(err)
	}
	tr := current.routes.trace(rule, chain)
	if tr.Index != 2 || tr.Rule.Kind != "unknown" || tr.Hops[0].Reason != "unknown" {
		t.Fatalf("missing provenance was guessed: %v", tr)
	}
}
