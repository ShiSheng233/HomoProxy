package control

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
)

// Collect actual addresses, not masked networks. An adapter on a second port
// can still own an address on the selected LAN. Tests with a synthetic port
// may omit its MAC; vmbridge only reports six-byte physical addresses.
func physicalHost(ports []vmbridge.Interface) lan.HostIdentity {
	h := lan.HostIdentity{MACs: make(map[lan.MAC]bool), Addresses: make(map[netip.Addr]bool)}
	for _, p := range ports {
		if mac, err := lan.ParseMAC(p.MAC); err == nil {
			h.MACs[mac] = true
		}
		for _, addrs := range [][]string{p.IPv4, p.IPv6} {
			for _, raw := range addrs {
				text, _, _ := strings.Cut(raw, "/")
				if ip, err := netip.ParseAddr(text); err == nil && !ip.IsUnspecified() && !ip.IsMulticast() {
					h.Addresses[ip.WithZone("").Unmap()] = true
				}
			}
		}
	}
	return h
}

// Inventory order can change between scans. Hash only link facts, never
// counters, timestamps, group selections or profile contents.
func linkEpoch(ports []vmbridge.Interface) string {
	if len(ports) == 0 {
		return ""
	}
	var facts []string
	for _, p := range ports {
		facts = append(facts, fmt.Sprintf("%s|%s|%s|%t|%t", p.Name, strings.ToLower(p.MAC), p.Kind, p.Up, p.Running))
		if p.Primary {
			facts = append(facts, p.Name+"|primary|"+p.PrimaryIPv4+"|"+strings.Join(p.DNS, ","))
		}
		for _, addresses := range [][]string{p.IPv4, p.IPv6} {
			for _, raw := range addresses {
				// Preserve the actual address and prefix length: a rotation
				// within the same subnet can change the host's reserved IPs.
				if ip, err := netip.ParsePrefix(raw); err == nil {
					raw = ip.String()
				}
				facts = append(facts, p.Name+"|"+raw)
			}
		}
	}
	slices.Sort(facts)
	sum := sha256.Sum256([]byte(strings.Join(slices.Compact(facts), "\n")))
	return hex.EncodeToString(sum[:12])
}

var globalIPv6 = netip.MustParsePrefix("2000::/3")

// Every physical host address is reserved, but only the selected interface
// supplies on-link networks. Never promote an unrelated interface's routes.
func physicalInput(name string, ports []vmbridge.Interface) profile.Input {
	var input profile.Input
	for ip := range physicalHost(ports).Addresses {
		input.HostAddresses = append(input.HostAddresses, ip)
	}
	slices.SortFunc(input.HostAddresses, netip.Addr.Compare)
	for _, p := range ports {
		if p.Name != name {
			continue
		}
		for _, addresses := range [][]string{p.IPv4, p.IPv6} {
			for _, raw := range addresses {
				prefix, err := netip.ParsePrefix(raw)
				if err != nil {
					continue
				}
				ip := prefix.Addr()
				if ip.Is4() && prefix.Bits() >= 8 && ip.IsGlobalUnicast() ||
					ip.Is6() && !ip.Is4In6() && prefix.Bits() >= 48 && (globalIPv6.Contains(ip) || ip.IsPrivate()) {
					input.LANPrefixes = append(input.LANPrefixes, prefix.Masked())
				}
			}
		}
	}
	slices.SortFunc(input.LANPrefixes, netip.Prefix.Compare)
	input.LANPrefixes = slices.Compact(input.LANPrefixes)
	return input
}

func (s *Server) localInput(c *pb.Settings) profile.Input {
	input := physicalInput(c.Port, s.ports)
	input.Local = true
	input.MTU = 1500
	if s.live != nil && c.Ipv6 {
		input.DNS6 = lan.DNS6(s.live.link.MAC())
	}
	return input
}

