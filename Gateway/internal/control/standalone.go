package control

import (
	"errors"
	"net/netip"
	"slices"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
	"google.golang.org/protobuf/proto"
)

// An empty LAN is an explicit mode. An incomplete gateway form can never
// be silently interpreted as permission to use a different interface.
func validLocalOnly(c *pb.Settings) bool {
	return c != nil && c.Port == "" && c.Host == "" && c.Vm == "" && c.Router == "" && c.Dns == "" &&
		c.First == "" && c.Last == "" && len(c.Excluded) == 0 && len(c.Devices) == 0 &&
		len(c.Rules) <= 1024 && len(c.Selections) <= 512
}

// The physical service snapshot never comes from the VPN resolver. Never
// persist the detected address, infer an unused VM address or open a bridge.
func resolveLocal(change *pb.Change, ports []vmbridge.Interface) (*pb.Change, vmbridge.Interface, error) {
	if !change.GetLocalOnly() {
		p, err := requirePort(change.GetConfig(), ports)
		return change, p, err
	}
	if !validLocalOnly(change.Config) {
		return nil, vmbridge.Interface{}, errors.New("请清除未完成的家庭网关设置")
	}
	var selected *vmbridge.Interface
	for i := range ports {
		p := &ports[i]
		if p.Primary && p.Up && p.Running && (p.Kind == "ethernet" || p.Kind == "wifi") {
			if selected != nil {
				return nil, vmbridge.Interface{}, errors.New("无法确定本机的主网口")
			}
			selected = p
		}
	}
	if selected == nil {
		return nil, vmbridge.Interface{}, errors.New("未找到可用的以太网或 Wi-Fi 连接")
	}
	effective := proto.CloneOf(change)
	c := effective.Config
	c.Port = selected.Name
	// Only the VM uses this flag. The local tunnel is always dual stack.
	c.Ipv6 = false
	// Service identity takes precedence over the enumeration order of
	// interface aliases. Without that identity use a stable ordering.
	ips := slices.Clone(selected.IPv4)
	slices.Sort(ips)
	for _, raw := range ips {
		prefix, err := netip.ParsePrefix(raw)
		if err == nil && (selected.PrimaryIPv4 == "" || prefix.Addr().String() == selected.PrimaryIPv4) &&
			prefix.Addr().Is4() && prefix.Addr().IsGlobalUnicast() &&
			prefix.Bits() >= 8 && prefix.Bits() <= 30 && prefix.Addr() != prefix.Masked().Addr() && prefix.Contains(prefix.Addr().Next()) {
			c.Host, c.Prefix = prefix.Addr().String(), int32(prefix.Bits())
			break
		}
	}
	if c.Host == "" {
		return nil, vmbridge.Interface{}, errors.New("主网口没有可用的 IPv4 地址")
	}
	host := physicalHost(ports)
	for _, raw := range selected.DNS {
		ip, err := netip.ParseAddr(raw)
		if err == nil && ip.IsGlobalUnicast() && ip.Zone() == "" && !ip.Is4In6() && !host.Addresses[ip] {
			c.Dns = ip.String()
			break
		}
	}
	if err := rejectHostClient(c, host); err != nil {
		return nil, vmbridge.Interface{}, err
	}
	return effective, *selected, nil
}
