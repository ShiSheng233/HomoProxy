//go:build with_gvisor && with_wireguard && with_tailscale

package profile_test

import (
	"context"
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/option"
	boxrule "github.com/sagernet/sing-box/route/rule"
)

func TestEndpointFileRoutingPreservesOrderingAndDNS(t *testing.T) {
	c := settings()
	c.Devices[tv].Outbound = "not-in-file"
	c.Rules = []*control.Rule{{Kind: "domain", Value: "ignored.example", Outbound: "not-in-file"}}
	in := sources()
	in.Shared, in.FileRouting = true, true
	const raw = `{
		"outbounds":[{"type":"direct","tag":"d"},{"type":"direct","tag":"other"}],
		"dns":{"servers":[{"type":"https","server":"resolver.example","tag":"encrypted","detour":"d"}],"final":"encrypted"},
		"route":{"final":"d","rule_set":[{"type":"inline","tag":"local","rules":[{"domain_suffix":"native.example"}]}],
		 "rules":[{"port":53,"action":"route","outbound":"other"},
		          {"source_mac_address":"02:00:00:00:00:aa","action":"reject"},
		          {"rule_set":["local"],"outbound":"other"}]}}`
	result, book, err := profile.BuildTraced(c, raw, in)
	if err != nil {
		t.Fatal(err)
	}
	var before, after map[string]any
	if json.Unmarshal([]byte(raw), &before) != nil || json.Unmarshal([]byte(result), &after) != nil {
		t.Fatal("invalid JSON")
	}
	prior, generated := before["route"].(map[string]any), after["route"].(map[string]any)
	for _, key := range []string{"rules", "rule_set", "final"} {
		if !reflect.DeepEqual(prior[key], generated[key]) {
			t.Fatalf("changed file routing field %s", key)
		}
	}
	if !reflect.DeepEqual(before["dns"], after["dns"]) || generated["default_domain_resolver"] != nil {
		t.Fatal("declared DNS settings were replaced or an extra resolver was added")
	}
	if generated["default_interface"] != "en5" || generated["find_neighbor"] != true ||
		book.Neighbors["192.168.1.20"] != tv || len(book.Rules) != 3 {
		t.Fatal("missing egress, device table or file rule provenance")
	}
	for i, source := range book.Rules {
		if source.Kind != "profile" || source.Number != int32(i+1) {
			t.Fatal("renumbered original rules")
		}
	}
	compile(t, c, raw, in)
	bare := compile(t, c, direct, in)
	if len(bare.Route.Rules) != 0 || len(bare.DNS.Servers) != 1 {
		t.Fatal("bare file must have an empty route table and an independent resolver")
	}
}

const endpointTransit = `{"endpoints":[{"type":"tailscale","tag":"mesh","hostname":"fixture",
    "advertise_routes":["192.168.1.0/24"],"advertise_exit_node":true}],
	"outbounds":[{"type":"direct","tag":"local"},{"type":"direct","tag":"internet"}],
	"route":{"final":"internet","rules":[
	{"inbound":"mesh","port":22,"action":"reject"},
	{"inbound":"mesh","port":8080,"ip_cidr":["127.0.0.1/32","::1/128"],"outbound":"local"},
	{"domain_suffix":"test.example","outbound":"local"}]}}`

func peerAction(t *testing.T, opt option.Options, tag, dst string, port uint16) string {
	t.Helper()
	m := metadata("100.64.1.1", dst, "", port)
	m.Inbound, m.InboundType = tag, "tailscale"
	for _, raw := range opt.Route.Rules {
		rule, err := boxrule.NewRule(context.Background(), nil, raw, true)
		if err != nil {
			t.Fatal(err)
		}
		m.ResetRuleCache()
		if rule.Match(&m) {
			if a, ok := rule.Action().(*boxrule.RuleActionRoute); ok {
				return a.Outbound
			}
			return rule.Action().Type()
		}
	}
	return opt.Route.Final
}

