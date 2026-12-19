package lan_test

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
)

func competing(t testing.TB, src netip.Addr, typ dhcp.MessageType) []byte {
	q, err := dhcp.NewReplyFromRequest(hello(t, gateway), dhcp.WithMessageType(typ),
		dhcp.WithOption(dhcp.OptServerIdentifier(src.AsSlice())), dhcp.WithYourIP(ip("192.168.7.201").AsSlice()))
	requireOK(t, err)
	return packetUDP(t, router, broadcast, src, limited, 67, 68, q.ToBytes())
}

func TestCompetingServerAndRestart(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	a, _ := dora(t, s, &now, hello(t, tv))
	req, err := dhcp.NewRenewFromAck(a)
	requireOK(t, err)
	// Even a previously successful installation starts with no authority.
	for _, typ := range []dhcp.MessageType{dhcp.MessageTypeOffer, dhcp.MessageTypeAck, dhcp.MessageTypeNak} {
		reboot := newServer(t, c, s.State())
		noOutput(t, reboot.Handle(clientFrame(t, req), now))
		reboot.Tick(now)
		reboot.Handle(competing(t, c.Router, typ), now)
		for i := 0; i < 12; i++ {
			reboot.Tick(now.Add(time.Second * time.Duration(i)))
		}
		at := now.Add(12 * time.Second)
		if st := reboot.Status(at); !st.VMReady || st.DHCPReady || st.OtherDHCP != c.Router {
			t.Fatal(st)
		}
		noOutput(t, reboot.Handle(clientFrame(t, req), at))
		noOutput(t, reboot.Handle(clientFrame(t, hello(t, other)), at))
		if len(reboot.State().Leases) != 1 {
			t.Fatal("conflict destroyed existing leases")
		}
	}
	// Detect an unexpected server after startup. Pending offers must also stop.
	pending := s.Handle(clientFrame(t, hello(t, printer)), now)
	if len(pending.Frames) == 0 {
		t.Fatal("no pending offer")
	}
	noOutput(t, s.Handle(competing(t, c.Router, dhcp.MessageTypeAck), now))
	noOutput(t, s.Handle(competing(t, ip("192.168.7.77"), dhcp.MessageTypeOffer), now))
	noOutput(t, s.Tick(now.Add(time.Second)))
	if s.Status(now).OtherDHCP != c.Router {
		t.Fatal("first incident lost")
	}
	noOutput(t, s.Handle(clientFrame(t, req), now))
	if r, err := s.Configure(c, now); err != nil || len(r.Frames) > 0 || s.Status(now).DHCPReady {
		t.Fatal("reloading policy resumed disabled server")
	}
	c.DHCP = false
	_, err = s.Configure(c, now)
	requireOK(t, err)
	if st := s.Status(now); st.DHCPReady || !st.VMReady || !st.IPv6Ready {
		t.Fatal(st)
	}
	c.DHCP = true
	_, err = s.Configure(c, now)
	requireOK(t, err)
	if s.Status(now).DHCPReady {
		t.Fatal("skipped new server detection")
	}
	s.Tick(now.Add(2 * time.Second))
	s.Tick(now.Add(4 * time.Second))
	serverReply(t, s.Handle(clientFrame(t, req), now.Add(5*time.Second)), dhcp.MessageTypeAck, tv)
}

