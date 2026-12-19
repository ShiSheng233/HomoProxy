package lan_test

import (
	"net/netip"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/lan"
	"github.com/google/gopacket/layers"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
)

// A proxy selection or an unrelated device edit also calls Configure. Neither
// should disrupt a client joining the Wi-Fi while the UI applies that edit.
func TestRefreshPreservesUnchangedDHCPExchange(t *testing.T) {
	for _, stage := range []string{"probing", "offered"} {
		t.Run(stage, func(t *testing.T) {
			c := config()
			s, now := ready(t, c, lan.State{})
			discover := hello(t, printer)
			pending := s.Handle(clientFrame(t, discover), now)
			var offer *dhcp.DHCPv4
			if stage == "offered" {
				offer = pollOffer(t, s, &now, pending, printer)
			}
			c.Policies[other] = lan.Policy{Managed: true}
			result, err := s.Configure(c, now)
			requireOK(t, err)
			if offer == nil {
				offer = pollOffer(t, s, &now, result, printer)
			}
			if offer.TransactionID != discover.TransactionID {
				t.Fatal("profile refresh replaced the original transaction")
			}
			// A second arrival cannot be offered the first device's address.
			second := pollOffer(t, s, &now, s.Handle(clientFrame(t, hello(t, other)), now), other)
			if second.YourIPAddr.Equal(offer.YourIPAddr) {
				t.Fatal("pending address was offered twice")
			}
			req, err := dhcp.NewRequestFromOffer(offer)
			requireOK(t, err)
			r := s.Handle(clientFrame(t, req), now)
			ack := serverReply(t, r, dhcp.MessageTypeAck, printer)
			if !r.Dirty || !ack.YourIPAddr.Equal(offer.YourIPAddr) ||
				!ack.Router()[0].Equal(c.Router.AsSlice()) || !ack.DNS()[0].Equal(c.DNS.AsSlice()) {
				t.Fatal("direct client lost its lease or received the proxy gateway")
			}
		})
	}
}

func TestRefreshRevokesObsoleteOffers(t *testing.T) {
	for _, change := range []string{"reservation", "exclusion", "pause", "competitor"} {
		t.Run(change, func(t *testing.T) {
			c := config()
			s, now := ready(t, c, lan.State{})
			offer := pollOffer(t, s, &now, s.Handle(clientFrame(t, hello(t, printer)), now), printer)
			req, err := dhcp.NewRequestFromOffer(offer)
			requireOK(t, err)
			addr := netip.AddrFrom4([4]byte(offer.YourIPAddr.To4()))
			switch change {
			case "reservation":
				c.Policies[other] = lan.Policy{Fixed: addr}
			case "exclusion":
				c.Excluded = []netip.Addr{addr}
			case "pause":
				c.DHCP = false
			case "competitor":
				noOutput(t, s.Handle(competing(t, c.Router, dhcp.MessageTypeOffer), now))
			}
			_, err = s.Configure(c, now)
			requireOK(t, err)
			if !c.DHCP || change == "competitor" {
				noOutput(t, s.Handle(clientFrame(t, req), now))
				c.DHCP = false
				_, err = s.Configure(c, now)
				requireOK(t, err)
				c.DHCP = true
				_, err = s.Configure(c, now)
				requireOK(t, err)
				for range 5 {
					now = now.Add(time.Second)
					s.Tick(now)
				}
			}
			serverReply(t, s.Handle(clientFrame(t, req), now), dhcp.MessageTypeNak, printer)
			if len(s.State().Leases) != 0 {
				t.Fatal("obsolete offer turned into a lease")
			}
		})
	}
}

func TestRestoreCannotStealAnotherClientsActiveLease(t *testing.T) {
	c := config()
	s, now := ready(t, c, lan.State{})
	ack, _ := dora(t, s, &now, hello(t, printer))
	addr := netip.AddrFrom4([4]byte(ack.YourIPAddr.To4()))
	c.Policies[other] = lan.Policy{Fixed: addr}
	if _, err := s.Configure(c, now); err == nil {
		t.Fatal("live reservation collision accepted")
	}
	if _, err := lan.New(c, s.State()); err == nil {
		t.Fatal("restarting silently accepted the same collision")
	}
	delete(c.Policies, other)
	c.Policies[printer] = lan.Policy{Fixed: addr}
	restored, err := lan.New(c, s.State())
	requireOK(t, err)
	if len(restored.State().Leases) != 1 {
		t.Fatal("matching reservation invalidated a current lease")
	}
}

func TestLiveIPv6ConflictWithdrawsOnlyFromAnOwnedAddress(t *testing.T) {
	for _, target := range []netip.Addr{vmLL, vmDNS} {
		t.Run(target.String(), func(t *testing.T) {
			c := config()
			s, now := ready(t, c, lan.State{})
			checkRA(t, s.Handle(rs(t, tv, tvLL), now), tv, tvLL, false)
			conflict := ndp(t, other, multicast(allNodes), ip("fe80::33"), allNodes, 136,
				&layers.ICMPv6NeighborAdvertisement{TargetAddress: target.AsSlice(),
					Flags: 0x20, Options: layers.ICMPv6Options{{Type: 2, Data: other[:]}}})
			r := s.Handle(conflict, now)
			if target == vmDNS {
				checkRA(t, r, tv, tvLL, true)
			} else {
				noOutput(t, r)
			}
			st := s.Status(now)
			if st.IPv6Ready || st.IPv6Conflict != other || !st.DHCPReady || !st.VMReady {
				t.Fatalf("wrong conflict scope: %+v", st)
			}
			noOutput(t, s.Tick(now.Add(26*time.Second)))
			c.IPv6 = false
			r, err := s.Configure(c, now.Add(27*time.Second))
			requireOK(t, err)
			noOutput(t, r)
			noOutput(t, s.Shutdown(now.Add(28*time.Second)))
		})
	}
}
