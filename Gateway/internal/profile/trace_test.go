package profile_test

import (
	"bytes"
	"context"
	"net/netip"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	boxrule "github.com/sagernet/sing-box/route/rule"
	boxjson "github.com/sagernet/sing/common/json"
	"google.golang.org/protobuf/proto"
)

// Use the actual sing-box decoder to check alignment independently of the
// compiler. No network or engine startup is needed to evaluate predicates.
func traced(t *testing.T, c *control.Settings, raw string, in profile.Input) (option.Options, *api.RouteBook) {
	t.Helper()
	doc, book, err := profile.BuildTraced(c, raw, in)
	if err != nil {
		t.Fatal(err)
	}
	plain, err := profile.Build(c, raw, in)
	if err != nil || plain != doc {
		t.Fatalf("tracing changed effective configuration: %v", err)
	}
	o, err := boxjson.UnmarshalExtendedContext[option.Options](include.Context(context.Background()), []byte(doc))
	if err != nil {
		t.Fatal(err)
	}
	if len(o.Route.Rules) != len(book.Rules) {
		t.Fatalf("trace has %d entries for %d rules", len(book.Rules), len(o.Route.Rules))
	}
	wire, err := proto.Marshal(book)
	if err != nil {
		t.Fatal(err)
	}
	var decoded api.RouteBook
	if err = proto.Unmarshal(wire, &decoded); err != nil || !proto.Equal(book, &decoded) {
		t.Fatal("route metadata failed wire round trip")
	}
	return o, book
}

func matchSource(t *testing.T, opts option.Options, book *api.RouteBook, source, host string, port uint16) *api.RuleSource {
	t.Helper()
	ctx := context.Background()
	meta := metadata(source, "203.0.113.25", host, port)
	for i, r := range opts.Route.Rules {
		test, err := boxrule.NewRule(ctx, nil, r, true)
		if err != nil {
			t.Fatal(err)
		}
		meta.ResetRuleCache()
		if test.Match(&meta) && test.Action().Type() != "sniff" {
			return book.Rules[i]
		}
	}
	return nil
}

func TestTraceExactlyFollowsAppliedRuleOrder(t *testing.T) {
	c := settings()
	c.Selections = map[string]string{"choose": "two"}
	c.Devices[tv].Outbound = "choose"
	c.Devices[phone].Outbound = "one"
	c.Devices[printer].Outbound = "one"
	c.Rules = []*control.Rule{
		{Kind: "domain_suffix", Value: "home.example", Outbound: "one"},
		{Mac: tv, Kind: "domain", Value: "tv.home.example", Outbound: "two"},
		{Mac: "local", Kind: "domain", Value: "tv.home.example", Outbound: "one"},
		{Mac: printer, Kind: "domain", Value: "offline.example", Outbound: "direct"},
		{Mac: phone, Kind: "ip_cidr", Value: "198.51.100.7/24", Outbound: "choose"},
		{Kind: "domain_suffix", Value: "home.example", Outbound: "one"},
	}
	// Identical global rules must keep distinct numbers. The inactive
	// printer and the Mac must not shift the original UI rule numbers.
	builtins := []*api.RuleSource{{Kind: "builtin", Match: "hijack-dns"}, {Kind: "builtin", Match: "sniff"}}
	tail := []*api.RuleSource{
		{Kind: "exception", Number: 1, Match: "domain_suffix", Value: "home.example"},
		{Kind: "exception", Number: 6, Match: "domain_suffix", Value: "home.example"},
		{Kind: "profile", Number: 1, Match: "domain_suffix", Value: "native.example"},
		{Kind: "profile", Number: 2, Match: "port", Value: "22"},
	}
	gateway := []*api.RuleSource{
		{Kind: "exception", Mac: tv, Number: 2, Match: "domain", Value: "tv.home.example"},
		{Kind: "exception", Mac: phone, Number: 5, Match: "ip_cidr", Value: "198.51.100.7/24"},
		{Kind: "device", Mac: tv},
		{Kind: "device", Mac: phone},
	}
	for _, local := range []bool{false, true} {
		in := sources()
		in.Local = local
		opts, book := traced(t, c, policy, in)
		expected := &api.RouteBook{Manual: map[string]string{"choose": "two"}}
		expected.Rules = append(expected.Rules, builtins...)
		if local {
			expected.Rules = append(expected.Rules, &api.RuleSource{Kind: "exception", Number: 3, Mac: "local", Match: "domain", Value: "tv.home.example"})
		} else {
			expected.Rules = append(expected.Rules, gateway...)
		}
		expected.Rules = append(expected.Rules, tail...)
		if !proto.Equal(book, expected) {
			t.Fatalf("local=%v got %v, expected %v", local, book, expected)
		}
		if got := matchSource(t, opts, book, "192.168.1.20", "tv.home.example", 443); !proto.Equal(got, expected.Rules[2]) {
			t.Fatal("incorrect matching exception", got)
		}
		if got := matchSource(t, opts, book, "192.168.1.20", "tv.home.example", 53); !proto.Equal(got, builtins[0]) {
			t.Fatal("DNS lost precedence", got)
		}
		if !local {
			if got := matchSource(t, opts, book, "2001:db8:1::cc", "other.example", 443); !proto.Equal(got, gateway[2]) {
				t.Fatal("IPv6 device default lost", got)
			}
		}
		if got := matchSource(t, opts, book, "192.168.1.77", "news.home.example", 443); !proto.Equal(got, tail[0]) {
			t.Fatal("first duplicate rule lost", got)
		}
		if got := matchSource(t, opts, book, "192.168.1.77", "news.native.example", 443); !proto.Equal(got, tail[2]) {
			t.Fatal("profile ordinal lost", got)
		}
		if got := matchSource(t, opts, book, "192.168.1.77", "other.example", 443); got != nil {
			t.Fatal("final fallback given a fabricated rule")
		}
		c.Selections["choose"] = "one"
		c.Rules[0].Value = "changed.example"
		if book.Manual["choose"] != "two" || !proto.Equal(book, expected) {
			t.Fatal("book references mutable UI state")
		}
		c.Selections["choose"] = "two"
		c.Rules[0].Value = "home.example"
	}
}