func rejectHostClient(cfg *pb.Settings, h lan.HostIdentity) error {
	self := func(mac string) bool {
		m, err := lan.ParseMAC(mac)
		return err == nil && h.MACs[m]
	}
	local := func(raw string) bool {
		ip, err := netip.ParseAddr(raw)
		return err == nil && h.Addresses[ip.Unmap()]
	}
	if local(cfg.Vm) {
		return errors.New("VM 地址已被 Mac 占用，请选择其他地址")
	}
	if local(cfg.Router) || local(cfg.Dns) {
		return errors.New("主路由器和独立 DNS 不能使用本机地址")
	}
	for key, policy := range cfg.Devices {
		if self(key) {
			return errors.New("不能将本机网口添加为家庭设备，请使用本机代理")
		}
		if local(policy.GetFixed()) {
			return errors.New("不能将本机地址分配给其他设备")
		}
	}
	for _, rule := range cfg.Rules {
		if self(rule.GetMac()) {
			return errors.New("本机网口不能作为家庭设备，请选择本机规则")
		}
	}
	return nil
}

// Keep packet admission and the active ownership table in sync even when
// the stored settings did not change (for example, after IPv6 rotation).
func (s *session) protect(ports []vmbridge.Interface) error {
	h := physicalHost(ports)
	p, err := checkedPort(s.change.Config, ports, h)
	if len(ports) != 0 {
		s.ioMu.Lock()
		out, conflict := s.lan.ProtectHost(h, s.plat.now())
		sent := s.emit(out)
		s.ioMu.Unlock()
		if !sent {
			return errors.New("无法保存本机地址变化")
		}
		if err == nil && conflict != nil {
			return errors.New("网关与本机网口地址冲突，请检查设置")
		}
	}
	if err != nil {
		return err
	}
	if s.portMAC != "" && !strings.EqualFold(s.portMAC, p.MAC) {
		return errors.New("有线网卡已更换，正在重新检查网关地址")
	}
	s.refreshInput(physicalInput(p.Name, ports))
	return nil
}

// Changing an address may invalidate a proxy/DNS endpoint. Recompile only
// when the effective address set changes. An unsafe old worker must not
// continue forwarding; DHCP remains independent and can still renew leases.
func (s *session) refreshInput(next profile.Input) {
	old := s.physical.Load()
	if old != nil && slices.Equal(old.HostAddresses, next.HostAddresses) &&
		slices.Equal(old.LANPrefixes, next.LANPrefixes) {
		return
	}
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	s.physical.Store(&next)
	s.retryAt = time.Time{}
	if s.current == nil {
		return
	}
	if err := s.update(s.change, s.owners(), false); err != nil {
		if s.current != nil {
			s.current.active.Store(false)
			_ = s.current.Close()
			s.current = nil
		}
		s.fault = "本机网络地址已变化，请检查代理和 DNS 设置"
		s.retryAt = s.plat.now().Add(10 * time.Second)
	}
}

// Network Extension exclusions are explicit on-link IPv6 prefixes, never a
// default route. This matches the checks in the macOS tunnel provider.
func localIPv6(p vmbridge.Interface, vmDNS netip.Addr) ([]string, error) {
	tunnel := netip.MustParsePrefix("fdfe:dcba:9876::/126")
	seen := make(map[netip.Prefix]bool)
	add := func(prefix netip.Prefix) error {
		if prefix.Bits() < 48 {
			return errors.New("有线网口的 IPv6 前缀过宽，请检查家庭网段")
		}
		prefix = prefix.Masked()
		if prefix.Overlaps(tunnel) {
			return errors.New("家庭 IPv6 网段与本机代理地址冲突")
		}
		seen[prefix] = true
		if len(seen) > 128 {
			return errors.New("有线网口的 IPv6 网段过多")
		}
		return nil
	}
	for _, raw := range p.IPv6 {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil || prefix.Bits() == 0 {
			continue
		}
		ip := prefix.Addr()
		if !ip.Is6() || ip.Is4In6() || (!ip.IsPrivate() && !globalIPv6.Contains(ip)) {
			continue
		}
		if err := add(prefix); err != nil {
			return nil, err
		}
	}
	if vmDNS.Is6() && vmDNS.IsPrivate() && !vmDNS.Is4In6() {
		if err := add(netip.PrefixFrom(vmDNS, 128)); err != nil {
			return nil, err
		}
	}
	out := make([]string, 0, len(seen))
	for p := range seen {
		out = append(out, p.String())
	}
	slices.Sort(out)
	return out, nil
}
