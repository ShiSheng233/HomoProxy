//go:build with_wireguard && with_tailscale && with_gvisor

package profile_test

import (
	"context"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/option"
	boxrule "github.com/sagernet/sing-box/route/rule"
)

const sampleEndpoints = `"endpoints":[
  {"type":"wireguard","system":false,"listen_port":0,"address":"10.70.1.2/32",
   "private_key":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
   "peers":[{"address":"wg.example","port":51820,"allowed_ips":["0.0.0.0/0","::/0"],
   "public_key":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="}]},
  {"type":"tailscale","tag":"tail","system_interface":false,"advertise_exit_node":false,
   "ssh_server":{"enabled":false},"accept_routes":true,"control_url":"https://head.example",
   "exit_node":"100.80.0.8","hostname":"offline-example"}]`

func TestEndpointOnlyAndNativeTags(t *testing.T) {
	in := sources()
	in.Shared = true
	base := `{` + sampleEndpoints + `}`
	options := compile(t, settings(), base, in)
	if len(options.Outbounds) != 0 || len(options.Endpoints) != 2 || options.Route.Final != "" ||
		options.Endpoints[0].Tag != "0" || options.Endpoints[1].Tag != "tail" {
		t.Fatal("implicit destination or automatic tag changed")
	}
	wg := options.Endpoints[0].Options.(*option.WireGuardEndpointOptions)
	ts := options.Endpoints[1].Options.(*option.TailscaleEndpointOptions)
	if wg.System || len(wg.Peers) != 1 || wg.Peers[0].Address != "wg.example" || ts.SystemInterface ||
		!ts.AcceptRoutes || ts.ExitNode != "100.80.0.8" || ts.StateDirectory != "" || ts.TaildropDirectory != "" {
		t.Fatal("did not preserve user-space endpoint options")
	}
	for _, tag := range []string{"0", "tail"} {
		raw := `{` + sampleEndpoints + `,"route":{"final":"` + tag + `"}}`
		if opt := compile(t, settings(), raw, in); opt.Route.Final != tag {
			t.Fatal("endpoint was not usable as a final outbound")
		}
	}
	if actual := compile(t, settings(), `{"outbounds":[{"type":"direct","tag":""}]}`, in); actual.Outbounds[0].Tag != "0" {
		t.Fatal("missing automatic outbound tag")
	}
}

func TestEndpointDeviceSelectionExceptionAndIngressGuard(t *testing.T) {
	c := settings()
	c.Devices[tv].Outbound = "0"
	c.Rules = []*control.Rule{{Kind: "domain_suffix", Value: "video.example", Mac: tv, Outbound: "tail"}}
	c.Selections = map[string]string{"choice": "tail"}
	raw := `{` + sampleEndpoints + `,
	  "outbounds":[{"type":"selector","tag":"choice","outbounds":["0","tail"],"default":"0"}],
	  "route":{"final":"choice","rules":[{"domain_suffix":"vpn.example","outbound":"0"}]}}`
	opt := compile(t, c, raw, sources())
	if opt.Outbounds[0].Options.(*option.SelectorOutboundOptions).Default != "tail" {
		t.Fatal("selector did not accept endpoint")
	}
	for _, tc := range []struct{ source, domain, want string }{
		{"192.168.1.20", "example.net", "0"},
		{"192.168.1.20", "app.video.example", "tail"},
		{"192.168.1.21", "app.vpn.example", "0"},
		{"192.168.1.21", "example.net", "choice"},
	} {
		if got := route(t, opt, tc.source, "203.0.113.20", tc.domain, 443); got != tc.want {
			t.Fatalf("got %q, want %q", got, tc.want)
		}
	}
	_, book, err := profile.BuildTraced(c, raw, sources())
	if err != nil || len(book.Rules) != len(opt.Route.Rules) || book.Rules[0].Kind != "builtin" ||
		book.Rules[0].Match != "reject" || book.Rules[1].Match != "hijack-dns" ||
		book.Rules[3].Kind != "exception" || book.Rules[4].Kind != "device" {
		t.Fatalf("missing ingress guard or shifted rule provenance: %v", err)
	}
	guard, err := boxrule.NewRule(context.Background(), nil, opt.Route.Rules[0], true)
	if err != nil || guard.Action().Type() != "reject" {
		t.Fatalf("wrong endpoint guard: %v", err)
	}
	for _, tag := range []string{"0", "tail", "tun-in"} {
		for _, port := range []uint16{53, 443} {
			meta := metadata("100.70.0.9", "192.168.1.9", "", port)
			meta.Inbound = tag
			if guard.Match(&meta) != (tag != "tun-in") {
				t.Fatal("endpoint traffic reached an ordinary route or blocked a household source")
			}
		}
	}
}

