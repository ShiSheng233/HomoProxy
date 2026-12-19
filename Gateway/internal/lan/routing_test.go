package lan_test

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"sync"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	"github.com/google/gopacket/layers"
)

func TestClientIsolationOnBothStacks(t *testing.T) {
	c := config()
	c.Policies[other] = lan.Policy{Managed: true}
	s, now := ready(t, c, lan.State{})
	peers := []struct {
		m        lan.MAC
		src, dst netip.Addr
	}{
		{tv, c.Policies[tv].Fixed, ip("203.0.113.55")},
		{other, ip("192.168.7.60"), ip("203.0.113.55")},
		{tv, ip("2001:db8:1::10"), ip("2001:db8:2::55")},
		{other, ip("2001:db8:1::11"), ip("2001:db8:2::55")},
	}
	for _, p := range peers {
		r := packetUDP(t, gateway, p.m, p.dst, p.src, 443, 55000, []byte("response payload"))
		if s.Return(r[14:], now) != nil {
			t.Fatal("no valid mapping yet")
		}
		req := packetUDP(t, p.m, gateway, p.src, p.dst, 55000, 443, []byte("request payload"))
		result := s.Handle(req, now)
		if result.Source != p.m || len(result.Frames) != 0 || len(result.IP) == 0 || !bytes.Equal(result.IP, req[14:14+len(result.IP)]) {
			t.Fatal("ingress packet lost", result)
		}
	}
	for _, p := range peers {
		reply := packetUDP(t, gateway, p.m, p.dst, p.src, 443, 55000, []byte("response payload"))
		if !bytes.Equal(s.Return(reply[14:], now), reply) || !bytes.Equal(s.ReturnTo(reply[14:], p.m, now), reply) {
			t.Fatal("wrong destination MAC")
		}
		if s.ReturnTo(reply[14:], printer, now) != nil {
			t.Fatal("accepted different recipient")
		}
		impersonator := other
		if p.m == other {
			impersonator = tv
		}
		for _, m := range []lan.MAC{impersonator, printer} {
			noOutput(t, s.Handle(packetUDP(t, m, gateway, p.src, p.dst, 55000, 443, nil), now))
		}
		if !bytes.Equal(s.Return(reply[14:], now), reply) {
			t.Fatal("conflicting frame replaced existing neighbor")
		}
		if s.Return(reply[14:], now.Add(time.Hour)) != nil {
			t.Fatal("stale reverse mapping")
		}
	}
	for _, m := range []lan.MAC{tv, other} {
		if d := device(t, s.Status(now), m); !d.Seen4 || !d.Seen6 {
			t.Fatal(d)
		}
	}
	for _, dst := range []netip.Addr{testVM, c.Host, c.Router, limited, ip("224.0.0.251"), ip("169.254.1.10")} {
		noOutput(t, s.Handle(packetUDP(t, tv, gateway, c.Policies[tv].Fixed, dst, 4000, 1900, nil), now))
	}
	local := packetUDP(t, tv, gateway, c.Policies[tv].Fixed, c.VM, 4000, 53, make([]byte, 12))
	if len(s.Handle(local, now).IP) == 0 {
		t.Fatal("VM's IPv4 DNS unreachable")
	}
	disabled := c
	disabled.DHCP = false
	_, err := s.Configure(disabled, now)
	requireOK(t, err)
	if len(s.Handle(local, now).IP) == 0 {
		t.Fatal("pausing DHCP disabled gateway")
	}
	c.Policies[tv] = lan.Policy{}
	_, err = s.Configure(c, now)
	requireOK(t, err)
	noOutput(t, s.Handle(local, now))
	for _, p := range peers {
		reply := packetUDP(t, gateway, p.m, p.dst, p.src, 443, 55000, nil)
		if (s.Return(reply[14:], now) != nil) != (p.m == other) {
			t.Fatal("policy change affected wrong peer")
		}
	}
	s.Shutdown(now)
	if len(s.Handle(local, now).IP) != 0 {
		t.Fatal("shutdown routed packet")
	}
}

