package profile_test

import (
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/option"
)

func TestImplicitDirectAndOptionalDefaults(t *testing.T) {
	c := settings()
	c.Devices[tv].Outbound = "direct"
	for _, document := range []string{
		`{}`, `{"outbounds":[],"endpoints":[]}`,
		`{"route":{"final":"","rules":[{"port":443,"outbound":"direct"}]}}`,
		`{"route":{"final":"direct"}}`,
		`{"dns":{"servers":[{"type":"udp","tag":"","server":"192.0.2.53","detour":"","domain_resolver":""}],"final":""}}`,
	} {
		opt := compile(t, c, document, sources())
		if route(t, opt, "192.168.1.20", "203.0.113.8", "", 443) != "direct" {
			t.Fatal("policy lost the implicit direct outbound")
		}
		if opt.Route.Final == "direct" && (len(opt.Outbounds) != 1 || opt.Outbounds[0].Tag != "direct") {
			t.Fatal("explicit direct final had no destination")
		}
	}
	for _, mutation := range []string{
		`"tcp_multi_path":false,"bind_interface":"","inet4_bind_address":null,"inet6_bind_address":""`,
		`"network_strategy":null,"fallback_network_type":[],"bind_address_no_port":false,"routing_mark":0`,
		`"protect_path":"","netns":null,"domain_resolver":"","detour":""`,
	} {
		compile(t, c, strings.Replace(direct, `"tag":"direct"`, `"tag":"direct",`+mutation, 1), sources())
	}
	compile(t, settings(), `{"outbounds":[{"type":"http","tag":"a","server":"proxy.example","server_port":8080,
		"headers":{"X-Empty":"","X-Optional":[""]},"tls":{"engine":"","kernel_tx":false,"kernel_rx":false}}]}`, sources())
	for _, bad := range []string{`"tcp_multi_path":true`, `"protect_path":"secret"`, `"network_strategy":"fallback"`, `"routing_mark":1`, `"inet6_bind_address":"::1"`} {
		expectError(t, c, strings.Replace(direct, `"tag":"direct"`, `"tag":"direct",`+bad, 1), sources())
	}
}

func TestStandaloneIndependentIPv6DNS(t *testing.T) {
	c := settings()
	c.Vm, c.Dns = "", "2001:db8::53"
	in := profile.Input{Local: true}
	opt := compile(t, c, `{}`, in)
	if opt.DNS.Servers[0].Options.(*option.RemoteDNSServerOptions).Server != c.Dns {
		t.Fatal("lost independent IPv6 DNS")
	}
	c.Vm = "192.168.1.2"
	expectError(t, c, `{}`, sources())
	c.Vm, c.Dns = "", "fdfe:dcba:9876::2"
	expectError(t, c, `{}`, in)
	c.Dns = "fe80::1%en0"
	expectError(t, c, `{}`, in)
}
