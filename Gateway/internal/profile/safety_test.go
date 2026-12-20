package profile_test

import (
	"net/netip"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
)

func expectError(t *testing.T, c *control.Settings, raw string, in profile.Input) {
	t.Helper()
	result, err := profile.Build(c, raw, in)
	if err == nil || result != "" {
		t.Fatal("unexpectedly accepted invalid profile")
	}
	if strings.Contains(err.Error(), "SecretMarker") {
		t.Fatal("diagnostic exposed private input")
	}
}

func TestImportedSettingsCannotClaimSystemResources(t *testing.T) {
	for name, extra := range map[string]string{
		"tun":                    `"inbounds":[{"type":"tun","auto_route":true}]`,
		"proxy":                  `"inbounds":[{"type":"mixed","listen":"0.0.0.0","listen_port":9090}]`,
		"controller":             `"experimental":{"clash_api":{"external_controller":"0.0.0.0:9090"}}`,
		"remote API":             `"services":[{"type":"api"}]`,
		"system endpoint":        `"endpoints":[{"type":"wireguard","system":true}]`,
		"logging":                `"log":{"output":"SecretMarker"}`,
		"certificate":            `"certificate":{"certificate_path":"SecretMarker"}`,
		"network namespaces":     `"network_namespaces":[{"path":"SecretMarker"}]`,
		"interface":              `"route":{"default_interface":"utun1"}`,
		"system discovery":       `"route":{"find_process":true}`,
		"lease files":            `"route":{"dhcp_lease_files":["SecretMarker"]}`,
		"DNS files":              `"dns":{"servers":[{"type":"hosts","path":"SecretMarker"}]}`,
		"DNS service":            `"dns":{"servers":[{"type":"dhcp"}]}`,
		"local rules":            `"route":{"rule_set":[{"type":"local","tag":"filter","path":"SecretMarker"}]}`,
		"remote initial path":    `"route":{"rule_set":[{"type":"remote","url":"https://rules.example/r.srs","initial_path":"SecretMarker","tag":"filter"}]}`,
		"unsafe nested tls":      `"route":{"rule_set":[{"type":"remote","url":"https://rules.example/r.srs","http_client":{"tls":{"client_key_path":"SecretMarker"}},"tag":"filter"}]}`,
		"remote local address":   `"route":{"rule_set":[{"type":"remote","url":"https://127.0.0.1/r.srs","tag":"filter"}]}`,
		"remote private address": `"route":{"rule_set":[{"type":"remote","url":"https://[fdab::123]/r.srs","tag":"filter"}]}`,
		"remote credentials":     `"route":{"rule_set":[{"type":"remote","url":"https://user:SecretMarker@rules.example/r.srs","tag":"filter"}]}`,
		"remote scheme":          `"route":{"rule_set":[{"type":"remote","url":"file:///SecretMarker","tag":"filter"}]}`,
		"remote DNS override":    `"dns":{"servers":[{"type":"https","server":"192.0.2.1","inet4_bind_address":"192.168.1.2"}]}`,
		"DNS recursion":          `"dns":{"servers":[{"type":"udp","server":"192.168.1.2"}]}`,
		"host DNS recursion":     `"dns":{"servers":[{"type":"udp","server":"192.168.1.10"}]}`,
		"v6 recursion":           `"dns":{"servers":[{"type":"udp","server":"fd00:1::53"}]}`,
		"listener case":          `"Inbounds":[]`,
		"nested case":            `"dns":{"servers":[{"type":"tls","server":"example.org","tls":{"Certificate_path":"SecretMarker"}}]}`,
		"override destination":   `"route":{"rules":[{"network":"tcp","action":"route","outbound":"direct","override_address":"127.0.0.1"}]}`,
		"bypass":                 `"route":{"rules":[{"network":"udp","action":"bypass"}]}`,
	} {
		t.Run(name, func(t *testing.T) {
			expectError(t, settings(), strings.TrimSuffix(direct, "}")+","+extra+"}", sources())
		})
	}
}

