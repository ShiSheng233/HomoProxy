//go:build with_gvisor

package engine

import (
	"bytes"
	"encoding/binary"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
	"github.com/miekg/dns"
)

func householdDHCPFrame(t *testing.T, cfg lan.Config, message *dhcp.DHCPv4) []byte {
	t.Helper()
	dstMAC := lan.MAC{255, 255, 255, 255, 255, 255}
	src, dst := net.IPv4zero, net.IPv4bcast
	if from := message.ClientIPAddr.To4(); from != nil && !from.IsUnspecified() {
		src, dst, dstMAC = from, cfg.VM.AsSlice(), cfg.MAC
	}
	eth := &layers.Ethernet{SrcMAC: message.ClientHWAddr, DstMAC: dstMAC[:], EthernetType: layers.EthernetTypeIPv4}
	ip := &layers.IPv4{Version: 4, TTL: 64, SrcIP: src, DstIP: dst, Protocol: layers.IPProtocolUDP}
	udp := &layers.UDP{SrcPort: 68, DstPort: 67}
	if err := udp.SetNetworkLayerForChecksum(ip); err != nil {
		t.Fatal(err)
	}
	b := gopacket.NewSerializeBuffer()
	opts := gopacket.SerializeOptions{FixLengths: true, ComputeChecksums: true}
	if err := gopacket.SerializeLayers(b, opts, eth, ip, udp, gopacket.Payload(message.ToBytes())); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func householdLease(t *testing.T, server *lan.Server, cfg lan.Config, now *time.Time, mac lan.MAC) *dhcp.DHCPv4 {
	t.Helper()
	discover, err := dhcp.NewDiscovery(mac[:])
	if err != nil {
		t.Fatal(err)
	}
	exchange := func(q *dhcp.DHCPv4, want dhcp.MessageType) *dhcp.DHCPv4 {
		t.Helper()
		result := server.Handle(householdDHCPFrame(t, cfg, q), *now)
		// A fresh offer must wait for the simulated ARP probes to finish.
		for range 12 {
			if len(result.IP) != 0 {
				t.Fatal("DHCP packet escaped to the IP proxy")
			}
			for _, frame := range result.Frames {
				if len(frame) < 42 || binary.BigEndian.Uint16(frame[12:]) != 0x0800 || frame[23] != 17 {
					continue
				}
				msg, err := dhcp.FromBytes(frame[42:])
				if err != nil || msg.MessageType() != want || msg.TransactionID != q.TransactionID ||
					lan.MAC(msg.ClientHWAddr) != mac || lan.MAC(frame[6:]) != cfg.MAC ||
					!msg.ServerIdentifier().Equal(cfg.VM.AsSlice()) || (want == dhcp.MessageTypeAck && !result.Dirty) {
					t.Fatalf("invalid DHCP %s for %s: %v", want, mac, err)
				}
				return msg
			}
			*now = now.Add(200 * time.Millisecond)
			result = server.Tick(*now)
		}
		t.Fatalf("missing DHCP %s for %s", want, mac)
		return nil
	}
	offer := exchange(discover, dhcp.MessageTypeOffer)
	request, err := dhcp.NewRequestFromOffer(offer, dhcp.WithOptionCopied(discover, dhcp.OptionClientIdentifier))
	if err != nil {
		t.Fatal(err)
	}
	ack := exchange(request, dhcp.MessageTypeAck)
	router, resolver := cfg.Router, cfg.DNS
	if cfg.Policies[mac].Managed {
		router, resolver = cfg.VM, cfg.VM
	}
	if !ack.YourIPAddr.Equal(offer.YourIPAddr) || ack.IPAddressLeaseTime(0) != cfg.Lease ||
		len(ack.Router()) != 1 || !ack.Router()[0].Equal(router.AsSlice()) ||
		len(ack.DNS()) != 1 || !ack.DNS()[0].Equal(resolver.AsSlice()) {
		t.Fatalf("incorrect lease for %s: %s", mac, ack.Summary())
	}
	return ack
}

// Two simulated DHCP clients share an Ethernet segment. Both TCP/IP stacks,
// all DNS records and the upstream echo service are in memory.
func TestHouseholdEthernetThroughSingBox(t *testing.T) {
	ip := netip.MustParseAddr
	vm := lan.MAC{2, 0, 0, 0, 0, 2}
	router := lan.MAC{2, 0, 0, 0, 0, 1}
	tv, printer := lan.MAC{2, 0, 0, 0, 0, 11}, lan.MAC{2, 0, 0, 0, 0, 12}
	cfg := lan.Config{
		MAC: vm, VM: ip("192.168.1.2"), Host: ip("192.168.1.9"), Router: ip("192.168.1.1"), DNS: ip("192.168.1.4"),
		Prefix: netip.MustParsePrefix("192.168.1.0/24"), First: ip("192.168.1.11"), Last: ip("192.168.1.12"),
		Policies: map[lan.MAC]lan.Policy{tv: {Managed: true}}, DHCP: true, Lease: time.Hour,
	}
	server, err := lan.New(cfg, lan.State{})
	if err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1800000000, 0)
	for range 12 {
		server.Tick(now)
		now = now.Add(time.Second)
	}
	if !server.Status(now).DHCPReady {
		t.Fatal("DHCP not ready after address checks")
	}
	managed := householdLease(t, server, cfg, &now, tv)
	direct := householdLease(t, server, cfg, &now, printer)
	tvIP := netip.AddrFrom4([4]byte(managed.YourIPAddr.To4()))
	printerIP := netip.AddrFrom4([4]byte(direct.YourIPAddr.To4()))
	if tvIP == printerIP || len(server.State().Leases) != 2 {
		t.Fatal("DHCP did not record two distinct leases")
	}
	var clock atomic.Int64
	clock.Store(now.UnixNano())
	current := func() time.Time { return time.Unix(0, clock.Load()) }
	bypassed := make(chan bool, 1)
	ingress := func(core *Engine, raw []byte) error {
		if len(raw) < 20 || raw[0]>>4 != 4 {
			return ErrInvalidPacket
		}
		frame := make([]byte, len(raw)+14)
		copy(frame, vm[:])
		binary.BigEndian.PutUint16(frame[12:], 0x0800)
		copy(frame[14:], raw)
		switch netip.AddrFrom4([4]byte(raw[12:])) {
		case printerIP:
			// Its DHCP default gateway is the router. Even an accidental
			// unicast to the VM must not authorize this client.
			copy(frame[6:], printer[:])
			wrongGateway := server.Handle(frame, current())
			copy(frame, router[:])
			ordinary := server.Handle(frame, current())
			bypassed <- len(wrongGateway.IP) == 0 && len(ordinary.IP) == 0 &&
				len(wrongGateway.Frames) == 0 && len(ordinary.Frames) == 0
			return nil
		case tvIP:
			copy(frame[6:], tv[:])
			result := server.Handle(frame, current())
			if result.Source != tv || len(result.IP) == 0 || len(result.Frames) != 0 {
				t.Error("managed IP packet did not reach the forwarding path")
				return ErrInvalidPacket
			}
			return core.Input(result.IP)
		default:
			return ErrInvalidPacket
		}
	}
	create := func(inject func([]byte) error) *Engine {
		return New(func(raw []byte) error {
			if len(raw) < 20 || netip.AddrFrom4([4]byte(raw[16:])) != tvIP ||
				server.ReturnTo(raw, printer, current()) != nil {
				t.Error("response reached an unauthorized destination")
				return ErrInvalidPacket
			}
			frame := server.ReturnTo(raw, tv, current())
			if len(frame) < 14+len(raw) || lan.MAC(frame) != tv || lan.MAC(frame[6:]) != vm ||
				binary.BigEndian.Uint16(frame[12:]) != 0x0800 || !bytes.Equal(frame[14:14+len(raw)], raw) {
				t.Error("invalid return frame or Ethernet destination")
				return ErrInvalidPacket
			}
			return inject(frame[14 : 14+len(raw)])
		})
	}
	config := strings.Replace(fixtureConfig, "192.168.1.11/32", tvIP.String()+"/32", 1)
	f := newWiredFixture(t, create, config, ingress)
	printerConn := f.dial(t, "udp", printerIP.String(), "203.0.113.8", 443)
	if _, err := printerConn.Write([]byte("normal router traffic")); err != nil {
		t.Fatal(err)
	}
	select {
	case ok := <-bypassed:
		if !ok || len(f.Snapshot().Connections) != 0 {
			t.Fatal("unmanaged client reached the proxy")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("missing unmanaged test datagram")
	}

	dnsConn := f.dial(t, "udp", tvIP.String(), managed.DNS()[0].String(), 53)
	query := new(dns.Msg).SetQuestion("printer.home.test.", dns.TypeA)
	question, err := query.Pack()
	if err != nil {
		t.Fatal(err)
	}
	if _, err = dnsConn.Write(question); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 2048)
	n, err := dnsConn.Read(reply)
	var answer dns.Msg
	if err != nil || answer.Unpack(reply[:n]) != nil || !answer.Response || answer.Id != query.Id ||
		len(answer.Answer) != 1 || !strings.HasSuffix(answer.Answer[0].String(), "192.168.1.100") {
		t.Fatalf("incorrect DNS answer through Ethernet gateway: %v", err)
	}
	conn := f.dial(t, "tcp", tvIP.String(), "198.51.100.42", 443)
	echo(t, conn, []byte("before pause"))
	clock.Add(int64(5 * time.Minute))
	cfg.DHCP = false
	if _, err := server.Configure(cfg, current()); err != nil {
		t.Fatal(err)
	}
	if st := server.Status(current()); st.DHCPReady || !st.VMReady || len(server.State().Leases) != 2 {
		t.Fatal("pausing DHCP invalidated the gateway or active leases")
	}
	renew, err := dhcp.NewRenewFromAck(managed)
	if err != nil {
		t.Fatal(err)
	}
	if res := server.Handle(householdDHCPFrame(t, cfg, renew), current()); res.Dirty || len(res.IP)+len(res.Frames) != 0 {
		t.Fatal("paused DHCP responded to renewal")
	}
	echo(t, conn, []byte("after pause"))
	udp := f.dial(t, "udp", tvIP.String(), "198.51.100.42", 443)
	echo(t, udp, []byte("new UDP path"))
	s := f.Snapshot()
	if len(s.Connections) != 2 || len(s.Devices) != 1 || s.Devices[0].Source != tvIP.String() ||
		s.TCPConnections != 1 || s.UDPConnections != 1 {
		t.Fatalf("unexpected managed activity: %+v", s)
	}
	for _, c := range s.Connections {
		if c.Source != tvIP.String() || c.Outbound != "beta" {
			t.Fatal("lease did not select the per-device route")
		}
	}
}
