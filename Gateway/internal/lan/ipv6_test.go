package lan_test

import (
	"bytes"
	"encoding/binary"
	"net/netip"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
)

var (
	tvLL       = ip("fe80::abcd:4321")
	printerLL  = ip("fe80::dcba")
	vmLL       = lan.LinkLocal(gateway)
	vmDNS      = lan.DNS6(gateway)
	allRouters = ip("ff02::2")
	allNodes   = ip("ff02::1")
)

func multicast(a netip.Addr) lan.MAC {
	b := a.As16()
	return lan.MAC{0x33, 0x33, b[12], b[13], b[14], b[15]}
}

func ndp(t testing.TB, m, d lan.MAC, src, dst netip.Addr, kind uint8, body gopacket.SerializableLayer) []byte {
	t.Helper()
	p := &layers.IPv6{Version: 6, HopLimit: 255, NextHeader: layers.IPProtocolICMPv6, SrcIP: src.AsSlice(), DstIP: dst.AsSlice()}
	h := &layers.ICMPv6{TypeCode: layers.CreateICMPv6TypeCode(kind, 0)}
	requireOK(t, h.SetNetworkLayerForChecksum(p))
	return serialize(t, ether(m, d, layers.EthernetTypeIPv6), p, h, body)
}

func rs(t testing.TB, m lan.MAC, src netip.Addr) []byte {
	return ndp(t, m, multicast(allRouters), src, allRouters, 133, &layers.ICMPv6RouterSolicitation{
		Options: layers.ICMPv6Options{{Type: 1, Data: m[:]}},
	})
}

func ns(t testing.TB, m lan.MAC, src, target netip.Addr) []byte {
	a := target.As16()
	group := ip("ff02::1:ff00:0").As16()
	copy(group[13:], a[13:])
	dst := netip.AddrFrom16(group)
	p := &layers.ICMPv6NeighborSolicitation{TargetAddress: a[:]}
	if !src.IsUnspecified() {
		p.Options = layers.ICMPv6Options{{Type: 1, Data: m[:]}}
	}
	return ndp(t, m, multicast(dst), src, dst, 135, p)
}

func decodeND(t testing.TB, f []byte) gopacket.Packet {
	t.Helper()
	p := gopacket.NewPacket(f, layers.LayerTypeEthernet, gopacket.Default)
	if err := p.ErrorLayer(); err != nil {
		t.Fatal(err.Error())
	}
	h := p.Layer(layers.LayerTypeIPv6).(*layers.IPv6)
	icmp := p.Layer(layers.LayerTypeICMPv6).(*layers.ICMPv6)
	eth := p.Layer(layers.LayerTypeEthernet).(*layers.Ethernet)
	requireOK(t, icmp.SetNetworkLayerForChecksum(h))
	if again := serialize(t, eth, h, icmp, gopacket.Payload(icmp.Payload)); !bytes.Equal(f, again) {
		t.Fatalf("bad ICMPv6 checksum or length: %x", f)
	}
	if h.HopLimit != 255 || lan.MAC(eth.SrcMAC) != gateway {
		t.Fatal("invalid gateway NDP source or hop limit")
	}
	return p
}

func checkRA(t testing.TB, r lan.Result, dest lan.MAC, ll netip.Addr, withdraw bool) {
	t.Helper()
	if len(r.Frames) != 1 || len(r.IP) > 0 {
		t.Fatalf("expected a single unicast RA: %+v", r)
	}
	p := decodeND(t, r.Frames[0])
	e := p.Layer(layers.LayerTypeEthernet).(*layers.Ethernet)
	h := p.Layer(layers.LayerTypeIPv6).(*layers.IPv6)
	if lan.MAC(e.DstMAC) != dest || !h.SrcIP.Equal(vmLL.AsSlice()) || !h.DstIP.Equal(ll.AsSlice()) {
		t.Fatalf("incorrect RA destination: %v", p)
	}
	ra := p.Layer(layers.LayerTypeICMPv6RouterAdvertisement).(*layers.ICMPv6RouterAdvertisement)
	if ra.Flags&0x18 != 8 || (ra.RouterLifetime == 0) != withdraw {
		t.Fatalf("invalid router preference or lifetime: %+v", ra)
	}
	hasAddr, hasDNS, hasRoute := false, false, false
	for _, o := range ra.Options {
		switch o.Type {
		case 1:
			hasAddr = bytes.Equal(o.Data, gateway[:])
		case 25:
			hasDNS = len(o.Data) == 22 && (binary.BigEndian.Uint32(o.Data[2:]) == 0) == withdraw && bytes.Equal(o.Data[6:], vmDNS.AsSlice())
		case 24:
			hasRoute = len(o.Data) == 22 && o.Data[0] == 128 && (binary.BigEndian.Uint32(o.Data[2:]) == 0) == withdraw && bytes.Equal(o.Data[6:], vmDNS.AsSlice())
		default:
			t.Fatalf("unexpected RA option %d", o.Type)
		}
	}
	if !hasAddr || !hasDNS || !hasRoute {
		t.Fatalf("RA did not manage router and DNS together: %+v", ra)
	}
}

