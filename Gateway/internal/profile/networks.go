package profile

import (
	"errors"
	"net/netip"
	"strings"
)

// The two packet sources share one stack. Reserve the same tunnel
// addresses even when only one source is attached.
func (b *compiler) reserveInterfaces(vm netip.Addr) error {
	b.hostIPs = make(map[netip.Addr]bool)
	for _, address := range b.input.HostAddresses {
		ip := address.WithZone("").Unmap()
		if ip.IsGlobalUnicast() {
			b.hostIPs[ip] = true
		}
	}
	if b.hostIPs[vm] || b.hostIPs[b.input.DNS6] {
		return errors.New("VM 网关与本机网口的地址冲突")
	}
	if vm.IsValid() {
		b.hostIPs[vm] = true
	}
	if host, err := netip.ParseAddr(b.c.Host); err == nil {
		b.hostIPs[host.Unmap()] = true
	}
	if b.input.DNS6.Is6() {
		b.hostIPs[b.input.DNS6] = true
	}
	b.tunnel6 = netip.MustParsePrefix("fdfe:dcba:9876::1/126")
	if (b.input.Local || b.input.Shared) && b.overlapsPhysical(b.tunnel6) {
		return errors.New("本机 IPv6 代理地址与家庭网络重叠")
	}
	for _, candidate := range []string{"172.19.0.1/30", "10.253.255.1/30", "192.168.254.1/30"} {
		tun := netip.MustParsePrefix(candidate)
		if !b.overlapsPhysical(tun) {
			b.tunnel4 = tun
			return nil
		}
	}
	return errors.New("家庭子网和本机代理地址冲突")
}

func (b *compiler) overlapsPhysical(prefix netip.Prefix) bool {
	if prefix.Overlaps(b.subnet) {
		return true
	}
	for _, onLink := range b.input.LANPrefixes {
		if onLink.IsValid() && onLink.Addr().IsGlobalUnicast() && prefix.Overlaps(onLink) {
			return true
		}
	}
	for ip := range b.hostIPs {
		if prefix.Contains(ip) {
			return true
		}
	}
	return false
}

// Validate pools before endpoints, so DNS server order cannot hide a
// conflict. sing-box accepts one FakeIP server with one or both families
// and requires at least two host bits in each address pool.
func (b *compiler) reserveFakePools(dns object) error {
	list, err := objects(dns, "servers")
	if err != nil {
		return err
	}
	for _, server := range list {
		if str(server["type"]) != "fakeip" {
			continue
		}
		if len(b.fakePools) != 0 {
			return errors.New("只能配置一个 FakeIP 服务器")
		}
		for _, field := range []string{"inet4_range", "inet6_range"} {
			raw, present := server[field]
			if !present {
				continue
			}
			prefix, err := netip.ParsePrefix(str(raw))
			if err != nil || !prefix.Masked().Addr().IsGlobalUnicast() || prefix.Addr().Is4In6() ||
				prefix.Addr().Is4() != (field == "inet4_range") ||
				prefix.Bits() > prefix.Addr().BitLen()-2 {
				return errors.New("FakeIP 地址范围无效")
			}
			prefix = prefix.Masked()
			if b.overlapsPhysical(prefix) || prefix.Overlaps(b.tunnel4) || prefix.Overlaps(b.tunnel6) ||
				(b.input.DNS6.Is6() && prefix.Overlaps(netip.PrefixFrom(b.input.DNS6, 64))) {
				return errors.New("FakeIP 地址范围与家庭网段、网关或本机代理重叠")
			}
			b.fakePools = append(b.fakePools, prefix)
		}
		if len(b.fakePools) == 0 {
			return errors.New("请为 FakeIP 指定地址范围")
		}
	}
	return nil
}

// Only assigned addresses and synthetic ranges are reserved. A real router,
// Pi-hole or proxy on another private address remains a valid upstream.
func (b *compiler) validUpstream(target string) bool {
	if !validServer(target) {
		return false
	}
	ip, err := netip.ParseAddr(target)
	if err != nil {
		host := strings.TrimSuffix(strings.ToLower(target), ".")
		return host != "localhost" && !strings.HasSuffix(host, ".localhost")
	}
	if b.hostIPs[ip] || b.tunnel4.Contains(ip) || b.tunnel6.Contains(ip) {
		return false
	}
	for _, pool := range b.fakePools {
		if pool.Contains(ip) {
			return false
		}
	}
	return true
}