func TestTraceMACExpansionAndAddressChanges(t *testing.T) {
	raw := `{
	"dns":{"servers":[{"type":"udp","tag":"one","server":"192.0.2.11"}],"rules":[{"domain":"dns.example","server":"one"}]},
	"outbounds":[{"type":"direct","tag":"direct"},{"type":"socks","tag":"proxy","server":"node.example","server_port":1080}],
	"route":{"rules":[{"source_mac_address":"02:00:00:00:00:aa","outbound":"proxy"},{"domain":"other.example","outbound":"direct"}]}}`
	c, in := settings(), sources()
	c.Rules = []*control.Rule{{Mac: tv, Kind: "domain", Value: "tv.example", Outbound: "direct"}}
	before, first := traced(t, c, raw, in)
	if got := matchSource(t, before, first, "2001:db8:1::ff", "another.example", 443); got == nil || got.Kind != "profile" || got.Number != 1 || got.Match != "source_mac_address" || got.Value != "" {
		t.Fatal("MAC rule reported its generated CIDRs", got)
	}
	in.Sources[tv] = []netip.Addr{ip("2001:db8:1::a1")}
	newOpts, newBook := traced(t, c, raw, in)
	if !proto.Equal(first, newBook) {
		t.Fatalf("address rotation changed origins: %v", newBook)
	}
	if got := matchSource(t, newOpts, newBook, "2001:db8:1::ff", "tv.example", 443); got != nil {
		t.Fatal("old privacy address still matched")
	}
	if got := matchSource(t, newOpts, newBook, "2001:db8:1::a1", "tv.example", 443); got == nil || got.Kind != "exception" || got.Number != 1 {
		t.Fatal("new source lost ownership")
	}
	delete(in.Sources, tv)
	offline, offlineBook := traced(t, c, raw, in)
	if len(offlineBook.Rules) != 4 || offlineBook.Rules[2].Match != "source_mac_address" || offlineBook.Rules[2].Number != 1 {
		t.Fatal("expanded inactive MAC became a logical source", offlineBook)
	}
	if got := matchSource(t, offline, offlineBook, "2001:db8:1::a1", "other.example", 443); got == nil || got.Kind != "profile" || got.Number != 2 {
		t.Fatal("incorrect offset after skip", got)
	}
}

