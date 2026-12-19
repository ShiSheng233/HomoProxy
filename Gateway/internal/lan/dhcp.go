package lan

import (
	"bytes"
	"math/rand/v2"
	"net/netip"
	"time"
)

const (
	offerLifetime = 60 * time.Second
	quarantine    = 10 * time.Minute
	claimWait     = 300 * time.Millisecond
)

type offer struct {
	q           dhcpMessage
	ip          netip.Addr
	until, next time.Time
	probes      int
	sent        bool
}

// Check for another DHCP server during address conflict detection. The
// discovery is never followed by REQUEST, so no other server's lease is taken.
// Negative evidence alone never enables DHCP: the operator's flag is required.
func (s *Server) checkDHCP(out *Result, now time.Time) {
	if s.dhcpReady || now.Before(s.discoverAt) {
		return
	}
	if s.discoveryCount < 2 {
		if s.discoveryCount == 0 {
			s.discoveryID = rand.Uint32()
		}
		out.Frames = append(out.Frames, s.discovery())
		s.discoveryCount++
		s.discoverAt = now.Add(2 * time.Second)
		return
	}
	s.dhcpReady = s.bound
}

// Also listen for unsolicited broadcast replies after startup. A valid
// competing reply latches off allocations and renewals until a manual retry.
func (s *Server) otherServer(src netip.Addr, p []byte) {
	if !s.cfg.DHCP || !src.IsGlobalUnicast() || s.otherDHCP.IsValid() {
		return
	}
	q, ok := decodeDHCP(p, 2)
	if !ok || (q.typ != offerType && q.typ != ack && q.typ != nak) {
		return
	}
	s.otherDHCP = src
	if q.server.IsValid() {
		s.otherDHCP = q.server
	}
	s.dhcpReady = false
	clear(s.offers)
	clear(s.tentative)
}

func (s *Server) dhcp(out *Result, m MAC, src netip.Addr, p []byte, now time.Time) {
	q, ok := decodeDHCP(p, 1)
	if !ok || q.mac != m || q.mac == s.cfg.MAC || s.local.MACs[m] || s.hostIP(src) ||
		(len(q.clientID) == 7 && q.clientID[0] == 1 && s.local.MACs[MAC(q.clientID[1:])]) {
		return
	}
	if src.IsUnspecified() {
		if q.ciaddr.IsValid() {
			return
		}
	} else if q.ciaddr != src || !usable(s.cfg.Prefix, src) || src == s.cfg.VM || src == s.cfg.Router {
		return
	}
	if q.server.IsValid() && q.server != s.cfg.VM {
		if q.typ == request {
			if o := s.offers[m]; o != nil && o.q.xid == q.xid && bytes.Equal(q.clientID, o.q.clientID) {
				s.removeOffer(m)
			}
		}
		return
	}
	if !s.identityAvailable(q, now) {
		return
	}
	dev := s.touch(m, now)
	if dev == nil {
		return
	}
	if q.hostname != "" {
		dev.hostname = q.hostname
	}

	switch q.typ {
	case discover:
		if !q.ciaddr.IsValid() && !q.server.IsValid() {
			s.discover(out, q, now)
		}
	case request:
		s.request(out, q, now)
	case release:
		if q.server != s.cfg.VM || !q.ciaddr.IsValid() || q.requested.IsValid() {
			return
		}
		if l, ok := s.leases[m]; ok && l.IP == q.ciaddr && sameClient(l, q) {
			s.removeLease(out, m)
			s.removeOffer(m)
		}
	case decline:
		if q.server != s.cfg.VM || q.ciaddr.IsValid() || !q.requested.IsValid() {
			return
		}
		l, ok := s.leases[m]
		o := s.offers[m]
		if (ok && l.IP == q.requested && sameClient(l, q)) ||
			(o != nil && o.sent && o.ip == q.requested && bytes.Equal(o.q.clientID, q.clientID)) {
			s.removeOffer(m)
			if l.IP == q.requested {
				s.removeLease(out, m)
			}
			s.declined[q.requested] = now.Add(quarantine)
			out.Dirty = true
		}
	case inform:
		// Inform configures an already addressed client without issuing,
		// extending, or reserving a lease.
		if q.ciaddr.IsValid() && !q.requested.IsValid() && s.learn(m, q.ciaddr, false, now) {
			out.Frames = append(out.Frames, s.response(q, ack, netip.Addr{}, 0))
		}
	}
}

