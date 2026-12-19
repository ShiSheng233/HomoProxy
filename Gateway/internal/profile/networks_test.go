package profile_test

import (
	"fmt"
	"net/netip"
	"testing"

	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/option"
)

func TestMacTunnelRemainsDualStackWithHomeIPv6Off(t *testing.T) {
	c := settings()
	c.Ipv6 = false
	local := profile.Input{Local: true}
	home := profile.Input{}
	mac := compile(t, c, direct, local).Inbounds[0].Options.(*option.TunInboundOptions)
	lan := compile(t, c, direct, home).Inbounds[0].Options.(*option.TunInboundOptions)
	if len(mac.Address) != 2 || mac.Address[1].String() != "fdfe:dcba:9876::1/126" ||
		len(lan.Address) != 1 || !lan.Address[0].Addr().Is4() {
		t.Fatalf("wrong address families: local=%v gateway=%v", mac.Address, lan.Address)
	}
	local.MTU = 1200
	expectError(t, c, direct, local)
	home.MTU = 1200
	compile(t, c, direct, home)
	c.Ipv6 = true
	local.MTU = 1500
	compile(t, c, direct, local) // no VM exists yet
	expectError(t, c, direct, home)
}

func upstreamDNS(address string) string {
	return fmt.Sprintf(`{"dns":{"servers":[{"type":"udp","tag":"home","server":%q}]},
		"outbounds":[{"type":"direct","tag":"direct"}]}`, address)
}

func upstreamProxy(address string) string {
	return fmt.Sprintf(`{"outbounds":[{"type":"socks","tag":"node","server":%q,"server_port":1080}]}`, address)
}

func TestUpstreamsNeverPointBackAtEitherEngine(t *testing.T) {
	c := settings()
	for _, local := range []bool{false, true} {
		in := sources()
		in.Local = local
		in.HostAddresses = []netip.Addr{ip(c.Host), ip("::ffff:192.168.1.91"), ip("2001:db8:1::10"), ip("fe80::1%en0")}
		for _, target := range []string{
			c.Host, c.Vm, "192.168.1.91", "2001:0DB8:1::10", "FD00:0001::0053",
			"172.19.0.1", "172.19.0.2", "fdfe:dcba:9876::1", "fdfe:dcba:9876::2",
			"localhost", "test.LOCALHOST.", "::1", "127.0.0.1", "::ffff:192.168.1.2",
		} {
			t.Run(fmt.Sprintf("local=%v/%s", local, target), func(t *testing.T) {
				expectError(t, c, upstreamDNS(target), in)
				expectError(t, c, upstreamProxy(target), in)
			})
		}
		for _, target := range []string{c.Router, "192.168.1.53", "10.1.0.4", "fd00:1::4", "2001:db8:1::53", "resolver.home.arpa"} {
			compile(t, c, upstreamDNS(target), in)
			compile(t, c, upstreamProxy(target), in)
		}
		for _, fallback := range []string{"172.19.0.2", "192.168.1.91"} {
			bad := settings()
			bad.Dns = fallback
			expectError(t, bad, direct, in)
		}
	}
}

func TestBothProfilesReserveTheActualTunnelOnly(t *testing.T) {
	c := settings()
	c.Vm, c.Host, c.Router, c.Dns = "172.19.0.5", "172.19.0.15", "172.19.0.1", "172.19.0.1"
	for _, local := range []bool{false, true} {
		in := profile.Input{Local: local, DNS6: ip("fd00:1::53"), LANPrefixes: []netip.Prefix{netip.MustParsePrefix("10.253.255.8/24")}}
		opt := compile(t, c, upstreamDNS(c.Router), in)
		if local && opt.Inbounds[0].Options.(*option.TunInboundOptions).Address[0].String() != "192.168.254.1/30" {
			t.Fatal("fallback ignored a local address alias")
		}
		// The original candidate and the alias both represent real networks.
		compile(t, c, upstreamProxy("172.19.0.2"), in)
		compile(t, c, upstreamDNS("10.253.255.1"), in)
		expectError(t, c, upstreamDNS("192.168.254.2"), in)
		expectError(t, c, upstreamProxy("192.168.254.1"), in)
	}
}

func TestFakeIPPoolsSeparateFromPhysicalAndTunnelAddresses(t *testing.T) {
	const pattern = `{"dns":{"servers":[
		{"type":"fakeip","tag":"virtual",%s},
		{"type":"https","server":"resolver.example","tag":"secure"}
	],"rules":[{"query_type":["A","AAAA"],"server":"virtual"}]},
	"outbounds":[{"type":"direct","tag":"direct"}]}`
	for _, local := range []bool{false, true} {
		c, in := settings(), sources()
		in.Local = local
		in.LANPrefixes = []netip.Prefix{netip.MustParsePrefix("10.8.1.2/24"), netip.MustParsePrefix("2001:db8:91::/64")}
		in.HostAddresses = []netip.Addr{ip("10.31.0.7")}
		for _, spec := range []string{
			`"inet4_range":"192.168.1.180/25"`, `"inet4_range":"192.168.0.0/16"`,
			`"inet4_range":"172.19.0.0/30"`, `"inet4_range":"10.8.0.0/16"`,
			`"inet4_range":"10.31.0.0/24"`, `"inet6_range":"2001:db8:91::/80"`,
			`"inet6_range":"fdfe:dcba:9876::/64"`, `"inet6_range":"fd00:1::/48"`,
			`"inet4_range":"198.18.0.0/31"`, `"inet6_range":"2001:2::/127"`,
			`"inet4_range":"2001:2::/48"`, `"inet6_range":"198.18.0.0/15"`, `"inet6_range":"invalid"`,
		} {
			t.Run(fmt.Sprintf("local=%v/%s", local, spec), func(t *testing.T) {
				expectError(t, c, fmt.Sprintf(pattern, spec), in)
			})
		}
		normal := fmt.Sprintf(pattern, `"inet4_range":"198.18.0.0/15","inet6_range":"2001:2::/48"`)
		options := compile(t, c, normal, in)
		if options.DNS.Final != "secure" || options.Route.DefaultDomainResolver.Server != "homoproxy-upstream" {
			t.Fatal("the synthetic pool or bootstrap was selected instead of the configured resolver")
		}
		// A pool can be declared after the conflicting upstream.
		expectError(t, c, `{"dns":{"servers":[{"type":"udp","tag":"up","server":"198.18.0.2"},
		    {"type":"fakeip","tag":"fake","inet4_range":"198.18.0.0/15"}]},
		    "outbounds":[{"type":"direct","tag":"direct"}]}`, in)
		expectError(t, c, `{"dns":{"servers":[{"type":"fakeip","tag":"virtual","inet6_range":"2001:2::/48"}]},
		    "outbounds":[{"type":"socks","tag":"node","server":"2001:2::20","server_port":1080}]}`, in)
	}
}
