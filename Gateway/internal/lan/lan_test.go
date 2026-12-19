package lan_test

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net/netip"
	"reflect"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
)

var (
	ip         = netip.MustParseAddr
	start      = time.Unix(1800000000, 0).UTC()
	gateway    = lan.MAC{0x02, 0, 0, 0, 0, 2}
	tv         = lan.MAC{0x02, 0, 0, 0, 0, 11}
	printer    = lan.MAC{0x02, 0, 0, 0, 0, 12}
	other      = lan.MAC{0x02, 0, 0, 0, 0, 13}
	router     = lan.MAC{0x02, 0, 0, 0, 0, 1}
	broadcast  = lan.MAC{255, 255, 255, 255, 255, 255}
	limited    = ip("255.255.255.255")
	testVM     = ip("192.168.7.2")
	testRouter = ip("192.168.7.1")
	dns        = ip("192.168.7.4")
	zero       = netip.IPv4Unspecified()
)

func config() lan.Config {
	return lan.Config{
		MAC: gateway, VM: testVM, Host: ip("192.168.7.10"), Router: testRouter, DNS: dns,
		Prefix: netip.MustParsePrefix("192.168.7.0/24"), First: ip("192.168.7.20"), Last: ip("192.168.7.75"),
		Policies: map[lan.MAC]lan.Policy{tv: {Managed: true, Fixed: ip("192.168.7.88")}},
		DHCP:     true, IPv6: true, Lease: time.Hour,
	}
}