func TestTargetedRAChangeAndShutdown(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	if !vmLL.IsLinkLocalUnicast() || !vmDNS.IsPrivate() || !vmDNS.Is6() || vmDNS == lan.DNS6(other) {
		t.Fatal(vmLL, vmDNS)
	}
	noOutput(t, s.Handle(rs(t, printer, printerLL), now))
	checkRA(t, s.Handle(rs(t, tv, tvLL), now), tv, tvLL, false)
	noOutput(t, s.Handle(rs(t, tv, tvLL), now))
	st := s.Status(now)
	if !device(t, st, tv).Advertised || device(t, st, tv).Seen6 || device(t, st, printer).Advertised {
		t.Fatal("announcement and observed routing must differ")
	}
	now = now.Add(26 * time.Second)
	checkRA(t, s.Tick(now), tv, tvLL, false)
	c.Policies[tv] = lan.Policy{}
	r, err := s.Configure(c, now)
	requireOK(t, err)
	checkRA(t, r, tv, tvLL, true)
	now = now.Add(time.Minute)
	noOutput(t, s.Tick(now))
	c.Policies[printer] = lan.Policy{Managed: true}
	r, err = s.Configure(c, now)
	requireOK(t, err)
	checkRA(t, r, printer, printerLL, false)
	c.DHCP = false
	r, err = s.Configure(c, now)
	requireOK(t, err)
	noOutput(t, r)
	if !device(t, s.Status(now), printer).Advertised {
		t.Fatal("DHCP pause withdrew the IPv6 gateway")
	}
	checkRA(t, s.Shutdown(now), printer, printerLL, true)
	noOutput(t, s.Shutdown(now))
	noOutput(t, s.Tick(now.Add(time.Minute)))
	noOutput(t, s.Handle(rs(t, printer, printerLL), now))
	if _, err = s.Configure(c, now); err == nil {
		t.Fatal("stopped interface reactivated")
	}
}

func TestIPv6NeighborAndDNSDelivery(t *testing.T) {
	s, now := ready(t, config(), lan.State{})
	checkRA(t, s.Handle(rs(t, tv, tvLL), now), tv, tvLL, false)
	for _, target := range []netip.Addr{vmLL, vmDNS} {
		r := s.Handle(ns(t, tv, tvLL, target), now)
		if len(r.Frames) != 1 {
			t.Fatalf("missing neighbor response for %v", target)
		}
		p := decodeND(t, r.Frames[0])
		na := p.Layer(layers.LayerTypeICMPv6NeighborAdvertisement).(*layers.ICMPv6NeighborAdvertisement)
		if !na.Router() || !na.Solicited() || !na.Override() || !na.TargetAddress.Equal(target.AsSlice()) || !bytes.Equal(na.Options[0].Data, gateway[:]) {
			t.Fatal(p)
		}
	}
	noOutput(t, s.Handle(ns(t, tv, tvLL, ip("2001:db8:1::1")), now))
	// Defend a bound address during DAD without claiming a different address.
	r := s.Handle(ns(t, other, netip.IPv6Unspecified(), vmDNS), now)
	if len(r.Frames) != 1 || lan.MAC(r.Frames[0]) != multicast(allNodes) {
		t.Fatal("DAD response must target all-nodes")
	}
	p := decodeND(t, r.Frames[0])
	if p.Layer(layers.LayerTypeICMPv6NeighborAdvertisement).(*layers.ICMPv6NeighborAdvertisement).Solicited() {
		t.Fatal("DAD defense marked solicited")
	}
	privacy := ip("2001:db8:ab:cd::43")
	dnsQ := packetUDP(t, tv, gateway, privacy, vmDNS, 45999, 53, make([]byte, 12))
	r = s.Handle(dnsQ, now)
	if !bytes.Equal(r.IP, dnsQ[14:]) || r.Source != tv {
		t.Fatal("DNS did not reach tunnel")
	}
	dnsAns := packetUDP(t, gateway, tv, vmDNS, privacy, 53, 45999, make([]byte, 12))
	if !bytes.Equal(s.ReturnTo(dnsAns[14:], tv, now), dnsAns) {
		t.Fatal("DNS response sent to wrong machine")
	}
	newAddr := ip("2001:db8:ab:cd::53")
	s.Handle(packetUDP(t, tv, gateway, newAddr, ip("2001:db8:1::f"), 43212, 443, []byte("hello")), now)
	d := device(t, s.Status(now), tv)
	if !d.Seen6 || len(d.IPv6) != 3 || d.LinkLocal != tvLL {
		t.Fatal("multiple IPv6 addresses lost", d)
	}
	noOutput(t, s.Handle(packetUDP(t, tv, gateway, privacy, vmDNS, 3000, 22, []byte{1}), now))
	noOutput(t, s.Handle(packetUDP(t, tv, gateway, tvLL, ip("2001:db8::1"), 1234, 53, []byte{2}), now))
}

