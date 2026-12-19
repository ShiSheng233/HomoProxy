package lan

import (
	"encoding/binary"
	"net/netip"
	"time"
)

const (
	ether4      = 0x0800
	etherARP    = 0x0806
	ether6      = 0x86dd
	protoUDP    = 17
	protoICMPv6 = 58
)

var (
	broadcastMAC = MAC{255, 255, 255, 255, 255, 255}
	broadcastIP  = v4(0xffffffff)
	be           = binary.BigEndian
)

func u16(p []byte) uint16 { return be.Uint16(p) }
func u32(p []byte) uint32 { return be.Uint32(p) }
func v4(x uint32) netip.Addr {
	return netip.AddrFrom4([4]byte{byte(x >> 24), byte(x >> 16), byte(x >> 8), byte(x)})
}
func addr4(p []byte) netip.Addr { return netip.AddrFrom4([4]byte(p)) }
func addr6(p []byte) netip.Addr { return netip.AddrFrom16([16]byte(p)) }

// All buffers before the last must have even lengths. A checksum over a valid
// packet, including its checksum field, is zero.
func checksum(parts ...[]byte) uint16 {
	var sum uint32
	for _, p := range parts {
		for len(p) >= 2 {
			sum += uint32(u16(p))
			p = p[2:]
		}
		if len(p) == 1 {
			sum += uint32(p[0]) << 8
		}
	}
	for sum>>16 != 0 {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return ^uint16(sum)
}

func transportChecksum(src, dst netip.Addr, proto byte, p []byte) uint16 {
	// All supported datagrams are <= 65535 bytes. IPv6's extra zeros do
	// not change the folded sum of the IPv4-style length and protocol fields.
	ph := [4]byte{0, proto, byte(len(p) >> 8), byte(len(p))}
	return checksum(src.AsSlice(), dst.AsSlice(), ph[:], p)
}

func ethernet(src, dst MAC, typ uint16, body []byte) []byte {
	frame := make([]byte, max(60, 14+len(body)))
	copy(frame, dst[:])
	copy(frame[6:], src[:])
	be.PutUint16(frame[12:], typ)
	copy(frame[14:], body)
	return frame
}

func packet4(src, dst netip.Addr, proto byte, content []byte) []byte {
	p := make([]byte, 20+len(content))
	p[0] = 0x45
	be.PutUint16(p[2:], uint16(len(p)))
	be.PutUint16(p[6:], 0x4000)
	p[8], p[9] = 64, proto
	copy(p[12:], src.AsSlice())
	copy(p[16:], dst.AsSlice())
	be.PutUint16(p[10:], checksum(p[:20]))
	copy(p[20:], content)
	return p
}

func packet6(src, dst netip.Addr, next, hopLimit byte, content []byte) []byte {
	p := make([]byte, 40+len(content))
	p[0] = 0x60
	be.PutUint16(p[4:], uint16(len(content)))
	p[6], p[7] = next, hopLimit
	copy(p[8:], src.AsSlice())
	copy(p[24:], dst.AsSlice())
	copy(p[40:], content)
	return p
}

func udp4(src, dst netip.Addr, from, to uint16, data []byte) []byte {
	p := make([]byte, len(data)+8)
	be.PutUint16(p, from)
	be.PutUint16(p[2:], to)
	be.PutUint16(p[4:], uint16(len(p)))
	copy(p[8:], data)
	c := transportChecksum(src, dst, protoUDP, p)
	if c == 0 {
		c = 0xffff
	}
	be.PutUint16(p[6:], c)
	return packet4(src, dst, protoUDP, p)
}

// Only untagged frames on the configured physical LAN are accepted. Forwarding
// requires a unicast frame to this gateway and an explicitly managed source.
func (s *Server) Handle(frame []byte, now time.Time) Result {
	var out Result
	if len(frame) < 14 || len(frame) > 65535+54 {
		return out
	}
	dst, src := MAC(frame), MAC(frame[6:])
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopped || s.conflict.Valid() || !src.Valid() || src == s.cfg.MAC {
		return out
	}
	if dst != s.cfg.MAC && dst != broadcastMAC && (dst[0] != 0x33 || dst[1] != 0x33) {
		return out
	}
	s.gc(&out, now)
	payload := frame[14:]
	switch u16(frame[12:]) {
	case etherARP:
		if dst == broadcastMAC || dst == s.cfg.MAC {
			s.arp(&out, src, payload, now)
		}
	case ether4:
		if dst == broadcastMAC || dst == s.cfg.MAC {
			s.ipv4(&out, src, dst, payload, now)
		}
	case ether6:
		if s.cfg.IPv6 && !s.conflict6.Valid() {
			s.ipv6(&out, src, dst, payload, now)
		}
	}
	return out
}

func trim4(p []byte) ([]byte, int) {
	if len(p) < 20 || p[0]>>4 != 4 {
		return nil, 0
	}
	h := int(p[0]&15) * 4
	t := int(u16(p[2:]))
	if h < 20 || t < h || t > len(p) {
		return nil, 0
	}
	return p[:t], h
}

func trim6(p []byte) []byte {
	if len(p) < 40 || p[0]>>4 != 6 {
		return nil
	}
	t := 40 + int(u16(p[4:]))
	if t > len(p) {
		return nil
	}
	return p[:t]
}

func isDNS(proto byte, p []byte) bool {
	return (proto == protoUDP && len(p) >= 8 || proto == 6 && len(p) >= 20) && u16(p[2:]) == 53
}

func (s *Server) ipv4(out *Result, m, d MAC, in []byte, now time.Time) {
	p, h := trim4(in)
	if p == nil || p[8] == 0 || checksum(p[:h]) != 0 {
		return
	}
	src, dst := addr4(p[12:]), addr4(p[16:])
	if src == s.cfg.VM {
		s.conflict = m
		s.stopRouting(out)
		return
	}
	body, frag := p[h:], u16(p[6:])&0x3fff != 0
	if p[9] == protoUDP && !frag && len(body) >= 8 {
		from, to := u16(body), u16(body[2:])
		if (from == 68 && to == 67) || (from == 67 && to == 68) {
			n := int(u16(body[4:]))
			if n < 8 || n != len(body) || (u16(body[6:]) != 0 && transportChecksum(src, dst, protoUDP, body) != 0) {
				return
			}
			if from == 67 {
				s.otherServer(src, body[8:])
			} else if s.dhcpReady && (dst == s.cfg.VM || dst == broadcastIP || dst == s.broadcast) {
				s.dhcp(out, m, src, body[8:], now)
			}
			return
		}
	}
	if !s.bound || d != s.cfg.MAC || !s.cfg.Policies[m].Managed ||
		s.local.MACs[m] || s.hostIP(src) || s.hostIP(dst) ||
		!dst.IsGlobalUnicast() || dst == s.broadcast {
		return
	}
	if dst == s.cfg.VM {
		if !frag && p[9] == 1 && len(body) >= 8 && body[0] == 8 && body[1] == 0 && checksum(body) == 0 {
			if s.learn(m, src, false, now) {
				echo := append([]byte(nil), body...)
				echo[0], echo[2], echo[3] = 0, 0, 0
				be.PutUint16(echo[2:], checksum(echo))
				out.Frames = append(out.Frames, ethernet(s.cfg.MAC, m, ether4, packet4(dst, src, 1, echo)))
			}
			return
		}
		if frag || !isDNS(p[9], body) {
			return
		}
	} else if s.cfg.Prefix.Contains(dst) {
		return
	}
	if s.learn(m, src, true, now) {
		out.IP, out.Source = p, m
	}
}

// Return sends a proxy datagram only to its currently learned, managed owner.
// Prefer ReturnTo when the proxy retains the original Ethernet identity.
func (s *Server) Return(ip []byte, now time.Time) []byte {
	return s.ReturnTo(ip, MAC{}, now)
}

// ReturnTo additionally rejects stale traffic for a recycled client address.
func (s *Server) ReturnTo(ip []byte, expected MAC, now time.Time) []byte {
	if len(ip) == 0 {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.bound || s.stopped {
		return nil
	}
	var dst netip.Addr
	var kind uint16
	switch ip[0] >> 4 {
	case 4:
		ip, _ = trim4(ip)
		if ip == nil {
			return nil
		}
		dst, kind = addr4(ip[16:]), ether4
	case 6:
		ip = trim6(ip)
		if ip == nil || !s.ipv6Ready {
			return nil
		}
		dst, kind = addr6(ip[24:]), ether6
	default:
		return nil
	}
	m, ok := s.routedOwner(dst, expected, now)
	if !ok {
		return nil
	}
	return ethernet(s.cfg.MAC, m, kind, ip)
}

// Owns verifies that a queued IP packet still belongs to this selected host.
// Like ReturnTo it enforces lease and neighbor expiry, not just current policy.
func (s *Server) Owns(ip netip.Addr, mac MAC, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.bound || s.stopped || !mac.Valid() || (ip.Is6() && !s.ipv6Ready) {
		return false
	}
	_, ok := s.routedOwner(ip, mac, now)
	return ok
}
func (s *Server) routedOwner(dst netip.Addr, expected MAC, now time.Time) (MAC, bool) {
	n, ok := s.neighbors[dst]
	if !ok || !n.routed || !now.Before(n.expires) || !s.cfg.Policies[n.mac].Managed ||
		s.local.MACs[n.mac] || s.hostIP(dst) ||
		(expected != (MAC{}) && expected != n.mac) {
		return MAC{}, false
	}
	if dst.Is4() {
		if l, ok := s.leases[n.mac]; ok && (l.IP != dst || !now.Before(l.Expires)) {
			return MAC{}, false
		}
		if m := s.reserved[dst]; m.Valid() && m != n.mac {
			return MAC{}, false
		}
		if now.Before(s.declined[dst]) {
			return MAC{}, false
		}
	}
	return n.mac, true
}