func TestDeclineReleaseQuarantineAndExpiration(t *testing.T) {
	c := config()
	c.Last = c.First.Next()
	c.Lease = 30 * time.Second
	s, now := ready(t, c, lan.State{})
	a, _ := dora(t, s, &now, hello(t, printer))
	decline, err := dhcp.New(dhcp.WithHwAddr(printer[:]), dhcp.WithMessageType(dhcp.MessageTypeDecline),
		dhcp.WithOption(dhcp.OptRequestedIPAddress(a.YourIPAddr)), dhcp.WithOptionCopied(a, dhcp.OptionServerIdentifier))
	requireOK(t, err)
	// Another source cannot decline or release someone else's lease.
	decline.ClientHWAddr = other[:]
	noOutput(t, s.Handle(clientFrame(t, decline), now))
	if len(s.State().Leases) != 1 || len(s.State().Declined) != 0 {
		t.Fatal("accepted false decline")
	}
	decline.ClientHWAddr = printer[:]
	r := s.Handle(clientFrame(t, decline), now)
	noOutput(t, r)
	if !r.Dirty || len(s.State().Leases) != 0 || !s.State().Declined[c.First].Equal(now.Add(10*time.Minute)) {
		t.Fatal(s.State())
	}
	j, err := json.Marshal(s.State())
	requireOK(t, err)
	var persisted lan.State
	requireOK(t, json.Unmarshal(j, &persisted))
	s, now = ready(t, c, persisted)
	b, _ := dora(t, s, &now, hello(t, other))
	if !b.YourIPAddr.Equal(c.Last.AsSlice()) {
		t.Fatal("declined IP reallocated")
	}
	noOutput(t, s.Handle(clientFrame(t, hello(t, printer)), now))
	if !s.Status(now).PoolExhausted {
		t.Fatal("pool exhaustion missing")
	}
	release, err := dhcp.NewReleaseFromACK(b)
	requireOK(t, err)
	release.ClientHWAddr = printer[:]
	noOutput(t, s.Handle(clientFrame(t, release), now))
	if len(s.State().Leases) != 1 {
		t.Fatal("accepted forged release")
	}
	release.ClientHWAddr = other[:]
	r = s.Handle(clientFrame(t, release), now)
	noOutput(t, r)
	if !r.Dirty || len(s.State().Leases) != 0 || s.Status(now).PoolExhausted {
		t.Fatal("not released")
	}
	c1, _ := dora(t, s, &now, hello(t, printer))
	if !c1.YourIPAddr.Equal(c.Last.AsSlice()) {
		t.Fatal("released IP not immediately reusable")
	}
	now = now.Add(35 * time.Second)
	if !s.Tick(now).Dirty || len(s.State().Leases) != 0 {
		t.Fatal("expired lease retained")
	}
	now = now.Add(10 * time.Minute)
	if !s.Tick(now).Dirty || len(s.State().Declined) != 0 {
		t.Fatal("quarantine never ended")
	}
}

func TestExcludeMigrationAndProbeConflicts(t *testing.T) {
	c := config()
	c.First, c.Last = ip("192.168.7.1"), ip("192.168.7.13")
	// .1 router, .2 VM, .3 fixed, .4 local DNS, .5 old pool, .6 announced,
	// .7 positive ARP probe answer, .8 concurrent probe, .9 available, .10 Mac.
	c.Policies[tv] = lan.Policy{Managed: true, Fixed: ip("192.168.7.3")}
	c.Excluded = []netip.Addr{ip("192.168.7.5")}
	s, now := ready(t, c, lan.State{})
	unavailable := ip("192.168.7.6")
	s.Handle(arp(t, other, broadcast, 1, unavailable, unavailable), now)
	q := hello(t, printer, dhcp.WithOption(dhcp.OptRequestedIPAddress(c.Excluded[0].AsSlice())))
	r := s.Handle(clientFrame(t, q), now)
	for i, candidate := range []netip.Addr{ip("192.168.7.7"), ip("192.168.7.8")} {
		if len(r.Frames) != 1 || !bytes.Equal(r.Frames[0][38:42], candidate.AsSlice()) {
			t.Fatalf("wrong ARP candidate %v", r)
		}
		if i == 0 {
			r = s.Handle(arp(t, other, gateway, 2, candidate, zero), now)
		} else {
			r = s.Handle(arp(t, other, broadcast, 1, zero, candidate), now)
		}
		if !r.Dirty || !s.State().Declined[candidate].After(now) {
			t.Fatal("ARP collision not quarantined")
		}
	}
	a := pollOffer(t, s, &now, r, printer)
	if !a.YourIPAddr.Equal(ip("192.168.7.9").AsSlice()) {
		t.Fatalf("unexpected IP %s", a.YourIPAddr)
	}
	another := hello(t, lan.MAC{2, 3, 3, 3, 3, 4})
	next := pollOffer(t, s, &now, s.Handle(clientFrame(t, another), now), lan.MAC(another.ClientHWAddr))
	if !next.YourIPAddr.Equal(ip("192.168.7.11").AsSlice()) {
		t.Fatal("overlapping offers or Mac address leased")
	}
}