func TestIPv4LeaseReassignmentDropsPreviousOwner(t *testing.T) {
	c := config()
	c.Last = c.First
	c.Lease = 12 * time.Second
	c.Policies[tv] = lan.Policy{Managed: true}
	c.Policies[other] = lan.Policy{Managed: true}
	s, now := ready(t, c, lan.State{})
	dora(t, s, &now, hello(t, tv))
	netAddr := ip("198.51.100.111")
	data := packetUDP(t, tv, gateway, c.First, netAddr, 49150, 443, nil)
	if len(s.Handle(data, now).IP) == 0 {
		t.Fatal("current client rejected")
	}
	rev := packetUDP(t, gateway, tv, netAddr, c.First, 443, 49150, nil)
	if s.Return(rev[14:], now) == nil {
		t.Fatal("bound owner missing")
	}
	now = now.Add(13 * time.Second)
	s.Tick(now)
	if s.Return(rev[14:], now) != nil {
		t.Fatal("old mapping survived expiry")
	}
	dora(t, s, &now, hello(t, other))
	noOutput(t, s.Handle(data, now))
	if s.Return(rev[14:], now) != nil {
		t.Fatal("DHCP alone authorized a return path")
	}
	copy(data[6:], other[:])
	if len(s.Handle(data, now).IP) == 0 {
		t.Fatal("new owner rejected")
	}
	if s.ReturnTo(rev[14:], tv, now) != nil {
		t.Fatal("previous owner's response leaked")
	}
	if lan.MAC(s.ReturnTo(rev[14:], other, now)) != other {
		t.Fatal("new owner did not get its response")
	}
}

func TestReconfirmIPv6HintAfterRestart(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	r := s.Handle(rs(t, tv, tvLL), now)
	if !r.Dirty {
		t.Fatal("link hint not saved")
	}
	data, err := json.Marshal(s.State())
	requireOK(t, err)
	var state lan.State
	requireOK(t, json.Unmarshal(data, &state))
	fresh := newServer(t, c, state)
	var confirm int
	for i := 0; i < 15; i++ {
		for _, f := range fresh.Tick(now.Add(time.Second * time.Duration(i))).Frames {
			if f[12] != 0x86 {
				continue
			}
			p := decodeND(t, f)
			if p.Layer(layers.LayerTypeICMPv6RouterAdvertisement) != nil {
				t.Fatal("restored stale address without confirming")
			}
			if lan.MAC(f) == tv && p.Layer(layers.LayerTypeICMPv6NeighborSolicitation) != nil {
				confirm++
			}
		}
	}
	if confirm == 0 {
		t.Fatal("no link address confirmation on restart")
	}
	na := ndp(t, tv, gateway, tvLL, vmLL, 136, &layers.ICMPv6NeighborAdvertisement{
		TargetAddress: tvLL.AsSlice(), Flags: 0x60, Options: layers.ICMPv6Options{{Type: 2, Data: tv[:]}},
	})
	checkRA(t, fresh.Handle(na, now.Add(17*time.Second)), tv, tvLL, false)
}

func TestConcurrentSnapshotsAndPacketInput(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	payload := packetUDP(t, tv, gateway, c.Policies[tv].Fixed, ip("203.0.113.2"), 50000, 443, []byte("datagram"))
	req := rs(t, tv, tvLL)
	var workers sync.WaitGroup
	for i := 0; i < 4; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			s.Handle(req, now)
			s.Handle(payload, now)
			s.State()
			s.Tick(now)
			s.Status(now)
			s.Return(payload[14:], now)
			if _, err := s.Configure(c, now); err != nil {
				t.Error(err)
			}
		}()
	}
	workers.Wait()
}

func FuzzTruncatedLANFrames(f *testing.F) {
	c := config()
	for _, p := range [][]byte{
		arp(f, tv, broadcast, 1, c.First, c.VM),
		rs(f, tv, tvLL),
		ns(f, tv, tvLL, vmDNS),
		clientFrame(f, hello(f, printer)),
		packetUDP(f, tv, gateway, c.Policies[tv].Fixed, c.DNS, 54021, 53, []byte("dns")),
	} {
		for n := 0; n < len(p); n += 13 {
			f.Add(p[:n])
		}
		f.Add(p)
	}
	f.Fuzz(func(t *testing.T, packet []byte) {
		s, now := ready(t, c, lan.State{})
		r := s.Handle(packet, now)
		if len(r.IP) != 0 && r.Source != tv {
			t.Fatal("non-managed source routed")
		}
		s.Return(packet, now)
		s.Status(now)
	})
}