func TestIPv6RouterStatusAndSeparateExpiry(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	rd := make([]byte, 22)
	binary.BigEndian.PutUint32(rd[2:], 70)
	copy(rd[6:], ip("fe80::1").AsSlice())
	upstream := &layers.ICMPv6RouterAdvertisement{
		RouterLifetime: 30, Flags: 0x08,
		Options: layers.ICMPv6Options{{Type: 1, Data: router[:]}, {Type: 25, Data: rd}},
	}
	f := ndp(t, router, multicast(allNodes), ip("fe80::1"), allNodes, 134, upstream)
	for _, offset := range []int{21, 56, 59} {
		invalid := bytes.Clone(f)
		invalid[offset] ^= 1
		noOutput(t, s.Handle(invalid, now))
		if s.Status(now).RouterSeen {
			t.Fatal("accepted invalid router advertisement")
		}
	}
	noOutput(t, s.Handle(f, now))
	if st := s.Status(now); !st.RouterSeen || !st.HighPriorityRA || len(st.RouterDNS) != 1 || st.RouterDNS[0] != ip("fe80::1") {
		t.Fatal(st)
	}
	now = now.Add(31 * time.Second)
	s.Tick(now)
	if st := s.Status(now); st.RouterSeen || st.HighPriorityRA || len(st.RouterDNS) != 1 {
		t.Fatalf("DNS expired with router: %+v", st)
	}
	now = now.Add(40 * time.Second)
	s.Tick(now)
	if len(s.Status(now).RouterDNS) != 0 {
		t.Fatal("expired RDNSS still active")
	}
}

func TestIPv6DuplicateAddressAndInvalidSources(t *testing.T) {
	c := config()
	for _, target := range []netip.Addr{vmLL, vmDNS} {
		s := newServer(t, c, lan.State{})
		begin := s.Tick(start)
		var probes int
		for _, f := range begin.Frames {
			if f[12] != 0x86 {
				continue
			}
			p := decodeND(t, f)
			if !p.Layer(layers.LayerTypeIPv6).(*layers.IPv6).SrcIP.IsUnspecified() {
				t.Fatal("DAD used a bound address")
			}
			if p.Layer(layers.LayerTypeICMPv6NeighborSolicitation) != nil {
				probes++
			}
		}
		if probes != 2 {
			t.Fatal("router and DNS must be checked separately")
		}
		noOutput(t, s.Handle(ns(t, other, netip.IPv6Unspecified(), target), start))
		for i := 1; i < 10; i++ {
			s.Tick(start.Add(time.Duration(i) * time.Second))
		}
		st := s.Status(start.Add(10 * time.Second))
		if st.IPv6Ready || st.IPv6Conflict != other || !st.VMReady || !st.DHCPReady {
			t.Fatalf("wrong conflict scope: %+v", st)
		}
	}
	s, now := ready(t, c, lan.State{})
	invalidRS := rs(t, tv, tvLL)
	copy(invalidRS[6:12], printer[:])
	noOutput(t, s.Handle(invalidRS, now))
	if len(s.Status(now).Devices) != 1 {
		t.Fatal("learned spoofed NDP source")
	}
	noOutput(t, s.Handle(ndp(t, tv, multicast(allRouters), tvLL, allRouters, 133, gopacket.Payload([]byte{0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0})), now))
	noOutput(t, s.Handle(rs(t, tv, ip("2001:db8::10")), now))
	noOutput(t, s.Handle(rs(t, tv, netip.IPv6Unspecified()), now))
}