func TestEndpointLocalAuthorizationAndApprovedTransit(t *testing.T) {
	in := sources()
	in.Shared = true
	for _, file := range []bool{false, true} {
		in.FileRouting, in.AllowEndpointAccess = file, false
		expectError(t, settings(), endpointTransit, in)
		onlyInbound := `{"endpoints":[{"type":"tailscale","tag":"mesh"}],"outbounds":[{"type":"direct","tag":"d"}],
			"route":{"rules":[{"inbound":"mesh","port":80,"outbound":"d"}]}}`
		expectError(t, settings(), onlyInbound, in)
		in.AllowEndpointAccess = true
		opt := compile(t, settings(), endpointTransit, in)
		_, book, err := profile.BuildTraced(settings(), endpointTransit, in)
		if err != nil || !book.AllowEndpointAccess || !slices.Contains(book.EndpointProtected, "192.168.1.10") ||
			!slices.Contains(book.EndpointProtected, "192.168.1.0/24") || !slices.Contains(book.EndpointProtected, "172.19.0.0/30") {
			t.Fatalf("transit protection is incomplete: %v", err)
		}
		if peerAction(t, opt, "mesh", "127.0.0.1", 22) != "reject" ||
			peerAction(t, opt, "mesh", "::1", 8080) != "local" ||
			peerAction(t, opt, "mesh", "203.0.113.1", 443) != "internet" {
			t.Fatal("native ingress rules or transit final ignored")
		}
		if file {
			if len(book.Rules) != 3 || book.Rules[2].Kind != "profile" || book.Rules[2].Number != 3 ||
				peerAction(t, opt, "mesh", "192.168.1.33", 443) != "internet" {
				t.Fatal("file rules reordered or rewritten")
			}
		} else if peerAction(t, opt, "mesh", "192.168.1.33", 443) != "homoproxy-peer-direct" ||
			peerAction(t, opt, "mesh", "192.168.1.33", 22) != "reject" {
			t.Fatal("ordinary gateway did not honor subnet and explicit deny")
		}
		// No publication does not require permission in either mode.
		in.AllowEndpointAccess = false
		plain := compile(t, settings(), `{`+sampleEndpoints+`}`, in)
		if file && len(plain.Route.Rules) != 0 {
			t.Fatal("file mode added an ingress rule")
		}
	}
}

func TestEndpointRejectsRouteLoopsAndForeignAdvertisements(t *testing.T) {
	in := sources()
	in.AllowEndpointAccess = true
	for _, file := range []bool{false, true} {
		in.FileRouting = file
		for _, invalid := range []string{
			strings.Replace(endpointTransit, "192.168.1.0/24", "0.0.0.0/0", 1),
			strings.Replace(endpointTransit, "192.168.1.0/24", "192.168.0.0/16", 1),
			strings.Replace(endpointTransit, "192.168.1.0/24", "10.0.0.0/24", 1),
			strings.Replace(endpointTransit, `"final":"internet"`, `"final":"mesh"`, 1),
			strings.Replace(endpointTransit, `"outbound":"local"`, `"outbound":"mesh"`, 1),
			strings.Replace(endpointTransit, `"advertise_exit_node":true`, `"advertise_exit_node":true,"exit_node":"100.64.0.8"`, 1),
			strings.Replace(endpointTransit, `"type":"direct","tag":"internet"`, `"type":"selector","tag":"internet","outbounds":["mesh","local"]`, 1),
		} {
			expectError(t, settings(), invalid, in)
		}
	}
}

func TestEndpointFileRouteCannotReflectLocalService(t *testing.T) {
	in := sources()
	in.AllowEndpointAccess, in.FileRouting = true, true
	const raw = `{"endpoints":[{"type":"tailscale","tag":"mesh"}],
		"outbounds":[{"type":"direct","tag":"local"},{"type":"selector","tag":"all","outbounds":["local","mesh"]}],
		"route":{"rules":[{"port":8080,"outbound":"all"},{"inbound":"mesh","port":8080,"outbound":"local"}]}}`
	expectError(t, settings(), raw, in)
	compile(t, settings(), strings.Replace(raw, `{"port":8080`, `{"inbound":"tun-in","port":8080`, 1), in)
}
