package control

import (
	"encoding/binary"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
	"google.golang.org/grpc/codes"
)

// All calls travel over bufconn to a controller with an in-memory link,
// fake proxy and temporary state directory. No host interface is queried.
func TestRPCOfflineIntentSurvivesReconnectAndRestart(t *testing.T) {
	for _, tc := range []struct {
		name       string
		action     pb.Action_Operation
		restart    bool
		beforeScan bool
	}{
		{"disconnect-stop-reconnect", pb.Action_STOP, false, false},
		{"disconnect-stop-restart", pb.Action_STOP, true, false},
		{"disconnect-pause-reconnect", pb.Action_PAUSE_DHCP, false, false},
		{"disconnect-pause-restart", pb.Action_PAUSE_DHCP, true, false},
		{"unplug-before-pause", pb.Action_PAUSE_DHCP, false, true},
		{"unplug-before-stop", pb.Action_STOP, true, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := rpcNewFixture(t)
			if state := f.inspect(); state.DesiredRunning || state.Running {
				t.Fatal("new installations must not implicitly start")
			}
			healthy := f.dhcp()
			if !healthy.Running || !healthy.DesiredRunning {
				t.Fatal("missing running intent")
			}
			lab, storage := f.lab, f.service.store
			port := lab.port.Swap(nil)
			if !tc.beforeScan {
				f.service.maintain()
				lost := f.inspect()
				if lost.Running || lost.Ready || lost.DhcpReady || !lost.DesiredRunning ||
					!lost.DhcpEnabled || lost.Revision != healthy.Revision {
					t.Fatal("temporary link loss must keep intent distinct from actual service state")
				}
				_, err := f.client.SetState(f.ctx, &pb.Action{
					Operation: pb.Action_ENABLE_DHCP, Revision: lost.Revision, Confirmed: true,
				})
				rpcRequireCode(t, err, codes.FailedPrecondition)
				_, err = f.client.SetState(f.ctx, &pb.Action{Operation: tc.action, Revision: lost.Revision - 1})
				rpcRequireCode(t, err, codes.Aborted)
			}
			wantGateway := tc.action == pb.Action_PAUSE_DHCP
			updated := f.action(healthy.Revision, tc.action, false)
			if updated.DesiredRunning != wantGateway || updated.Running || updated.DhcpEnabled ||
				updated.DhcpReady || updated.Revision != healthy.Revision+1 {
				t.Fatal("incorrect intent after offline cancellation")
			}
			if _, err := os.Stat(filepath.Join(storage.Dir, "dhcp-armed")); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("offline cancellation did not revoke the DHCP permit")
			}
			state, change, err := storage.loadProfile()
			if err != nil || state.Enabled != wantGateway || state.DHCP || change.Revision != updated.Revision {
				t.Fatal("offline cancellation was not durable")
			}
			if tc.restart {
				f.stop()
				f = rpcServe(t, storage, lab)
				f.service.maintain()
				if s := f.inspect(); s.DesiredRunning != wantGateway || s.Running || s.DhcpEnabled {
					t.Fatal("process restart discarded the offline cancellation")
				}
			}
			lab.port.Store(port)
			recovered := f.tick(12) // beyond the reconnect and duplicate-address checks
			if recovered.DesiredRunning != wantGateway || recovered.Running != wantGateway ||
				recovered.Ready != wantGateway || recovered.Traffic.GetRunning() != wantGateway ||
				recovered.DhcpEnabled || recovered.DhcpReady || recovered.Revision != updated.Revision {
				t.Fatal("reconnection did not honor the last explicit operator intent")
			}
			if !wantGateway && lab.opens.Load() != 1 {
				t.Fatal("cancelled gateway attempted to reopen the physical port")
			}
		})
	}
}

func TestRPCOfflinePauseRevokesPermitEvenIfStateWriteFails(t *testing.T) {
	f := rpcNewFixture(t)
	healthy := f.dhcp()
	f.lab.port.Store(nil)
	f.service.maintain()
	rpcBlockStateFile(t, f.service.store, func() {
		_, err := f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_PAUSE_DHCP, Revision: healthy.Revision})
		rpcRequireCode(t, err, codes.Internal)
	})
	// Model a crash before Close can repair the stale state file.
	recovered, err := newServer(f.service.store, rpcNetwork().platform(), f.service.auth)
	if err != nil || recovered.state.DHCP {
		t.Fatal("old state resurrected DHCP after a failed offline pause")
	}
}