func requireOK(t testing.TB, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func newServer(t testing.TB, c lan.Config, state lan.State) *lan.Server {
	t.Helper()
	s, err := lan.New(c, state)
	requireOK(t, err)
	return s
}

// The fixtures drive a logical clock only. No vmnet, sockets, host network
// introspection, external DHCP server or privileges are involved.
func ready(t testing.TB, c lan.Config, state lan.State) (*lan.Server, time.Time) {
	t.Helper()
	s := newServer(t, c, state)
	now := start
	for i := 0; i <= 40; i++ {
		s.Tick(now)
		now = now.Add(250 * time.Millisecond)
	}
	st := s.Status(now)
	if !st.VMReady || st.DHCPReady != c.DHCP || st.IPv6Ready != c.IPv6 {
		t.Fatalf("startup failed: %+v", st)
	}
	return s, now
}

func serialize(t testing.TB, l ...gopacket.SerializableLayer) []byte {
	t.Helper()
	b := gopacket.NewSerializeBuffer()
	requireOK(t, gopacket.SerializeLayers(b, gopacket.SerializeOptions{FixLengths: true, ComputeChecksums: true}, l...))
	return b.Bytes()
}

func ether(a, b lan.MAC, kind layers.EthernetType) *layers.Ethernet {
	return &layers.Ethernet{SrcMAC: a[:], DstMAC: b[:], EthernetType: kind}
}

func arp(t testing.TB, m, d lan.MAC, op uint16, src, target netip.Addr) []byte {
	dest := d
	if op == 1 {
		dest = lan.MAC{}
	}
	return serialize(t, ether(m, d, layers.EthernetTypeARP), &layers.ARP{
		AddrType: layers.LinkTypeEthernet, Protocol: layers.EthernetTypeIPv4,
		Operation: op, SourceHwAddress: m[:], SourceProtAddress: src.AsSlice(),
		DstHwAddress: dest[:], DstProtAddress: target.AsSlice(),
	})
}

func packetUDP(t testing.TB, m, d lan.MAC, src, dst netip.Addr, from, to uint16, data []byte) []byte {
	t.Helper()
	udp := &layers.UDP{SrcPort: layers.UDPPort(from), DstPort: layers.UDPPort(to)}
	if src.Is4() {
		p := &layers.IPv4{Version: 4, TTL: 64, Protocol: layers.IPProtocolUDP, SrcIP: src.AsSlice(), DstIP: dst.AsSlice()}
		requireOK(t, udp.SetNetworkLayerForChecksum(p))
		return serialize(t, ether(m, d, layers.EthernetTypeIPv4), p, udp, gopacket.Payload(data))
	}
	p := &layers.IPv6{Version: 6, HopLimit: 64, NextHeader: layers.IPProtocolUDP, SrcIP: src.AsSlice(), DstIP: dst.AsSlice()}
	requireOK(t, udp.SetNetworkLayerForChecksum(p))
	return serialize(t, ether(m, d, layers.EthernetTypeIPv6), p, udp, gopacket.Payload(data))
}

func noOutput(t testing.TB, r lan.Result) {
	t.Helper()
	if len(r.Frames) > 0 || len(r.IP) > 0 {
		t.Fatalf("unexpected output: %+v", r)
	}
}

func serverReply(t testing.TB, r lan.Result, want dhcp.MessageType, mac lan.MAC) *dhcp.DHCPv4 {
	t.Helper()
	if len(r.IP) > 0 || len(r.Frames) != 1 {
		t.Fatalf("expected one DHCP frame, got %+v", r)
	}
	f := r.Frames[0]
	p := gopacket.NewPacket(f, layers.LayerTypeEthernet, gopacket.Default)
	if err := p.ErrorLayer(); err != nil {
		t.Fatal(err.Error())
	}
	eth := p.Layer(layers.LayerTypeEthernet).(*layers.Ethernet)
	h := p.Layer(layers.LayerTypeIPv4).(*layers.IPv4)
	u := p.Layer(layers.LayerTypeUDP).(*layers.UDP)
	// Re-serialize all headers with a second implementation. This verifies
	// checksums independently of the gateway's own parser and generator.
	requireOK(t, u.SetNetworkLayerForChecksum(h))
	if copy := serialize(t, eth, h, u, gopacket.Payload(u.Payload)); !bytes.Equal(copy, f) {
		t.Fatalf("invalid IPv4/UDP checksum or length: %x vs %x", f, copy)
	}
	if lan.MAC(eth.SrcMAC) != gateway || !h.SrcIP.Equal(testVM.AsSlice()) || u.SrcPort != 67 || u.DstPort != 68 {
		t.Fatalf("VM is not the DHCP source: %v", p)
	}
	msg, err := dhcp.FromBytes(u.Payload)
	requireOK(t, err)
	if msg.OpCode != dhcp.OpcodeBootReply || msg.MessageType() != want || !msg.ServerIdentifier().Equal(testVM.AsSlice()) ||
		lan.MAC(msg.ClientHWAddr) != mac {
		t.Fatal(msg.Summary())
	}
	return msg
}

func hello(t testing.TB, m lan.MAC, mods ...dhcp.Modifier) *dhcp.DHCPv4 {
	t.Helper()
	d, err := dhcp.NewDiscovery(m[:], mods...)
	requireOK(t, err)
	return d
}

func clientFrame(t testing.TB, q *dhcp.DHCPv4) []byte {
	t.Helper()
	m := lan.MAC(q.ClientHWAddr)
	addr := netip.AddrFrom4([4]byte(q.ClientIPAddr.To4()))
	if addr == zero || q.IsBroadcast() {
		return packetUDP(t, m, broadcast, addr, limited, 68, 67, q.ToBytes())
	}
	return packetUDP(t, m, gateway, addr, testVM, 68, 67, q.ToBytes())
}

func pollOffer(t testing.TB, s *lan.Server, now *time.Time, r lan.Result, m lan.MAC) *dhcp.DHCPv4 {
	t.Helper()
	for i := 0; i < 20; i++ {
		for _, f := range r.Frames {
			if binary.BigEndian.Uint16(f[12:]) == 0x0800 {
				return serverReply(t, lan.Result{Frames: [][]byte{f}}, dhcp.MessageTypeOffer, m)
			}
		}
		*now = now.Add(100 * time.Millisecond)
		r = s.Tick(*now)
	}
	t.Fatal("DHCPOFFER not received")
	return nil
}

func dora(t testing.TB, s *lan.Server, now *time.Time, q *dhcp.DHCPv4) (*dhcp.DHCPv4, *dhcp.DHCPv4) {
	t.Helper()
	m := lan.MAC(q.ClientHWAddr)
	offer := pollOffer(t, s, now, s.Handle(clientFrame(t, q), *now), m)
	if offer.TransactionID != q.TransactionID {
		t.Fatal("wrong transaction ID")
	}
	req, err := dhcp.NewRequestFromOffer(offer, dhcp.WithOptionCopied(q, dhcp.OptionClientIdentifier))
	requireOK(t, err)
	res := s.Handle(clientFrame(t, req), *now)
	if !res.Dirty {
		t.Fatal("ACK without durable state")
	}
	ack := serverReply(t, res, dhcp.MessageTypeAck, m)
	if !ack.YourIPAddr.Equal(offer.YourIPAddr) {
		t.Fatal("lease changed after offer")
	}
	return ack, req
}

func device(t testing.TB, st lan.Status, m lan.MAC) lan.Device {
	t.Helper()
	for _, d := range st.Devices {
		if d.MAC == m {
			return d
		}
	}
	t.Fatalf("missing device %v: %+v", m, st)
	return lan.Device{}
}

func TestValidateAndPersistentState(t *testing.T) {
	c := config()
	requireOK(t, lan.Validate(c))
	for _, change := range []func(*lan.Config){
		func(c *lan.Config) { c.VM = c.Host },
		func(c *lan.Config) { c.Host = c.Router },
		func(c *lan.Config) { c.First = ip("192.168.7.0") },
		func(c *lan.Config) { c.Last = limited },
		func(c *lan.Config) { c.Last = ip("192.168.7.255") },
		func(c *lan.Config) { c.DNS = c.VM },
		func(c *lan.Config) { c.DNS = c.Host },
		func(c *lan.Config) { c.Policies[printer] = c.Policies[tv] },
		func(c *lan.Config) { c.Policies[printer] = lan.Policy{Fixed: c.VM} },
		func(c *lan.Config) { c.Excluded = []netip.Addr{c.Policies[tv].Fixed} },
		func(c *lan.Config) { c.MAC = broadcast },
		func(c *lan.Config) { c.Prefix = netip.MustParsePrefix("2001:db8::/64") },
		func(c *lan.Config) { c.Lease = -time.Second },
	} {
		invalid := config()
		change(&invalid)
		if _, err := lan.New(invalid, lan.State{}); err == nil {
			t.Fatalf("accepted invalid config: %+v", invalid)
		}
	}
	m, err := lan.ParseMAC("02-00-00-00-00-0b")
	requireOK(t, err)
	if m != tv || !m.Private() || m.String() != "02:00:00:00:00:0b" {
		t.Fatal("MAC parse")
	}
	for _, invalid := range []string{"hello", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "33:33:00:00:00:01", "02:00:00:00:00:00:00:00"} {
		if _, err := lan.ParseMAC(invalid); err == nil {
			t.Fatal("accepted invalid MAC", invalid)
		}
	}
	bad := lan.State{Leases: []lan.Lease{{IP: c.First, MAC: tv, Expires: start.Add(time.Hour)}, {IP: c.First, MAC: printer, Expires: start.Add(time.Hour)}}}
	if _, err := lan.New(c, bad); err == nil {
		t.Fatal("duplicate lease accepted")
	}
	bad.Leases[1].IP = c.VM
	if _, err := lan.New(c, bad); err == nil {
		t.Fatal("VM lease accepted")
	}
}

func TestStartupAndARPConflict(t *testing.T) {
	c := config()
	s := newServer(t, c, lan.State{})
	now := start
	var probes, claims, checks int
	for i := 0; i < 42; i++ {
		r := s.Tick(now)
		for _, f := range r.Frames {
			p := gopacket.NewPacket(f, layers.LayerTypeEthernet, gopacket.Default)
			if err := p.ErrorLayer(); err != nil {
				t.Fatal(err.Error())
			}
			e := p.Layer(layers.LayerTypeEthernet).(*layers.Ethernet)
			if lan.MAC(e.SrcMAC) != gateway {
				t.Fatal("wrong Ethernet identity")
			}
			if a, ok := p.Layer(layers.LayerTypeARP).(*layers.ARP); ok {
				if lan.MAC(a.SourceHwAddress) != gateway || lan.MAC(e.DstMAC) != broadcast || !bytes.Equal(a.DstProtAddress, testVM.AsSlice()) {
					t.Fatal(a)
				}
				switch netip.AddrFrom4([4]byte(a.SourceProtAddress)) {
				case zero:
					probes++
				case testVM:
					claims++
				default:
					t.Fatal("using a non-VM address")
				}
			}
			if u, ok := p.Layer(layers.LayerTypeUDP).(*layers.UDP); ok {
				q, err := dhcp.FromBytes(u.Payload)
				requireOK(t, err)
				if q.MessageType() != dhcp.MessageTypeDiscover || !q.IsBroadcast() {
					t.Fatal("probe requests a lease")
				}
				checks++
			}
		}
		if now.Sub(start) < 4*time.Second && s.Status(now).VMReady {
			t.Fatal("address bound prematurely")
		}
		now = now.Add(250 * time.Millisecond)
	}
	if probes != 3 || claims != 2 || checks != 2 {
		t.Fatalf("probes=%d claims=%d checks=%d", probes, claims, checks)
	}
	ask := arp(t, printer, broadcast, 1, c.First, c.VM)
	r := s.Handle(ask, now)
	if len(r.Frames) != 1 {
		t.Fatal("no ARP reply")
	}
	response := gopacket.NewPacket(r.Frames[0], layers.LayerTypeEthernet, gopacket.Default).Layer(layers.LayerTypeARP).(*layers.ARP)
	if response.Operation != 2 || lan.MAC(response.DstHwAddress) != printer || !bytes.Equal(response.SourceProtAddress, c.VM.AsSlice()) {
		t.Fatal(response)
	}
	noOutput(t, s.Handle(arp(t, printer, broadcast, 1, c.First, c.Host), now))
	noOutput(t, s.Handle(arp(t, printer, broadcast, 1, c.First, c.Router), now))
	noOutput(t, s.Handle(arp(t, other, broadcast, 1, c.VM, c.VM), now))
	st := s.Status(now)
	if st.VMReady || st.DHCPReady || st.IPv6Ready || st.VMConflict != other {
		t.Fatal(st)
	}
	noOutput(t, s.Handle(clientFrame(t, hello(t, printer)), now))
	noOutput(t, s.Tick(now.Add(time.Hour)))
	// Both a simultaneous competing probe and a positive ownership reply
	// block a fresh start, without ever announcing the address.
	for _, f := range [][]byte{arp(t, other, broadcast, 1, zero, c.VM), arp(t, other, gateway, 2, c.VM, zero)} {
		s = newServer(t, c, lan.State{})
		s.Tick(start)
		noOutput(t, s.Handle(f, start.Add(time.Millisecond)))
		noOutput(t, s.Tick(start.Add(time.Hour)))
		if s.Status(start).VMConflict != other || s.Status(start).VMReady {
			t.Fatal("boot conflict ignored")
		}
	}
}

func TestTwoClientsAndLeaseRestore(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	cid := []byte{1, 2, 3, 4, 5, 6, 7}
	q := hello(t, tv, dhcp.WithOption(dhcp.OptClientIdentifier(cid)), dhcp.WithOption(dhcp.OptHostName("living-room")), dhcp.WithBroadcast(true))
	a, req := dora(t, s, &now, q)
	if !a.YourIPAddr.Equal(c.Policies[tv].Fixed.AsSlice()) || !a.Router()[0].Equal(c.VM.AsSlice()) || !a.DNS()[0].Equal(c.VM.AsSlice()) || !bytes.Equal(a.Options.Get(dhcp.OptionClientIdentifier), cid) {
		t.Fatal(a.Summary())
	}
	if a.IPAddressLeaseTime(0) != time.Hour || a.IPAddressRenewalTime(0) != time.Minute*30 || a.IPAddressRebindingTime(0) != time.Second*3150 {
		t.Fatal(a.Summary())
	}
	dupe := s.Handle(clientFrame(t, req), now)
	if lan.MAC(dupe.Frames[0]) != broadcast {
		t.Fatal("broadcast bit ignored")
	}
	again := serverReply(t, dupe, dhcp.MessageTypeAck, tv)
	if !again.YourIPAddr.Equal(a.YourIPAddr) || len(s.State().Leases) != 1 {
		t.Fatal("duplicate ACK created another lease")
	}
	b, _ := dora(t, s, &now, hello(t, printer, dhcp.WithOption(dhcp.OptRequestedIPAddress(c.Policies[tv].Fixed.AsSlice()))))
	if !b.YourIPAddr.Equal(c.First.AsSlice()) || !b.Router()[0].Equal(c.Router.AsSlice()) || !b.DNS()[0].Equal(c.DNS.AsSlice()) {
		t.Fatal(b.Summary())
	}
	st := s.Status(now)
	if d := device(t, st, tv); d.Hostname != "living-room" || !d.Granted || d.Seen4 {
		t.Fatalf("grant != observed: %+v", d)
	}
	if d := device(t, st, printer); d.Granted || d.Managed || d.LeaseUntil.IsZero() {
		t.Fatal(d)
	}
	snapshot := s.State()
	if len(snapshot.Leases) != 2 {
		t.Fatal(snapshot)
	}
	buf, err := json.Marshal(snapshot)
	requireOK(t, err)
	var state lan.State
	requireOK(t, json.Unmarshal(buf, &state))
	for _, l := range snapshot.Leases {
		if len(l.ClientID) > 0 {
			l.ClientID[0] = 0xff
		}
	}
	if reflect.DeepEqual(s.State(), snapshot) {
		t.Fatal("State aliases mutable table")
	}
	restarted, _ := ready(t, c, state)
	renew, err := dhcp.NewRenewFromAck(a, dhcp.WithOption(dhcp.OptClientIdentifier(cid)))
	requireOK(t, err)
	now = now.Add(time.Minute * 30)
	r := restarted.Handle(clientFrame(t, renew), now)
	if !r.Dirty || lan.MAC(r.Frames[0]) != tv {
		t.Fatal("unicast renewal not saved")
	}
	bound := serverReply(t, r, dhcp.MessageTypeAck, tv)
	if !bound.YourIPAddr.Equal(a.YourIPAddr) || !device(t, restarted.Status(now), tv).LeaseUntil.Equal(now.Add(time.Hour)) {
		t.Fatal(bound.Summary())
	}
	renew.SetBroadcast()
	serverReply(t, restarted.Handle(clientFrame(t, renew), now), dhcp.MessageTypeAck, tv)
	otherID, err := dhcp.NewRenewFromAck(a, dhcp.WithOption(dhcp.OptClientIdentifier([]byte{1, 3, 7})))
	requireOK(t, err)
	serverReply(t, restarted.Handle(clientFrame(t, otherID), now), dhcp.MessageTypeNak, tv)
	noOutput(t, restarted.Handle(clientFrame(t, hello(t, other, dhcp.WithOption(dhcp.OptClientIdentifier(cid)))), now))
}
