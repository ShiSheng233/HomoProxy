package profile_test

import (
	"context"
	"maps"
	"net"
	"net/netip"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	boxrule "github.com/sagernet/sing-box/route/rule"
	"google.golang.org/protobuf/proto"
)

// Verify the live compiler together with sing-box's predicate evaluator. Use
// only synthetic packet metadata, never the host's real neighbor table.
func TestStableMACRoutesWithChangingAddresses(t *testing.T) {
	c := settings()
	c.Devices[tv].Outbound = "one"
	c.Rules = []*control.Rule{
		{Mac: tv, Kind: "domain_suffix", Value: "media.example", Outbound: "two"},
		{Mac: printer, Kind: "domain", Value: "direct.example", Outbound: "one"},
		{Mac: "local", Kind: "domain", Value: "mac.example", Outbound: "direct"},
	}
	in := sources()
	in.DynamicNeighbors = true
	empty := in
	empty.Sources = nil
	cold, original, err := profile.BuildTraced(c, policy, empty)
	if err != nil || len(original.GetNeighbors()) != 0 {
		t.Fatal("initial table", err)
	}
	in.HostAddresses = []netip.Addr{ip("192.168.1.47"), ip("2001:db8:1::11")}
	in.Sources[tv] = append(in.Sources[tv], in.HostAddresses...)
	compiled, book, err := profile.BuildTraced(c, policy, in)
	if err != nil {
		t.Fatal(err)
	}
	if compiled != cold || !strings.Contains(compiled, `"find_neighbor":true`) || strings.Contains(compiled, "source_ip_cidr") {
		t.Fatal("address discovery should not alter the compiled profile")
	}
	allowed := map[string]string{"192.168.1.20": tv, "2001:db8:1::cc": tv, "2001:db8:1::ff": tv, "192.168.1.21": phone, "2001:db8:1::44": phone}
	if !maps.Equal(book.Neighbors, allowed) {
		t.Fatalf("unexpected managed sources: %v", book.Neighbors)
	}
	if len(book.Rules) != 6 || book.Rules[2].Kind != "exception" || book.Rules[2].Number != 1 ||
		book.Rules[3].Kind != "device" || book.Rules[3].Mac != tv {
		t.Fatal("source indices shifted")
	}
	book.Neighbors = nil
	if !proto.Equal(book, original) {
		t.Fatal("an address change altered rule provenance")
	}
	opts := compile(t, c, policy, in)
	if !opts.Route.FindNeighbor {
		t.Fatal("no platform lookup requested")
	}
	for _, tc := range []struct{ owner, domain, expected string }{
		{tv, "a.media.example", "two"}, {tv, "download.example", "one"},
		{phone, "a.media.example", "choose"}, {phone, "test.native.example", "two"},
		{"", "a.media.example", "choose"},
	} {
		meta := metadata("192.168.1.20", "203.0.113.1", tc.domain, 443)
		if tc.owner != "" {
			meta.SourceMACAddress, _ = net.ParseMAC(tc.owner)
		}
		got := opts.Route.Final
		for _, r := range opts.Route.Rules {
			match, err := boxrule.NewRule(context.Background(), nil, r, true)
			if err != nil {
				t.Fatal(err)
			}
			meta.ResetRuleCache()
			if match.Match(&meta) {
				if a, ok := match.Action().(*boxrule.RuleActionRoute); ok {
					got = a.Outbound
					break
				}
			}
		}
		if got != tc.expected {
			t.Errorf("route %v chose %q", tc, got)
		}
	}
	in.Local = true
	local, localBook, err := profile.BuildTraced(c, policy, in)
	if err != nil || len(localBook.GetNeighbors()) != 0 || strings.Contains(local, "find_neighbor") || strings.Contains(local, "source_mac_address") {
		t.Fatal("household mapping leaked into Mac configuration", err)
	}
}

func TestMACRuleTablesAndDNSFallback(t *testing.T) {
	in := sources()
	in.DynamicNeighbors = true
	c := settings()
	noMatch, noBook, err := profile.BuildTraced(c, policy, in)
	if err != nil || len(noBook.GetNeighbors()) != 0 || strings.Contains(noMatch, "find_neighbor") {
		t.Fatal("unnecessary neighbor table", err)
	}
	raw := strings.Replace(policy, `"domain_suffix":"native.example"`, `"source_mac_address":"02:00:00:00:00:AA","source_ip_cidr":"192.168.1.0/24"`, 1)
	opt := compile(t, c, raw, in)
	entry := opt.Route.Rules[2].DefaultOptions
	if len(entry.SourceMACAddress) != 1 || entry.SourceMACAddress[0] != tv || len(entry.SourceIPCIDR) != 1 {
		t.Fatal("native MAC and IP predicates must both remain in force")
	}
	invalid := strings.Replace(raw, "02:00:00:00:00:AA", "not-a-mac", 1)
	if _, _, err := profile.BuildTraced(c, invalid, in); err == nil {
		t.Fatal("invalid source accepted")
	}
	nested := strings.Replace(raw, `"final":"trusted"`, `"final":"trusted","rules":[{"type":"logical","mode":"or","rules":[{"source_mac_address":"02:00:00:00:00:aa"}],"server":"trusted"}]`, 1)
	compiled, book, err := profile.BuildTraced(c, nested, in)
	if err != nil || len(book.GetNeighbors()) != 0 || strings.Contains(compiled, "find_neighbor") || strings.Contains(compiled, "source_mac_address") ||
		!strings.Contains(compiled, "192.168.1.20/32") {
		t.Fatal("DNS MAC condition was not expanded by ownership", err)
	}
	compile(t, c, nested, in)
	in.Sources[phone] = append(in.Sources[phone], ip("192.168.1.20"))
	if _, _, err := profile.BuildTraced(c, raw, in); err == nil {
		t.Fatal("ambiguous source address accepted")
	}
}