func TestRPCFirstProxyFailureKeepsDirectDHCP(t *testing.T) {
	f := rpcNewFixture(t)
	l := sessNewLink()
	f.service.mu.Lock()
	f.service.platform.open = func(string) (link, error) { return l, nil }
	f.service.mu.Unlock()
	f.lab.rejectStart.Store(true) // validation succeeds; the first actual start fails
	draft := rpcDraft()
	draft.Config.Dns = "192.168.70.17" // independent resolver, distinct from the router
	initial := f.apply(draft)
	f.action(initial.Revision, pb.Action_START, false)
	failed := f.tick(4)
	if !failed.DesiredRunning || !failed.Running || !failed.Ready || failed.Traffic.GetRunning() ||
		!strings.Contains(failed.Fault, "代理") || strings.Contains(failed.Fault, rpcSecret) {
		t.Fatal("first worker startup failure was hidden or leaked a private error")
	}
	f.action(failed.Revision, pb.Action_ENABLE_DHCP, true)
	dhcpOnly := f.tick(2)
	if !dhcpOnly.DhcpReady || dhcpOnly.Traffic.GetRunning() || !strings.Contains(dhcpOnly.Fault, "代理") {
		t.Fatal("enabling DHCP suppressed the proxy fault or disabled independent address service")
	}
	client := lan.MAC{2, 0, 0, 0, 0, 0x7a} // not present in the managed list
	broadcast := lan.MAC{255, 255, 255, 255, 255, 255}
	f.service.mu.Lock()
	active := f.service.live
	f.service.mu.Unlock()
	exchange := func(q *dhcp.DHCPv4, want dhcp.MessageType) *dhcp.DHCPv4 {
		t.Helper()
		l.reset()
		source := netip.AddrFrom4([4]byte(q.ClientIPAddr.To4()))
		dst, destMAC := netip.MustParseAddr("255.255.255.255"), broadcast
		if !source.IsUnspecified() {
			dst, destMAC = netip.MustParseAddr(draft.Config.Vm), sessVM
		}
		if !active.handle(sessFrame(t, client, destMAC, source, dst, 68, 67, false, q.ToBytes())) {
			t.Fatal("worker failure stopped the DHCP reader")
		}
		if want == dhcp.MessageTypeOffer {
			f.tick(2) // complete both ARP probes before the offer
		}
		l.mu.Lock()
		defer l.mu.Unlock()
		for _, packet := range l.frames {
			if len(packet) < 42 || binary.BigEndian.Uint16(packet[12:]) != 0x0800 ||
				packet[23] != 17 || binary.BigEndian.Uint16(packet[34:]) != 67 {
				continue
			}
			msg, err := dhcp.FromBytes(packet[42:])
			if err != nil || msg.MessageType() != want || msg.TransactionID != q.TransactionID ||
				lan.MAC(msg.ClientHWAddr) != client || len(msg.Router()) != 1 || len(msg.DNS()) != 1 ||
				!msg.Router()[0].Equal(netip.MustParseAddr(draft.Config.Router).AsSlice()) ||
				!msg.DNS()[0].Equal(netip.MustParseAddr(draft.Config.Dns).AsSlice()) {
				t.Fatal("unmanaged client did not receive the independent router and DNS")
			}
			return msg
		}
		t.Fatalf("missing DHCP response %v", want)
		return nil
	}
	discover, err := dhcp.NewDiscovery(client[:])
	if err != nil {
		t.Fatal(err)
	}
	offer := exchange(discover, dhcp.MessageTypeOffer)
	request, err := dhcp.NewRequestFromOffer(offer, dhcp.WithOptionCopied(discover, dhcp.OptionClientIdentifier))
	if err != nil {
		t.Fatal(err)
	}
	ack := exchange(request, dhcp.MessageTypeAck)
	renew, err := dhcp.NewRenewFromAck(ack)
	if err != nil {
		t.Fatal(err)
	}
	renewed := exchange(renew, dhcp.MessageTypeAck)
	if !renewed.YourIPAddr.Equal(ack.YourIPAddr) {
		t.Fatal("direct client's lease changed during proxy outage")
	}
	leases, err := f.service.store.loadLeases(leaseKey(draft.Config), f.lab.now())
	if err != nil || len(leases.Leases) != 1 || leases.Leases[0].Managed || leases.Leases[0].MAC != client {
		t.Fatal("direct lease not durably recorded")
	}
	f.lab.rejectStart.Store(false)
	if s := f.tick(5); !s.DhcpReady || !s.Traffic.GetRunning() || s.Fault != "" || !s.DesiredRunning {
		t.Fatal("worker retry failed or interrupted DHCP")
	}
}
