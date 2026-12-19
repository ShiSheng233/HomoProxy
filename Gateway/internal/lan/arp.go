package lan

import (
	"math/rand/v2"
	"net/netip"
	"time"
)

func arpFrame(mac, dest MAC, op uint16, srcIP netip.Addr, target MAC, targetIP netip.Addr) []byte {
	var p [28]byte
	be.PutUint16(p[:], 1)
	be.PutUint16(p[2:], ether4)
	p[4], p[5] = 6, 4
	be.PutUint16(p[6:], op)
	copy(p[8:], mac[:])
	copy(p[14:], srcIP.AsSlice())
	copy(p[18:], target[:])
	copy(p[24:], targetIP.AsSlice())
	return ethernet(mac, dest, etherARP, p[:])
}

func (s *Server) probe(ip netip.Addr) []byte {
	return arpFrame(s.cfg.MAC, broadcastMAC, 1, netip.IPv4Unspecified(), MAC{}, ip)
}

// RFC 5227 address conflict detection. Delay an announcement until all
// three probes and the final two-second observation interval have passed.
func (s *Server) checkGateway(out *Result, now time.Time) {
	if now.Before(s.nextARP) || s.announces >= 2 {
		return
	}
	if s.probes < 3 {
		out.Frames = append(out.Frames, s.probe(s.cfg.VM))
		s.probes++
		if s.probes == 3 {
			s.nextARP = now.Add(2 * time.Second)
		} else {
			s.nextARP = now.Add(time.Second + rand.N(time.Second))
		}
		return
	}
	out.Frames = append(out.Frames, arpFrame(s.cfg.MAC, broadcastMAC, 1, s.cfg.VM, MAC{}, s.cfg.VM))
	s.bound = true
	s.announces++
	s.nextARP = now.Add(2 * time.Second)
}

func (s *Server) arp(out *Result, mac MAC, p []byte, now time.Time) {
	if len(p) < 28 || u16(p) != 1 || u16(p[2:]) != ether4 || p[4] != 6 || p[5] != 4 || MAC(p[8:]) != mac {
		return
	}
	op := u16(p[6:])
	if op != 1 && op != 2 {
		return
	}
	src, target := addr4(p[14:]), addr4(p[24:])
	probe := op == 1 && src.IsUnspecified()
	if src == s.cfg.VM || (!s.bound && probe && target == s.cfg.VM) {
		s.conflict = mac
		s.stopRouting(out)
		return
	}

	// Detect a conflicting owner even when the answer to our address
	// check is a simultaneous probe rather than an ARP reply.
	claimed := src
	if probe {
		claimed = target
	}
	if owner := s.tentative[claimed]; owner.Valid() && owner != mac {
		s.collision(out, owner, claimed, now)
	}
	if s.local.MACs[mac] || s.hostIP(src) {
		return
	}
	if !probe && usable(s.cfg.Prefix, src) {
		s.learn(mac, src, false, now)
	}
	if op == 1 && target == s.cfg.VM && s.bound && (probe || usable(s.cfg.Prefix, src)) {
		out.Frames = append(out.Frames, arpFrame(s.cfg.MAC, mac, 2, s.cfg.VM, mac, src))
	}
}
