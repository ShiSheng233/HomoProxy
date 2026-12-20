package vmbridge

import (
	"math"
	"net/netip"
	"strings"
)

type ipv4Service struct {
	name, addresses, dns string
	order                int
	primary, fallback    bool
}

func (s ipv4Service) rank() int {
	if s.primary {
		return 0
	}
	if s.order > 0 {
		return s.order
	}
	return math.MaxInt
}

// Match both the name and an address. An unplugged adapter, a stale snapshot
// or a reused BSD name must not assign another network's resolver to this port.
func applyServices(ports []Interface, services []ipv4Service) {
	host := make(map[string]bool)
	for _, port := range ports {
		for _, prefix := range port.IPv4 {
			ip, _, _ := strings.Cut(prefix, "/")
			host[ip] = true
		}
	}
	best, primary := math.MaxInt, -1
	for i := range ports {
		p := &ports[i]
		p.DNS, p.Primary, p.PrimaryIPv4 = nil, false, ""
		if !p.Up || !p.Running || (p.Kind != "wifi" && p.Kind != "ethernet") ||
			len(p.Name) <= 2 || !strings.HasPrefix(p.Name, "en") || strings.Trim(p.Name[2:], "0123456789") != "" {
			continue
		}
		// The kernel's list may begin with an alias on an unrelated subnet.
		// Only consider usable local hosts that the service itself reports.
		usable := make(map[string]bool, len(p.IPv4))
		for _, raw := range p.IPv4 {
			prefix, err := netip.ParsePrefix(raw)
			ip := prefix.Addr()
			if err != nil || !ip.Is4() || !ip.IsGlobalUnicast() || prefix.Bits() < 8 || prefix.Bits() > 30 ||
				ip == prefix.Masked().Addr() || !prefix.Contains(ip.Next()) {
				continue
			}
			if first := ip.As4()[0]; first != 0 && first < 224 {
				usable[ip.String()] = true
			}
		}
		var selected *ipv4Service
		var address string
		ambiguous := false
		for j := range services {
			s := &services[j]
			if s.name != p.Name {
				continue
			}
			var candidate string
			for ip := range strings.SplitSeq(s.addresses, ",") {
				if usable[ip] {
					candidate = ip
					break
				}
			}
			if candidate == "" {
				continue
			}
			if selected == nil || s.rank() < selected.rank() {
				selected, address, ambiguous = s, candidate, false
			} else if s.rank() == selected.rank() {
				ambiguous = true
			}
		}
		if selected == nil || ambiguous {
			continue
		}
		p.PrimaryIPv4 = address
		// Absence of DNS does not promote another network to primary.
		if selected.primary || selected.fallback {
			if rank := selected.rank(); rank < best {
				best, primary = rank, i
			} else if rank == best {
				primary = -1
			}
		}
		for ip := range strings.SplitSeq(selected.dns, ",") {
			if ip != "" && !host[ip] {
				p.DNS = append(p.DNS, ip)
			}
		}
	}
	if primary >= 0 {
		ports[primary].Primary = true
	}
}