// A duplicated client identifier must not authorize another network interface
// to inherit either this lease or its managed-device policy.
func (s *Server) identityAvailable(q dhcpMessage, now time.Time) bool {
	if len(q.clientID) == 0 {
		return true
	}
	for m, l := range s.leases {
		if m != q.mac && now.Before(l.Expires) && bytes.Equal(l.ClientID, q.clientID) {
			return false
		}
	}
	for m, o := range s.offers {
		if m != q.mac && now.Before(o.until) && bytes.Equal(o.q.clientID, q.clientID) {
			return false
		}
	}
	return true
}

func (s *Server) available(mac MAC, ip netip.Addr, now time.Time) bool {
	if !ip.Is4() || s.protected[ip] || s.hostIP(ip) || s.local.MACs[mac] || now.Before(s.declined[ip]) {
		return false
	}
	if fixed := s.cfg.Policies[mac].Fixed; fixed.IsValid() {
		if ip != fixed {
			return false
		}
	} else if ip.Less(s.cfg.First) || s.cfg.Last.Less(ip) {
		return false
	}
	if m := s.reserved[ip]; m.Valid() && m != mac {
		return false
	}
	if m := s.allocated[ip]; m.Valid() && m != mac {
		return false
	}
	if m := s.tentative[ip]; m.Valid() && m != mac {
		return false
	}
	if n, ok := s.neighbors[ip]; ok && now.Before(n.expires) && n.mac != mac {
		return false
	}
	return true
}

func (s *Server) choose(q dhcpMessage, now time.Time) netip.Addr {
	if ip := s.cfg.Policies[q.mac].Fixed; ip.IsValid() {
		if s.available(q.mac, ip, now) {
			return ip
		}
		return netip.Addr{}
	}
	if l, ok := s.leases[q.mac]; ok && s.available(q.mac, l.IP, now) {
		return l.IP
	}
	if s.available(q.mac, q.requested, now) {
		return q.requested
	}
	start := s.nextCandidate
	for {
		ip := s.nextCandidate
		if ip == s.cfg.Last {
			s.nextCandidate = s.cfg.First
		} else {
			s.nextCandidate = ip.Next()
		}
		if s.available(q.mac, ip, now) {
			return ip
		}
		if s.nextCandidate == start {
			break
		}
	}
	s.poolExhausted = true
	return netip.Addr{}
}

func (s *Server) discover(out *Result, q dhcpMessage, now time.Time) {
	if o := s.offers[q.mac]; o != nil {
		if now.Before(o.until) && bytes.Equal(q.clientID, o.q.clientID) && s.available(q.mac, o.ip, now) {
			o.q = q
			if o.sent {
				s.sendOffer(out, o, now)
			}
			return
		}
		s.removeOffer(q.mac)
	}
	if len(s.offers) >= maxOffers {
		return
	}
	ip := s.choose(q, now)
	if !ip.IsValid() {
		return
	}
	s.beginOffer(out, q, ip, now)
}

func (s *Server) beginOffer(out *Result, q dhcpMessage, ip netip.Addr, now time.Time) {
	o := &offer{q: q, ip: ip, until: now.Add(offerLifetime)}
	s.offers[q.mac] = o
	s.tentative[ip] = q.mac
	if l, ok := s.leases[q.mac]; ok && l.IP == ip && sameClient(l, q) && now.Before(l.Expires) {
		s.sendOffer(out, o, now)
		return
	}
	// A lease from the old server may still be live. Resolve conflicts
	// asynchronously so that checking one client cannot block other devices.
	o.probes = 1
	o.next = now.Add(claimWait)
	out.Frames = append(out.Frames, s.probe(ip))
}

