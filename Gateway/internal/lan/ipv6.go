package lan

import (
	"net/netip"
	"time"
)

const (
	routerSolicitation    = 133
	routerAdvertisement   = 134
	neighborSolicitation  = 135
	neighborAdvertisement = 136
	redirect              = 137
	raInterval            = 25 * time.Second
	raLifetime            = 90 * time.Second
)

var (
	allNodes   = netip.MustParseAddr("ff02::1")
	allRouters = netip.MustParseAddr("ff02::2")
)

type routerInfo struct {
	until time.Time
	high  bool
}
type dnsSource struct{ router, dns netip.Addr }

func validV6Source(ip netip.Addr) bool {
	return ip.Is6() && !ip.Is4In6() && (ip.IsLinkLocalUnicast() || ip.IsGlobalUnicast())
}

func multicastMAC(ip netip.Addr) MAC {
	a := ip.As16()
	return MAC{0x33, 0x33, a[12], a[13], a[14], a[15]}
}

func solicitedNode(ip netip.Addr) netip.Addr {
	a := ip.As16()
	return netip.AddrFrom16([16]byte{0xff, 2, 11: 1, 12: 0xff, 13: a[13], 14: a[14], 15: a[15]})
}

func (s *Server) icmp6(m MAC, src, dst netip.Addr, hopLimit byte, icmp []byte) []byte {
	be.PutUint16(icmp[2:], 0)
	be.PutUint16(icmp[2:], transportChecksum(src, dst, protoICMPv6, icmp))
	return ethernet(s.cfg.MAC, m, ether6, packet6(src, dst, protoICMPv6, hopLimit, icmp))
}

func (s *Server) ndQuery(m MAC, target netip.Addr, probe bool) []byte {
	src, dst := s.linkLocal, target
	icmp := make([]byte, 24, 32)
	icmp[0] = neighborSolicitation
	copy(icmp[8:], target.AsSlice())
	if probe {
		src, dst = netip.IPv6Unspecified(), solicitedNode(target)
		m = multicastMAC(dst)
	} else {
		icmp = append(append(icmp, 1, 1), s.cfg.MAC[:]...)
	}
	return s.icmp6(m, src, dst, 255, icmp)
}

// Both our link-local router address and the ULA DNS endpoint go through DAD.
// No default router is announced to a multicast destination.
func (s *Server) maintainIPv6(out *Result, now time.Time) {
	if !s.dadStarted {
		s.dadStarted = true
		s.dadUntil = now.Add(time.Second)
		out.Frames = append(out.Frames, s.ndQuery(MAC{}, s.linkLocal, true), s.ndQuery(MAC{}, s.dns6, true))
		return
	}
	if !s.bound || now.Before(s.dadUntil) {
		return
	}
	if !s.ipv6Ready {
		s.ipv6Ready = true
		rs := append([]byte{routerSolicitation, 0, 0, 0, 0, 0, 0, 0, 1, 1}, s.cfg.MAC[:]...)
		out.Frames = append(out.Frames, s.icmp6(multicastMAC(allRouters), s.linkLocal, allRouters, 255, rs))
	}
	for m, c := range s.clients {
		if !s.cfg.Policies[m].Managed || s.local.MACs[m] {
			continue
		}
		if !c.linkLocal.IsValid() {
			// An address observed only during DAD or loaded from disk is
			// just a hint. Confirm it with the same MAC before sending RA.
			if c.hint.IsLinkLocalUnicast() && !s.hostIP(c.hint) && !now.Before(c.checkAt) {
				out.Frames = append(out.Frames, s.ndQuery(m, c.hint, false))
				c.checkAt = now.Add(time.Minute)
			}
			continue
		}
		if c.lastRA.IsZero() || now.Sub(c.lastRA) >= raInterval {
			s.advertise(out, m, c, now)
		}
		if n := s.neighbors[c.linkLocal]; n.expires.Sub(now) < 2*time.Minute && !now.Before(c.checkAt) {
			out.Frames = append(out.Frames, s.ndQuery(m, c.linkLocal, false))
			c.checkAt = now.Add(time.Minute)
		}
	}
}