func TestTraceSensitiveAndCompoundConditions(t *testing.T) {
	raw := `{
	"outbounds":[{"type":"socks","tag":"primary","username":"SecretUser","password":"SecretPassword","server":"proxy.example","server_port":1080}],
	"route":{
	"rule_set":[{"tag":"SecretSet","type":"remote","url":"https://rules.example/SecretPath.srs"}],
	"rules":[
		{"domain_suffix":[".safe.example"],"outbound":"primary"},
		{"domain":["one.example","two.example"],"outbound":"primary"},
		{"domain_regex":"SecretPattern","outbound":"primary"},
		{"domain":"https://SecretUser:SecretPassword@site.example/private","outbound":"primary"},
		{"domain":"not-a-domain/SecretPath","outbound":"primary"},
		{"domain":"private.example","network":"tcp","outbound":"primary"},
		{"domain":"reverse.example","invert":true,"outbound":"primary"},
		{"type":"logical","mode":"or","rules":[{"domain":"internal.example"},{"protocol":"dns"}],"outbound":"primary"},
		{"protocol":["tls"],"outbound":"primary"},
		{"port":[443],"outbound":"primary"},
		{"port":[123,456],"outbound":"primary"},
		{"ip_cidr":"203.0.113.1/24","outbound":"primary"},
		{"source_ip_cidr":"192.168.1.20/32","outbound":"primary"},
		{"rule_set":"SecretSet","outbound":"primary"},
		{"domain":"LONG.example","outbound":"primary"}
	]}}`
	raw = strings.Replace(raw, "LONG", strings.Repeat("x", 110), 1)
	_, book := traced(t, settings(), raw, sources())
	expected := [][2]string{
		{"domain_suffix", ".safe.example"}, {"domain", ""}, {"complex", ""}, {"domain", ""}, {"domain", ""},
		{"complex", ""}, {"complex", ""}, {"logical", ""}, {"protocol", "tls"}, {"port", "443"}, {"port", ""},
		{"ip_cidr", "203.0.113.0/24"}, {"source_ip_cidr", ""}, {"rule_set", ""}, {"domain", ""},
	}
	if len(book.Rules) != len(expected)+2 {
		t.Fatal(book)
	}
	for i, pair := range expected {
		source := book.Rules[2+i]
		if source.Kind != "profile" || source.Number != int32(i+1) || source.Match != pair[0] || source.Value != pair[1] || source.Mac != "" {
			t.Fatalf("unexpected metadata in source rule %d: %v", i+1, source)
		}
	}
	data, err := proto.Marshal(book)
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"Secret", "https://", "one.example", "primary", "internal.example", "reverse.example", "192.168.1.20", "proxy.example"} {
		if bytes.Contains(data, []byte(forbidden)) {
			t.Fatal("trace retained sensitive or ambiguous content")
		}
	}
}

func TestTraceMetadataCanChangeWithoutChangingCompiledRules(t *testing.T) {
	c, in := settings(), sources()
	c.Rules = []*control.Rule{{Kind: "domain", Value: "news.example", Outbound: "two"}}
	before, original, err := profile.BuildTraced(c, policy, in)
	if err != nil {
		t.Fatal(err)
	}
	c.Rules = append([]*control.Rule{{Mac: printer, Kind: "domain", Value: "skip.example", Outbound: "two"}}, c.Rules...)
	c.Selections = map[string]string{"choose": "one"} // same as the profile's default
	after, changed, err := profile.BuildTraced(c, policy, in)
	if err != nil || before != after || original.Rules[2].Number != 1 || changed.Rules[2].Number != 2 ||
		len(original.Manual) != 0 || changed.Manual["choose"] != "one" {
		t.Fatal("source metadata must be independent of rendered JSON", err)
	}
	c.Selections["choose"] = "removed"
	if payload, book, err := profile.BuildTraced(c, policy, in); err == nil || payload != "" || book != nil {
		t.Fatal("invalid input returned a partial trace")
	}
}