func TestInactiveSelectorsAndMissingReferencesRejectUpdate(t *testing.T) {
	for name, doc := range map[string]string{
		"missing group member":       `{"outbounds":[{"type":"selector","tag":"choice","outbounds":["missing"]}]}`,
		"empty group":                `{"outbounds":[{"type":"selector","tag":"empty","outbounds":[]}]}`,
		"self reference":             `{"outbounds":[{"type":"selector","tag":"A","outbounds":["A"]}]}`,
		"two group cycle":            `{"outbounds":[{"type":"selector","tag":"A","outbounds":["B"]},{"type":"urltest","tag":"B","outbounds":["A"]}]}`,
		"hidden cycle":               `{"outbounds":[{"type":"selector","tag":"A","outbounds":["direct","B"]},{"type":"direct","tag":"direct"},{"type":"socks","server":"node.example","tag":"B","detour":"A"}]}`,
		"resolver cycle":             `{"dns":{"servers":[{"type":"tls","tag":"dns","server":"dns.example","domain_resolver":"dns"}]},"outbounds":[{"type":"direct","tag":"direct"}]}`,
		"DNS outlet cycle":           `{"dns":{"servers":[{"type":"tls","tag":"srv","server":"192.0.2.1","detour":"proxy"}]},"outbounds":[{"type":"socks","tag":"proxy","server":"proxy.example","server_port":1080,"domain_resolver":"srv"}]}`,
		"unknown DNS":                `{"dns":{"final":"missing"},"outbounds":[{"type":"direct","tag":"direct"}]}`,
		"unknown resolver":           `{"route":{"default_domain_resolver":"missing"},"outbounds":[{"type":"direct","tag":"direct"}]}`,
		"unknown detour":             `{"outbounds":[{"type":"socks","tag":"a","server":"node.example","server_port":1080,"detour":"missing"}]}`,
		"missing route final":        `{"outbounds":[{"type":"direct","tag":"a"}],"route":{"final":"missing"}}`,
		"missing native route":       `{"outbounds":[{"type":"direct","tag":"a"}],"route":{"rules":[{"ip_is_private":true,"outbound":"missing"}]}}`,
		"unknown rule set":           `{"outbounds":[{"type":"direct","tag":"a"}],"route":{"rules":[{"rule_set":"missing","outbound":"a"}]}}`,
		"invalid outbounds":          `{"outbounds":"direct"}`,
		"duplicate tags":             `{"outbounds":[{"type":"direct","tag":"a"},{"type":"direct","tag":"a"}]}`,
		"duplicate JSON fields":      `{"outbounds":[],"outbounds":[{"type":"direct","tag":"a"}]}`,
		"escaped duplicate JSON key": `{"outbounds":[{"type":"tor","\u0074ype":"direct","tag":"a"}]}`,
		"mixed JSON case":            `{"outbounds":[{"Type":"tor","type":"direct","tag":"a"}]}`,
		"filesystem command":         `{"outbounds":[{"type":"tor","tag":"a","executable_path":"SecretMarker"}]}`,
		"private key file":           `{"outbounds":[{"type":"ssh","tag":"a","server":"node.example","private_key_path":"SecretMarker"}]}`,
		"bind override":              `{"outbounds":[{"type":"direct","tag":"a","bind_interface":"utun9"}]}`,
		"nested plugin":              `{"outbounds":[{"type":"shadowsocks","tag":"a","server":"node.example","plugin":"SecretMarker"}]}`,
		"automatic local check":      `{"outbounds":[{"type":"urltest","tag":"auto","outbounds":["default"],"url":"http://localhost/"},{"type":"direct","tag":"default"}]}`,
		"too deep":                   strings.Repeat("[", 100) + strings.Repeat("]", 100),
		"too large":                  strings.Repeat(" ", 2<<20) + direct,
		"trailing JSON":              direct + "{}",
		"trailing trash":             direct + "text",
		"nil root":                   "null",
	} {
		t.Run(name, func(t *testing.T) { expectError(t, settings(), doc, sources()) })
	}
}