func TestEndpointDNSHostsAndAppleTLS(t *testing.T) {
	raw := `{` + sampleEndpoints + `,"dns":{"servers":[
		{"type":"hosts","tag":"private","predefined":{"Printer.home.arpa":["192.168.1.22","fd00:1::22"]}},
		{"type":"tailscale","tag":"magic","endpoint":"tail","accept_search_domain":true},
		{"type":"tls","tag":"normal","server":"192.0.2.8","tls":{"enabled":true,"engine":"apple","server_name":"dns.example"}}
	],"final":"normal","rules":[{"domain_suffix":"ts.net","server":"magic"}]}}`
	opt := compile(t, settings(), raw, sources())
	host := opt.DNS.Servers[0].Options.(*option.HostsDNSServerOptions)
	magic := opt.DNS.Servers[1].Options.(*option.TailscaleDNSServerOptions)
	dns := opt.DNS.Servers[2].Options.(*option.RemoteTLSDNSServerOptions)
	if len(host.Path) != 1 || host.Path[0] != "/dev/null" || host.Predefined.Size() != 1 ||
		magic.Endpoint != "tail" || !magic.AcceptSearchDomain || dns.TLS.Engine != "apple" ||
		opt.Route.DefaultDomainResolver.Server != "normal" {
		t.Fatal("incorrect isolated DNS or bootstrap resolver")
	}
}

func TestEndpointRejectUnsafeAndAmbiguousSettings(t *testing.T) {
	for _, field := range []string{
		`"system_interface":true`, `"system_interface_name":"en0"`, `"system_interface_mtu":1400`,
		`"listen_port":1234`, `"relay_server_port":0`, `"relay_server_static_endpoints":["192.168.1.2:999"]`,
		`"state_directory":"SecretMarker"`, `"taildrop_directory":"SecretMarker"`,
		`"advertise_routes":["192.168.1.0/24"]`, `"advertise_exit_node":true`,
		`"ssh_server":true`, `"ssh_server":{"enabled":true}`, `"control_url":"http://control.example"`,
		`"control_url":"https://SecretMarker@control.example"`, `"control_url":"https://192.168.1.2"`,
		`"tag":"tun-in"`, `"bind_interface":"utun1"`, `"detour":"0"`,
	} {
		expectError(t, settings(), `{"endpoints":[{"type":"tailscale",`+field+`}]}`, sources())
	}
	for _, raw := range []string{
		`{"endpoints":[{"type":"openvpn"}]}`,
		`{"endpoints":[{"type":"tailscale","tag":"direct"}]}`,
		`{"endpoints":[{"type":"tailscale"}],"outbounds":[{"type":"direct"}]}`,
		`{` + sampleEndpoints + `,"outbounds":[{"type":"direct","tag":"tail"}]}`,
		`{` + sampleEndpoints + `,"dns":{"servers":[{"type":"tailscale","endpoint":"0"}]}}`,
		`{` + sampleEndpoints + `,"dns":{"servers":[{"type":"tailscale","endpoint":"tail"},{"type":"tailscale","endpoint":"tail"}]}}`,
		`{` + sampleEndpoints + `,"dns":{"servers":[{"type":"tailscale","tag":"ts","endpoint":"tail"}]},"route":{"default_domain_resolver":"ts"}}`,
		`{` + sampleEndpoints + `,"dns":{"servers":[{"type":"udp","server":"192.0.2.53","tag":"wg-dns","detour":"0"}]},"route":{"default_domain_resolver":"wg-dns"}}`,
		`{` + sampleEndpoints + `,"dns":{"servers":[{"type":"hosts","path":"/tmp/SecretMarker","predefined":{"x.example":"192.0.2.8"}}]}}`,
		`{` + sampleEndpoints + `,"dns":{"servers":[{"type":"hosts","predefined":{"x.example":{"path":"SecretMarker"}}}]}}`,
		`{` + strings.Replace(sampleEndpoints, `"system":false`, `"system":true`, 1) + `}`,
		`{` + strings.Replace(sampleEndpoints, `"listen_port":0`, `"listen_port":51820`, 1) + `}`,
		`{` + strings.Replace(sampleEndpoints, `"port":51820`, `"port":0`, 1) + `}`,
		`{` + strings.Replace(sampleEndpoints, `"wg.example"`, `"192.168.1.2"`, 1) + `}`,
	} {
		expectError(t, settings(), raw, sources())
	}
}
