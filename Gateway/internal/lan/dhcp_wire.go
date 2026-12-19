package lan

import (
	"bytes"
	"net/netip"
	"strings"
	"time"
	"unicode"
)

const (
	discover byte = iota + 1
	offerType
	request
	decline
	ack
	nak
	release
	inform
)

type dhcpMessage struct {
	typ                       byte
	xid                       uint32
	broadcast                 bool
	mac                       MAC
	ciaddr, requested, server netip.Addr
	clientID                  []byte
	hostname                  string
	seconds                   uint32
}

func safeHostname(p []byte) string {
	if len(p) > 255 {
		return ""
	}
	return strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsPrint(r) && r != '\uFFFD' {
			return r
		}
		return -1
	}, string(p)))
}

func optionalIP(p []byte) netip.Addr {
	if len(p) != 4 || u32(p) == 0 {
		return netip.Addr{}
	}
	return addr4(p)
}

// DHCP for directly attached Ethernet clients. Drop relay traffic and
// malformed or ambiguous option lengths before looking at any lease.
func decodeDHCP(p []byte, op byte) (dhcpMessage, bool) {
	var q dhcpMessage
	if len(p) < 241 || len(p) > 4096 || p[0] != op || p[1] != 1 || p[2] != 6 || p[3] != 0 ||
		u32(p[24:]) != 0 || u32(p[236:]) != 0x63825363 {
		return q, false
	}
	q.xid = u32(p[4:])
	q.broadcast = p[10]&0x80 != 0
	q.ciaddr = optionalIP(p[12:16])
	q.mac = MAC(p[28:])
	if !q.mac.Valid() {
		return q, false
	}

	// RFC 3396 concatenation order: regular options, then overloaded file
	// and server name. Never interpret a filename as extra options by default.
	var options [62][]byte
	read := func(b []byte) bool {
		for len(b) > 0 {
			k := int(b[0])
			b = b[1:]
			switch k {
			case 0:
				continue
			case 255:
				return true
			}
			if len(b) < 1 || int(b[0])+1 > len(b) {
				return false
			}
			n := int(b[0])
			b = b[1:]
			switch k {
			case 12, 50, 51, 52, 53, 54, 61:
				if n == 0 || len(options[k])+n > 255 {
					return false
				}
				options[k] = append(options[k], b[:n]...)
			}
			b = b[n:]
		}
		return false
	}
	if !read(p[240:]) {
		return q, false
	}
	if v := options[52]; len(v) != 0 {
		if len(v) != 1 || v[0] < 1 || v[0] > 3 ||
			(v[0]&1 != 0 && !read(p[108:236])) || (v[0]&2 != 0 && !read(p[44:108])) ||
			len(options[52]) != 1 {
			return q, false
		}
	}
	if len(options[53]) != 1 || len(options[61]) == 1 {
		return q, false
	}
	for _, k := range []int{50, 51, 54} {
		if len(options[k]) != 0 && (len(options[k]) != 4 || u32(options[k]) == 0) {
			return q, false
		}
	}
	q.typ = options[53][0]
	q.requested = optionalIP(options[50])
	q.server = optionalIP(options[54])
	q.clientID = options[61]
	q.hostname = safeHostname(options[12])
	if len(options[51]) == 4 {
		q.seconds = u32(options[51])
	}
	return q, true
}

func dhcpHeader(q dhcpMessage, op, kind byte) []byte {
	p := make([]byte, 240, 576)
	p[0], p[1], p[2] = op, 1, 6
	be.PutUint32(p[4:], q.xid)
	if q.broadcast {
		p[10] = 0x80
	}
	copy(p[28:], q.mac[:])
	be.PutUint32(p[236:], 0x63825363)
	return append(p, 53, 1, kind)
}

func endOptions(p []byte) []byte {
	p = append(p, 255)
	if len(p) < 300 {
		p = append(p, make([]byte, 300-len(p))...)
	}
	return p
}

func appendIP(p []byte, k byte, ip netip.Addr) []byte {
	return append(append(p, k, 4), ip.AsSlice()...)
}

func secondsOption(p []byte, k byte, n uint32) []byte {
	return be.AppendUint32(append(p, k, 4), n)
}

func (s *Server) discovery() []byte {
	q := dhcpMessage{xid: s.discoveryID, mac: s.cfg.MAC, broadcast: true}
	p := dhcpHeader(q, 1, discover)
	p = append(p, 55, 3, 1, 3, 6)
	return ethernet(s.cfg.MAC, broadcastMAC, ether4, udp4(netip.IPv4Unspecified(), broadcastIP, 68, 67, endOptions(p)))
}

// All DHCP responses use the fixed VM IPv4 as both source and server
// identifier. The Mac host never appears in a client's lease.
func (s *Server) response(q dhcpMessage, kind byte, ip netip.Addr, seconds uint32) []byte {
	p := dhcpHeader(q, 2, kind)
	p = appendIP(p, 54, s.cfg.VM)
	if len(q.clientID) > 0 {
		p = append(append(p, 61, byte(len(q.clientID))), q.clientID...)
	}
	if kind != nak {
		if kind == ack && q.ciaddr.IsValid() {
			copy(p[12:], q.ciaddr.AsSlice())
		}
		if ip.IsValid() {
			copy(p[16:], ip.AsSlice())
		}
		router, dns := s.cfg.Router, s.cfg.DNS
		if s.cfg.Policies[q.mac].Managed {
			router, dns = s.cfg.VM, s.cfg.VM
		}
		p = secondsOption(p, 1, ^uint32(0)<<(32-s.cfg.Prefix.Bits()))
		p = appendIP(p, 3, router)
		p = appendIP(p, 6, dns)
		p = appendIP(p, 28, s.broadcast)
		if seconds != 0 {
			p = secondsOption(p, 51, seconds)
			p = secondsOption(p, 58, seconds/2)
			p = secondsOption(p, 59, uint32(uint64(seconds)*7/8))
		}
	}
	dest, mac := ip, q.mac
	if q.ciaddr.IsValid() {
		dest = q.ciaddr
	}
	if kind == nak || !dest.IsValid() || q.broadcast && !q.ciaddr.IsValid() {
		dest, mac = broadcastIP, broadcastMAC
	}
	return ethernet(s.cfg.MAC, mac, ether4, udp4(s.cfg.VM, dest, 67, 68, endOptions(p)))
}

func (s *Server) lifetime(q dhcpMessage) uint32 {
	n := uint32(s.cfg.Lease / time.Second)
	if q.seconds >= 8 && q.seconds < n {
		return q.seconds
	}
	return n
}

func sameClient(l Lease, q dhcpMessage) bool {
	return l.MAC == q.mac && bytes.Equal(l.ClientID, q.clientID)
}