func (s *Server) checkOffers(out *Result, now time.Time) {
	for m, o := range s.offers {
		if o.sent || now.Before(o.next) {
			continue
		}
		if !now.Before(o.until) || !s.available(m, o.ip, now) {
			s.removeOffer(m)
			continue
		}
		if o.probes < 2 {
			out.Frames = append(out.Frames, s.probe(o.ip))
			o.probes++
			o.next = now.Add(claimWait)
		} else {
			s.sendOffer(out, o, now)
		}
	}
}

func (s *Server) sendOffer(out *Result, o *offer, now time.Time) {
	o.sent = true
	o.until = now.Add(offerLifetime)
	out.Frames = append(out.Frames, s.response(o.q, offerType, o.ip, s.lifetime(o.q)))
}

func (s *Server) collision(out *Result, m MAC, ip netip.Addr, now time.Time) {
	o := s.offers[m]
	if o == nil || o.ip != ip {
		return
	}
	s.removeOffer(m)
	s.declined[ip] = now.Add(quarantine)
	out.Dirty = true
	if !o.sent && s.dhcpReady {
		s.discover(out, o.q, now)
	}
}

func (s *Server) removeOffer(mac MAC) {
	if o := s.offers[mac]; o != nil {
		delete(s.tentative, o.ip)
		delete(s.offers, mac)
		s.poolExhausted = false
	}
}

func (s *Server) removeLease(out *Result, m MAC) {
	if l, ok := s.leases[m]; ok {
		delete(s.allocated, l.IP)
		delete(s.leases, m)
		if n := s.neighbors[l.IP]; n.mac == m {
			delete(s.neighbors, l.IP)
		}
		if c := s.clients[m]; c != nil {
			c.ipv4 = netip.Addr{}
			c.seen4 = false
		}
		s.poolExhausted = false
		out.Dirty = true
	}
}

func (s *Server) request(out *Result, q dhcpMessage, now time.Time) {
	// SELECTING and INIT-REBOOT supply requested address. RENEWING and
	// REBINDING use ciaddr and have no server identifier.
	if q.ciaddr.IsValid() == q.requested.IsValid() || (q.ciaddr.IsValid() && q.server.IsValid()) {
		return
	}
	ip := q.requested
	if q.ciaddr.IsValid() {
		ip = q.ciaddr
	}
	l, had := s.leases[q.mac]
	bound := had && sameClient(l, q) && l.IP == ip && now.Before(l.Expires)
	o := s.offers[q.mac]
	offered := o != nil && o.sent && now.Before(o.until) && o.ip == ip &&
		o.q.xid == q.xid && bytes.Equal(q.clientID, o.q.clientID) && q.server == s.cfg.VM
	if !s.available(q.mac, ip, now) || (!bound && !offered) {
		// RFC 2131 §4.3.2: do not NAK another server's unrecognized
		// INIT-REBOOT binding on the right subnet.
		if !q.server.IsValid() && !had && s.cfg.Prefix.Contains(ip) {
			return
		}
		out.Frames = append(out.Frames, s.response(q, nak, netip.Addr{}, 0))
		return
	}
	seconds := s.lifetime(q)
	if offered {
		seconds = min(seconds, s.lifetime(o.q))
	}
	s.removeOffer(q.mac)
	if had && !bound {
		s.removeLease(out, q.mac)
	}
	c := s.clients[q.mac]
	nl := Lease{
		MAC: q.mac, IP: ip, ClientID: bytes.Clone(q.clientID), Hostname: c.hostname,
		Expires: now.Add(time.Duration(seconds) * time.Second), LastSeen: now, Managed: s.cfg.Policies[q.mac].Managed,
	}
	s.leases[q.mac] = nl
	s.allocated[ip] = q.mac
	s.learn(q.mac, ip, false, now)
	out.Dirty = true
	out.Frames = append(out.Frames, s.response(q, ack, ip, seconds))
}
