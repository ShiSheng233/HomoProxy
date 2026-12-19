package control

import (
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"time"
	"unicode/utf8"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
)

func parseSettings(v *pb.Settings, mac lan.MAC, enable bool) (lan.Config, error) {
	var c lan.Config
	if v == nil || v.Prefix < 8 || v.Prefix > 29 || v.LeaseHours < 1 || v.LeaseHours > 168 ||
		len(v.Devices) > 512 || len(v.Rules) > 1024 || len(v.Selections) > 512 || len(v.Excluded) > 4096 {
		return c, errors.New("请检查网段、租期和设备数量")
	}
	c.MAC = mac
	c.Lease = time.Duration(v.LeaseHours) * time.Hour
	c.DHCP = enable
	c.IPv6 = v.Ipv6
	var err error
	for dest, text := range map[*netip.Addr]string{&c.VM: v.Vm, &c.Host: v.Host, &c.Router: v.Router, &c.DNS: v.Dns, &c.First: v.First, &c.Last: v.Last} {
		if *dest, err = netip.ParseAddr(text); err != nil || !dest.Is4() {
			return c, errors.New("请检查 IPv4 地址")
		}
	}
	c.Prefix = netip.PrefixFrom(c.Host, int(v.Prefix)).Masked()
	c.Policies = make(map[lan.MAC]lan.Policy)
	for key, rule := range v.Devices {
		m, err := lan.ParseMAC(key)
		if err != nil || m.String() != key || rule == nil || len(rule.Alias) > 256 || len(rule.Icon) > 96 || !utf8.ValidString(rule.Alias) {
			return c, errors.New("请检查设备名称和 MAC 地址")
		}
		p := lan.Policy{Managed: rule.Managed}
		if rule.Fixed != "" {
			p.Fixed, err = netip.ParseAddr(rule.Fixed)
			if err != nil {
				return c, errors.New("设备固定地址不正确")
			}
		}
		c.Policies[m] = p
	}
	for _, s := range v.Excluded {
		ip, e := netip.ParseAddr(s)
		if e != nil {
			return c, errors.New("排除地址不正确")
		}
		c.Excluded = append(c.Excluded, ip)
	}
	return c, lan.Validate(c)
}

func sameLink(a, b *pb.Settings) bool {
	return a != nil && b != nil && a.Port == b.Port && a.Host == b.Host && a.Prefix == b.Prefix && a.Router == b.Router && a.Vm == b.Vm
}

func requirePort(c *pb.Settings, ports []vmbridge.Interface) (vmbridge.Interface, error) {
	return checkedPort(c, ports, physicalHost(ports))
}

func checkedPort(c *pb.Settings, ports []vmbridge.Interface, host lan.HostIdentity) (vmbridge.Interface, error) {
	if c == nil {
		return vmbridge.Interface{}, errors.New("请先配置家庭网关")
	}
	if err := rejectHostClient(c, host); err != nil {
		return vmbridge.Interface{}, err
	}
	for _, p := range ports {
		if p.Name != c.Port {
			continue
		}
		if p.Kind != "ethernet" || !p.Up || !p.Running {
			return p, errors.New("所选有线网口不可用")
		}
		if _, err := lan.ParseMAC(p.MAC); p.MAC != "" && err != nil {
			return p, errors.New("无法识别本机网卡地址")
		}
		match := false
		for _, address := range p.IPv4 {
			ip, err := netip.ParsePrefix(address)
			if err != nil {
				continue
			}
			if ip.Addr().String() == c.Host && ip.Bits() == int(c.Prefix) {
				match = true
			}
		}
		if !match {
			return p, errors.New("有线网口的地址或网段已更改")
		}
		return p, nil
	}
	return vmbridge.Interface{}, errors.New("找不到指定的有线网口")
}

func sanitized(s string) string {
	// Never forward untrusted library errors, URLs or raw profiles.
	s = strings.ToValidUTF8(s, "")
	if len(s) > 220 || strings.ContainsAny(s, "{}\n\r\t") || strings.Contains(s, "://") {
		return "网络参数或分流规则无法使用"
	}
	return s
}

func visible(ip netip.Addr) string {
	if ip.IsValid() {
		return ip.String()
	}
	return ""
}
func stamp(t time.Time) int64 {
	if t.IsZero() {
		return 0
	}
	return t.Unix()
}

func health(st lan.Status, enabled bool) string {
	switch {
	case st.VMConflict.Valid():
		return fmt.Sprintf("VM 地址冲突，设备 %s 正在使用它", st.VMConflict.String())
	case st.OtherDHCP.IsValid():
		return fmt.Sprintf("发现另一台 DHCP 服务器 %s，已停止分配", st.OtherDHCP)
	case st.PoolExhausted && enabled:
		return "DHCP 地址已用完"
	case st.IPv6Conflict.Valid():
		return "IPv6 网关地址冲突"
	case st.HighPriorityRA && st.IPv6Ready:
		return "主路由器 IPv6 优先级过高，设备可能直连"
	}
	return ""
}