// No prefix information is sent. The existing router remains responsible
// for the LAN prefixes and address assignment. The route to the ULA DNS
// server, its RDNSS entry and the router each have their own lifetime.
func (s *Server) ra(m MAC, dst netip.Addr, lifetime uint16) []byte {
	p := make([]byte, 72)
	p[0], p[5] = routerAdvertisement, 0x08 // high default router preference
	be.PutUint16(p[6:], lifetime)
	p[16], p[17] = 1, 1
	copy(p[18:], s.cfg.MAC[:])
	p[24], p[25] = 25, 3 // RFC 8106 RDNSS
	be.PutUint32(p[28:], uint32(lifetime))
	copy(p[32:], s.dns6.AsSlice())
	p[48], p[49], p[50], p[51] = 24, 3, 128, 0x08 // RFC 4191 /128 route
	be.PutUint32(p[52:], uint32(lifetime))
	copy(p[56:], s.dns6.AsSlice())
	return s.icmp6(m, s.linkLocal, dst, 255, p)
}

func (s *Server) advertise(out *Result, m MAC, c *client, now time.Time) {
	if c == nil || !s.ipv6Ready || !s.cfg.Policies[m].Managed || !c.linkLocal.IsLinkLocalUnicast() ||
		s.local.MACs[m] || s.hostIP(c.linkLocal) {
		return
	}
	if n := s.neighbors[c.linkLocal]; n.mac != m || !now.Before(n.expires) {
		return
	}
	if !c.lastRA.IsZero() && now.Sub(c.lastRA) < 3*time.Second {
		return
	}
	out.Frames = append(out.Frames, s.ra(m, c.linkLocal, uint16(raLifetime/time.Second)))
	c.lastRA = now
}

func (s *Server) withdraw(out *Result, m MAC, c *client) {
	if c.lastRA.IsZero() {
		return
	}
	if c.linkLocal.IsLinkLocalUnicast() && s.neighbors[c.linkLocal].mac == m &&
		!s.local.MACs[m] && !s.hostIP(c.linkLocal) {
		out.Frames = append(out.Frames, s.ra(m, c.linkLocal, 0))
	}
	c.lastRA = time.Time{}
}

func (s *Server) ipv6(out *Result, m, d MAC, in []byte, now time.Time) {
	p := trim6(in)
	if p == nil || p[7] == 0 {
		return
	}
	src, dst := addr6(p[8:]), addr6(p[24:])
	if dst.IsMulticast() {
		if d != multicastMAC(dst) {
			return
		}
	} else if d != s.cfg.MAC {
		return
	}
	next, body := p[6], p[40:]
	if next == protoICMPv6 && len(body) >= 4 && body[0] >= routerSolicitation && body[0] <= redirect {
		if p[7] == 255 && body[1] == 0 && transportChecksum(src, dst, protoICMPv6, body) == 0 {
			s.ndp(out, m, src, dst, body, now)
		}
		return
	}
	if !s.ipv6Ready || d != s.cfg.MAC || !s.cfg.Policies[m].Managed || !validV6Source(src) ||
		s.local.MACs[m] || s.hostIP(src) || s.hostIP(dst) ||
		src == s.linkLocal || src == s.dns6 || !validV6Source(dst) {
		return
	}
	if dst == s.linkLocal || dst == s.dns6 {
		if next == protoICMPv6 && len(body) >= 8 && body[0] == 128 && body[1] == 0 &&
			transportChecksum(src, dst, protoICMPv6, body) == 0 {
			if s.learn(m, src, false, now) {
				echo := append([]byte(nil), body...)
				echo[0] = 129
				out.Frames = append(out.Frames, s.icmp6(m, dst, src, 64, echo))
			}
			return
		}
		if dst != s.dns6 || !isDNS(next, body) {
			return
		}
	}
	if src.IsLinkLocalUnicast() || dst.IsLinkLocalUnicast() {
		return
	}
	if s.learn(m, src, true, now) {
		out.IP, out.Source = p, m
	}
}

// Validate every option before applying any part of a neighbor message.
// A source or target link-layer option inconsistent with Ethernet cannot
// establish device identity.
func ndOptions(p []byte, source MAC, kind byte, unspecified bool) bool {
	var link bool
	for len(p) > 0 {
		if len(p) < 2 || p[1] == 0 || int(p[1])*8 > len(p) {
			return false
		}
		n := int(p[1]) * 8
		switch p[0] {
		case 1, 2:
			if link || n != 8 || unspecified || MAC(p[2:]) != source ||
				(p[0] == 2) != (kind == neighborAdvertisement) {
				return false
			}
			link = true
		case 25:
			if n < 24 || p[1]%2 != 1 {
				return false
			}
		}
		p = p[n:]
	}
	return true
}

