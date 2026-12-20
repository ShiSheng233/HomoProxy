package engine

import (
	"errors"
	"net/netip"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
)

// sing-box's automatic TUN DNS handling uses only the first prefix of each
// family and runs before user rules. On the shared stack these are not the
// Mac's resolver addresses. Match only the service IPs passed by the compiler,
// after every file rule and before route.final. Leave external DNS untouched.
func appendManagedDNS(opts *option.Options) error {
	if opts.Route == nil || len(opts.Inbounds) != 1 || opts.Inbounds[0].Tag != "tun-in" {
		return nil
	}
	in, ok := opts.Inbounds[0].Options.(*option.TunInboundOptions)
	if !ok || in.DNSMode != "disabled" || len(in.DNSAddress) == 0 {
		return nil
	}
	var services []string
	for _, ip := range in.DNSAddress {
		if !managedResolver(in.Address, ip) {
			return errors.New("unknown managed DNS address")
		}
		services = append(services, netip.PrefixFrom(ip, ip.BitLen()).String())
	}
	opts.Route.Rules = append(opts.Route.Rules, option.Rule{
		Type: C.RuleTypeDefault,
		DefaultOptions: option.DefaultRule{
			RawDefaultRule: option.RawDefaultRule{
				Inbound: []string{"tun-in"}, Network: []string{"tcp", "udp"},
				IPCIDR: services, Port: []uint16{53},
			},
			RuleAction: option.RuleAction{Action: C.RuleActionTypeHijackDNS},
		},
	})
	return nil
}

func managedResolver(prefixes []netip.Prefix, ip netip.Addr) bool {
	if !ip.IsGlobalUnicast() || ip.Is4In6() || ip.Zone() != "" {
		return false
	}
	for _, prefix := range prefixes {
		addr := prefix.Addr()
		if addr.Is4() && prefix.Bits() == 30 || addr.Is6() && prefix.Bits() == 126 {
			if ip == addr.Next() {
				return true
			}
		} else if ip == addr {
			return true
		}
	}
	// In shared mode the VM's ULA is supplied separately from the two
	// local tunnel prefixes. Profiles cannot supply their own inbound.
	return len(prefixes) == 3 && ip.Is6() && ip.IsPrivate()
}
