package lan

import (
	"errors"
	"maps"
	"net/netip"
	"time"
)

// HostIdentity is a transient snapshot of physical interfaces on the Mac.
// It comes from the platform, never from a subscription or a saved profile.
type HostIdentity struct {
	MACs      map[MAC]bool
	Addresses map[netip.Addr]bool
}

var (
	ErrHostDevice  = errors.New("the gateway Mac cannot be configured as a LAN client")
	ErrHostAddress = errors.New("a VM, router, DNS or reserved address belongs to the host Mac")
)

func (h HostIdentity) Validate(c Config) error {
	if h.MACs[c.MAC] || h.Addresses[c.VM] || h.Addresses[c.Router] || h.Addresses[c.DNS] ||
		(c.IPv6 && (h.Addresses[LinkLocal(c.MAC)] || h.Addresses[DNS6(c.MAC)])) {
		return ErrHostAddress
	}
	for m, policy := range c.Policies {
		if h.MACs[m] {
			return ErrHostDevice
		}
		if policy.Fixed.IsValid() && h.Addresses[policy.Fixed] {
			return ErrHostAddress
		}
	}
	return nil
}

func (s *Server) hostIP(ip netip.Addr) bool {
	return ip == s.cfg.Host || s.local.Addresses[ip]
}

// ProtectHost runs before the first probe and whenever the Mac's addresses
// change. Retire stale ownership synchronously, including outstanding offers,
// return paths and saved IPv6 hints. Updating the UI's settings alone can
// never remove this independent protection.
func (s *Server) ProtectHost(h HostIdentity, now time.Time) (Result, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out Result
	if s.stopped {
		return out, errors.New("gateway is stopped")
	}
	if maps.Equal(s.local.MACs, h.MACs) && maps.Equal(s.local.Addresses, h.Addresses) {
		return out, nil
	}
	s.local = HostIdentity{MACs: maps.Clone(h.MACs), Addresses: maps.Clone(h.Addresses)}
	for m, o := range s.offers {
		if h.MACs[m] || s.hostIP(o.ip) {
			s.removeOffer(m)
		}
	}
	for m, lease := range s.leases {
		if h.MACs[m] || s.hostIP(lease.IP) {
			// Do not immediately give a still-valid former lease to another
			// client, even if a temporary address later leaves the host.
			if now.Before(lease.Expires) && s.declined[lease.IP].Before(lease.Expires) {
				s.declined[lease.IP] = lease.Expires
			}
			s.removeLease(&out, m)
		}
	}
	for ip, neighbor := range s.neighbors {
		if h.MACs[neighbor.mac] || s.hostIP(ip) {
			delete(s.neighbors, ip)
		}
	}
	for m, dev := range s.clients {
		if h.MACs[m] {
			delete(s.clients, m)
			out.Dirty = true
			continue
		}
		if s.hostIP(dev.ipv4) {
			dev.ipv4, dev.seen4 = netip.Addr{}, false
		}
		if s.hostIP(dev.hint) || s.hostIP(dev.linkLocal) {
			dev.hint, dev.linkLocal = netip.Addr{}, netip.Addr{}
			dev.lastRA, dev.checkAt = time.Time{}, time.Time{}
			out.Dirty = true
		}
	}
	if err := h.Validate(s.cfg); err != nil {
		s.stopRouting(&out)
		s.stopped = true
		return out, err
	}
	return out, nil
}