func TestBadOverlayNeverReturnsPartialConfig(t *testing.T) {
	for name, mutate := range map[string]func(*control.Settings, *profile.Input){
		"missing inactive policy": func(c *control.Settings, _ *profile.Input) { c.Devices[printer].Outbound = "missing" },
		"missing inactive rule": func(c *control.Settings, _ *profile.Input) {
			c.Rules = []*control.Rule{{Mac: "local", Kind: "domain", Value: "test.example", Outbound: "missing"}}
		},
		"unknown selector":    func(c *control.Settings, _ *profile.Input) { c.Selections = map[string]string{"unknown": "one"} },
		"bad selected member": func(c *control.Settings, _ *profile.Input) { c.Selections = map[string]string{"choose": "direct"} },
		"malformed device":    func(c *control.Settings, _ *profile.Input) { c.Devices["wrong"] = nil },
		"wrong rule kind": func(c *control.Settings, _ *profile.Input) {
			c.Rules = []*control.Rule{{Kind: "action", Value: "reject", Outbound: "direct"}}
		},
		"wrong rule network": func(c *control.Settings, _ *profile.Input) {
			c.Rules = []*control.Rule{{Kind: "ip_cidr", Value: "192.168.1.0/72", Outbound: "one"}}
		},
		"wrong rule host": func(c *control.Settings, _ *profile.Input) {
			c.Rules = []*control.Rule{{Kind: "domain", Value: "https://bad.example", Outbound: "one"}}
		},
		"unsupported NIC": func(c *control.Settings, _ *profile.Input) { c.Port = "utun3" },
		"missing port":    func(c *control.Settings, _ *profile.Input) { c.Port = "" },
		"empty subnet":    func(c *control.Settings, _ *profile.Input) { c.Prefix = 32 },
		"invalid VM":      func(c *control.Settings, _ *profile.Input) { c.Vm = c.Host },
		"broadcast VM":    func(c *control.Settings, _ *profile.Input) { c.Vm = "192.168.1.255" },
		"invalid MTU":     func(_ *control.Settings, in *profile.Input) { in.MTU = 1180 },
		"no valid ULA":    func(_ *control.Settings, in *profile.Input) { in.DNS6 = ip("fe80::1") },
		"bad snapshot": func(_ *control.Settings, in *profile.Input) {
			in.Sources["SecretMarker"] = []netip.Addr{ip("192.168.1.22")}
		},
	} {
		t.Run(name, func(t *testing.T) { c, in := settings(), sources(); mutate(c, &in); expectError(t, c, policy, in) })
	}
	expectError(t, nil, policy, sources())
}

func TestOfflineMACNeverBecomesWildcardAndInversionSurvives(t *testing.T) {
	c := settings()
	in := sources()
	raw := `{"outbounds":[{"type":"direct","tag":"default"},{"type":"direct","tag":"exception"}],
	"route":{"final":"default","rules":[{"source_mac_address":"02:00:00:00:00:aa","invert":true,"outbound":"exception"}]}}`
	parsed := compile(t, c, raw, in)
	if got := route(t, parsed, "192.168.1.20", "203.0.113.2", "", 443); got != "default" {
		t.Fatal(got)
	}
	if got := route(t, parsed, "192.168.1.21", "203.0.113.2", "", 443); got != "exception" {
		t.Fatal(got)
	}
	delete(in.Sources, tv)
	parsed = compile(t, c, raw, in)
	if got := route(t, parsed, "192.168.1.20", "203.0.113.2", "", 443); got != "exception" {
		t.Fatal("lost negation", got)
	}
	raw = strings.Replace(raw, `"invert":true`, `"invert":false`, 1)
	parsed = compile(t, c, raw, in)
	if got := route(t, parsed, "192.168.1.20", "203.0.113.2", "", 443); got != "default" {
		t.Fatal("matched inactive device", got)
	}
}

func FuzzSubscriptionDecoding(f *testing.F) {
	f.Add(direct)
	f.Add(policy)
	f.Add(`{"outbounds":[{"tag":"a","type":"direct"}],"dns":{"servers":[{"type":"udp","server":"192.0.2.1"}]}}`)
	f.Add(`{"route":{"rule_set":{}}}`)
	f.Add(`{"outbounds":[[]]}`)
	f.Fuzz(func(t *testing.T, raw string) {
		cfg, err := profile.Build(settings(), raw, sources())
		if err != nil && cfg != "" {
			t.Fatal("leaked partial configuration")
		}
	})
}
