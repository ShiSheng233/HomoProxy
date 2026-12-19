package lan_test

import (
	"errors"
	"net/netip"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
)

func TestHostDoesNotBecomeAClient(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	hostLL, host6 := ip("fe80::ab"), ip("2001:db8:1::ab")
	local := lan.HostIdentity{
		MACs:      map[lan.MAC]bool{printer: true},
		Addresses: map[netip.Addr]bool{c.First: true, host6: true, hostLL: true},
	}
	out, err := s.ProtectHost(local, now)
	requireOK(t, err)
	noOutput(t, out)
	// The caller cannot weaken the host guard by recycling its maps.
	clear(local.MACs)
	clear(local.Addresses)
	for _, frame := range [][]byte{
		clientFrame(t, hello(t, printer)),
		clientFrame(t, hello(t, other, dhcp.WithOption(dhcp.OptClientIdentifier(append([]byte{1}, printer[:]...))))),
		arp(t, printer, broadcast, 1, c.Host, testVM),
		arp(t, other, broadcast, 1, c.First, testVM),
		rs(t, printer, printerLL),
		ns(t, printer, printerLL, vmLL),
		ns(t, printer, netip.IPv6Unspecified(), vmDNS),
		rs(t, tv, hostLL),
		ns(t, tv, hostLL, vmDNS),
		ns(t, tv, netip.IPv6Unspecified(), hostLL),
		packetUDP(t, tv, gateway, host6, ip("2001:db8:ff::1"), 40000, 443, nil),
		packetUDP(t, tv, gateway, ip("2001:db8:1::22"), host6, 40000, 443, nil),
	} {
		noOutput(t, s.Handle(frame, now))
	}
	noOutput(t, s.Tick(now.Add(4*time.Second)))
	if len(s.State().LinkHints) != 0 || len(s.State().Leases) != 0 || len(s.Status(now).Devices) != 1 {
		t.Fatal("host traffic became a lease, learned neighbor or IPv6 hint")
	}
	now = now.Add(5 * time.Second)
	offer, _ := dora(t, s, &now, hello(t, other))
	if !offer.YourIPAddr.Equal(c.First.Next().AsSlice()) {
		t.Fatal("allocated a physical address from the DHCP pool")
	}
	checkRA(t, s.Handle(rs(t, tv, tvLL), now), tv, tvLL, false)
	c.Policies[printer] = lan.Policy{Managed: true}
	if _, err := s.Configure(c, now); !errors.Is(err, lan.ErrHostDevice) {
		t.Fatal("reconfiguration allowed the physical NIC as a client")
	}
	delete(c.Policies, printer)
	c.Policies[other] = lan.Policy{Fixed: c.First}
	if _, err := s.Configure(c, now); !errors.Is(err, lan.ErrHostAddress) {
		t.Fatal("reconfiguration reserved a physical NIC address")
	}
}