func (s *Server) ndp(out *Result, m MAC, src, dst netip.Addr, p []byte, now time.Time) {
	if !validV6Source(src) && !src.IsUnspecified() {
		return
	}
	var target netip.Addr
	var options []byte
	switch p[0] {
	case routerSolicitation:
		if len(p) < 8 || dst != allRouters && dst != s.linkLocal || !src.IsLinkLocalUnicast() && !src.IsUnspecified() {
			return
		}
		options = p[8:]
	case routerAdvertisement:
		if len(p) < 16 || !src.IsLinkLocalUnicast() || dst != allNodes && dst != s.linkLocal {
			return
		}
		options = p[16:]
	case neighborSolicitation, neighborAdvertisement:
		if len(p) < 24 {
			return
		}
		target = addr6(p[8:])
		if !validV6Source(target) {
			return
		}
		if p[0] == neighborSolicitation {
			if dst != solicitedNode(target) && (src.IsUnspecified() || dst != target) {
				return
			}
		} else if src.IsUnspecified() || (dst.IsMulticast() && (dst != allNodes || p[4]&0x40 != 0)) ||
			(!dst.IsMulticast() && dst != s.linkLocal && dst != s.dns6) {
			return
		}
		options = p[24:]
	default:
		return
	}
	if !ndOptions(options, m, p[0], src.IsUnspecified()) {
		return
	}
	ownTarget := target == s.linkLocal || target == s.dns6
	if src == s.linkLocal || src == s.dns6 || (ownTarget && (p[0] == neighborAdvertisement || src.IsUnspecified() && !s.ipv6Ready)) {
		for mac, c := range s.clients {
			// When the router address itself conflicts we can no longer
			// send from it, including on a subsequent disable or shutdown.
			// Previously sent advertisements expire by their own lifetime.
			if src == s.linkLocal || target == s.linkLocal {
				c.lastRA = time.Time{}
			} else {
				s.withdraw(out, mac, c)
			}
		}
		s.conflict6 = m
		s.ipv6Ready = false
		return
	}
	if s.local.MACs[m] || s.hostIP(src) || s.hostIP(target) {
		return
	}
	if p[0] == routerAdvertisement {
		s.observeRouter(src, p, now)
		return
	}
	if !src.IsUnspecified() {
		prev := s.clients[m]
		changed := src.IsLinkLocalUnicast() && (prev == nil || prev.hint != src)
		if !s.learn(m, src, false, now) {
			return
		}
		if changed && s.cfg.Policies[m].Managed {
			out.Dirty = true
		}
		if p[0] == routerSolicitation || (src.IsLinkLocalUnicast() && s.clients[m].lastRA.IsZero()) {
			s.advertise(out, m, s.clients[m], now)
		}
	} else if !ownTarget && target.IsLinkLocalUnicast() && s.cfg.Policies[m].Managed {
		if c := s.touch(m, now); c != nil && !c.linkLocal.IsValid() {
			c.hint = target
			c.checkAt = now.Add(2 * time.Second)
		}
	}
	if p[0] != neighborSolicitation || !ownTarget || !s.ipv6Ready {
		return
	}
	na := make([]byte, 32)
	na[0], na[4] = neighborAdvertisement, 0xe0 // router, solicited, override
	if src.IsUnspecified() {
		na[4] = 0xa0
		src, m = allNodes, multicastMAC(allNodes)
	}
	copy(na[8:], target.AsSlice())
	na[24], na[25] = 2, 1
	copy(na[26:], s.cfg.MAC[:])
	out.Frames = append(out.Frames, s.icmp6(m, target, src, 255, na))
}

func (s *Server) observeRouter(src netip.Addr, p []byte, now time.Time) {
	if seconds := u16(p[6:]); seconds == 0 {
		delete(s.routers, src)
	} else if _, exists := s.routers[src]; exists || len(s.routers) < 32 {
		s.routers[src] = routerInfo{now.Add(time.Duration(seconds) * time.Second), p[5]&0x18 == 0x08}
	}
	for opt := p[16:]; len(opt) > 0; {
		n := int(opt[1]) * 8
		if opt[0] == 25 {
			lifetime := u32(opt[4:])
			for i := 8; i < n; i += 16 {
				ip := addr6(opt[i:])
				if !validV6Source(ip) {
					continue
				}
				key := dnsSource{src, ip}
				if lifetime == 0 {
					delete(s.routerDNS, key)
				} else if _, exists := s.routerDNS[key]; exists || len(s.routerDNS) < 128 {
					s.routerDNS[key] = now.Add(time.Duration(lifetime) * time.Second)
				}
			}
		}
		opt = opt[n:]
	}
}