func TestDHCPInformRebootAndReservationCollision(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	q, err := dhcp.NewInform(tv[:], c.Policies[tv].Fixed.AsSlice())
	requireOK(t, err)
	r := s.Handle(clientFrame(t, q), now)
	a := serverReply(t, r, dhcp.MessageTypeAck, tv)
	if r.Dirty || a.IPAddressLeaseTime(0) != 0 || !a.YourIPAddr.IsUnspecified() || !a.Router()[0].Equal(c.VM.AsSlice()) {
		t.Fatal(a.Summary())
	}
	unknown, err := dhcp.New(dhcp.WithHwAddr(printer[:]), dhcp.WithMessageType(dhcp.MessageTypeRequest),
		dhcp.WithOption(dhcp.OptRequestedIPAddress(c.Last.AsSlice())))
	requireOK(t, err)
	noOutput(t, s.Handle(clientFrame(t, unknown), now))
	unknown.UpdateOption(dhcp.OptRequestedIPAddress(ip("192.168.8.42").AsSlice()))
	serverReply(t, s.Handle(clientFrame(t, unknown), now), dhcp.MessageTypeNak, printer)
	a, req := dora(t, s, &now, hello(t, printer))
	c.Policies[other] = lan.Policy{Fixed: c.First}
	if _, err := s.Configure(c, now); err == nil {
		t.Fatal("reservation stolen")
	}
	req.DeleteOption(dhcp.OptionServerIdentifier)
	serverReply(t, s.Handle(clientFrame(t, req), now), dhcp.MessageTypeAck, printer)
	req.UpdateOption(dhcp.OptServerIdentifier(c.Router.AsSlice()))
	noOutput(t, s.Handle(clientFrame(t, req), now))
	if !a.YourIPAddr.Equal(c.First.AsSlice()) {
		t.Fatal(a.Summary())
	}
	delete(c.Policies, other)
	c.Policies[printer] = lan.Policy{Managed: true}
	_, err = s.Configure(c, now)
	requireOK(t, err)
	if d := device(t, s.Status(now), printer); !d.Managed || d.Granted {
		t.Fatal("policy was never renewed")
	}
	renew, err := dhcp.NewRenewFromAck(a)
	requireOK(t, err)
	ack := serverReply(t, s.Handle(clientFrame(t, renew), now), dhcp.MessageTypeAck, printer)
	if !ack.Router()[0].Equal(c.VM.AsSlice()) || !ack.DNS()[0].Equal(c.VM.AsSlice()) {
		t.Fatal("policy not applied")
	}
	if !device(t, s.Status(now), printer).Granted {
		t.Fatal("renewal not reflected")
	}
}

func TestMalformedDHCPDoesNotMutateState(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	disc := hello(t, printer)
	raw := disc.ToBytes()
	for _, size := range []int{0, 20, 235, 239, 241} {
		noOutput(t, s.Handle(packetUDP(t, printer, broadcast, zero, limited, 68, 67, raw[:size]), now))
	}
	for _, mutate := range []func([]byte){
		func(b []byte) { b[0] = 2 },
		func(b []byte) { b[2] = 16 },
		func(b []byte) { b[3] = 1 },
		func(b []byte) { b[24] = 1 },
		func(b []byte) { b[28] = 8 },
		func(b []byte) { b[236] = 0 },
		func(b []byte) { b[240] = 53; b[241] = 255 },
		func(b []byte) { copy(b[240:], []byte{53, 1, 1, 53, 1, 1, 255}) },
	} {
		r := bytes.Clone(raw)
		mutate(r)
		noOutput(t, s.Handle(packetUDP(t, printer, broadcast, zero, limited, 68, 67, r), now))
	}
	for _, pos := range []int{24, 40, 70} {
		f := clientFrame(t, disc)
		f[pos] ^= 1
		noOutput(t, s.Handle(f, now))
	}
	if len(s.State().Leases) != 0 || len(s.Status(now).Devices) != 1 {
		t.Fatal("malformed packets registered as clients")
	}
}