func TestHostRotationRevokesLeasesAndReturnPaths(t *testing.T) {
	c := config()
	c.Policies[tv] = lan.Policy{Managed: true}
	s, now := ready(t, c, lan.State{})
	lease, _ := dora(t, s, &now, hello(t, tv))
	addr := netip.AddrFrom4([4]byte(lease.YourIPAddr.To4()))
	addr6 := ip("2001:db8:1::75")
	checkRA(t, s.Handle(rs(t, tv, tvLL), now), tv, tvLL, false)
	var replies [][]byte
	for _, pair := range [][2]netip.Addr{{addr, ip("203.0.113.2")}, {addr6, ip("2001:db8:ff::2")}} {
		in := packetUDP(t, tv, gateway, pair[0], pair[1], 45100, 443, nil)
		if len(s.Handle(in, now).IP) == 0 || !s.Owns(pair[0], tv, now) {
			t.Fatal("failed to establish initial owner")
		}
		replies = append(replies, packetUDP(t, gateway, tv, pair[1], pair[0], 443, 45100, nil)[14:])
	}
	host := lan.HostIdentity{Addresses: map[netip.Addr]bool{addr: true, addr6: true, tvLL: true}}
	r, err := s.ProtectHost(host, now)
	requireOK(t, err)
	noOutput(t, r)
	if !r.Dirty || len(s.State().Leases) != 0 || len(s.State().LinkHints) != 0 || !s.State().Declined[addr].After(now) {
		t.Fatal("host address change did not revoke and quarantine stale lease/hint")
	}
	if s.Owns(addr, tv, now) || s.Owns(addr6, tv, now) {
		t.Fatal("queued packets still authorized after the Mac acquired their source")
	}
	for _, reply := range replies {
		if s.ReturnTo(reply, tv, now) != nil {
			t.Fatal("delayed reply reached an address now held by the Mac")
		}
	}
	renew, err := dhcp.NewRenewFromAck(lease)
	requireOK(t, err)
	noOutput(t, s.Handle(clientFrame(t, renew), now))
	noOutput(t, s.Tick(now.Add(time.Minute)))
	if d := device(t, s.Status(now), tv); d.Advertised || d.Seen4 || d.Seen6 || d.IPv4.IsValid() || len(d.IPv6) != 0 {
		t.Fatal("the old device still displays physical interface addresses")
	}
	r, err = s.ProtectHost(lan.HostIdentity{}, now.Add(time.Minute))
	requireOK(t, err)
	if r.Dirty || s.Owns(addr6, tv, now.Add(time.Minute)) {
		t.Fatal("retiring a physical address resurrected stale ownership")
	}
	checkRA(t, s.Handle(rs(t, tv, tvLL), now.Add(61*time.Second)), tv, tvLL, false)
}

func TestProtectHostBeforeStartupAndDuringOffer(t *testing.T) {
	cfg := config()
	stale := lan.State{
		Leases:    []lan.Lease{{MAC: printer, IP: cfg.First, Expires: start.Add(time.Hour)}},
		LinkHints: map[lan.MAC]netip.Addr{tv: tvLL},
	}
	s := newServer(t, cfg, stale)
	host := lan.HostIdentity{MACs: map[lan.MAC]bool{printer: true}, Addresses: map[netip.Addr]bool{tvLL: true}}
	r, err := s.ProtectHost(host, start)
	requireOK(t, err)
	if !r.Dirty || len(s.State().Leases) != 0 || len(s.State().LinkHints) != 0 {
		t.Fatal("stale host identities survived restore")
	}
	for i := range 12 {
		for _, frame := range s.Tick(start.Add(time.Duration(i) * time.Second)).Frames {
			if lan.MAC(frame) == tv || lan.MAC(frame) == printer {
				t.Fatal("startup attempted unicast confirmation of a local address")
			}
		}
	}
	now := start.Add(12 * time.Second)
	if r := s.Handle(clientFrame(t, hello(t, other)), now); len(r.Frames) == 0 {
		t.Fatal("missing initial address probe")
	}
	host.MACs[other] = true
	_, err = s.ProtectHost(host, now)
	requireOK(t, err)
	noOutput(t, s.Tick(now.Add(time.Second)))
	noOutput(t, s.Tick(now.Add(2*time.Second)))
	host.MACs[tv] = true
	r, err = s.ProtectHost(host, now.Add(3*time.Second))
	if !errors.Is(err, lan.ErrHostDevice) {
		t.Fatal("active managed policy collided with new host MAC")
	}
	noOutput(t, r)
	if st := s.Status(now); st.VMReady || st.DHCPReady || st.IPv6Ready {
		t.Fatal("the conflicting session continued serving clients")
	}
}

func TestHostProtectionStillDetectsCompetingDHCP(t *testing.T) {
	s, now := ready(t, config(), lan.State{})
	_, err := s.ProtectHost(lan.HostIdentity{MACs: map[lan.MAC]bool{printer: true}}, now)
	requireOK(t, err)
	frame := competing(t, config().Host, dhcp.MessageTypeOffer)
	copy(frame[6:12], printer[:])
	noOutput(t, s.Handle(frame, now))
	if st := s.Status(now); st.DHCPReady || st.OtherDHCP != config().Host {
		t.Fatal("ignoring local clients hid a competing service on the Mac")
	}
}
