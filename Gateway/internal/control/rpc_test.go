package control

import (
	"context"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
)

func rpcRequireCode(t *testing.T, err error, code codes.Code) {
	t.Helper()
	if status.Code(err) != code {
		t.Fatalf("expected %v, received %v", code, status.Code(err))
	}
	if err != nil && strings.Contains(err.Error(), rpcSecret) {
		t.Fatal("private profile text leaked into RPC error")
	}
}

func TestRPCGatewayLifecycle(t *testing.T) {
	f := rpcNewFixture(t)
	initial := f.inspect()
	if initial.Revision != 0 || initial.Config != nil || initial.Running || len(initial.Ports) != 1 ||
		initial.Ports[0].Name != "en8" || !initial.Ports[0].Up {
		t.Fatal("unexpected empty service state or port list")
	}
	_, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	_, err = f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_START})
	rpcRequireCode(t, err, codes.FailedPrecondition)

	draft := rpcDraft()
	s := f.apply(draft)
	if s.Revision != 1 || s.Running || s.DhcpEnabled || !proto.Equal(s.Config, draft.Config) ||
		f.lab.checks.Load() != 1 || f.lab.workers.Load() != 0 || f.lab.opens.Load() != 0 {
		t.Fatal("applying must validate the shared profile without starting a gateway")
	}
	if strings.Contains(s.String(), rpcSecret) {
		t.Fatal("profile appeared in public status or event history")
	}
	_, err = f.client.Apply(f.ctx, draft)
	rpcRequireCode(t, err, codes.Aborted)
	_, err = f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_START, Revision: 0})
	rpcRequireCode(t, err, codes.Aborted)
	draft.Revision = s.Revision
	if again := f.apply(draft); again.Revision != 1 || f.lab.checks.Load() != 1 {
		t.Fatal("identical apply should not consume another revision or repeat validation")
	}
	local, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || local.Revision != 1 || local.Lan != "192.168.70.0/23" ||
		!strings.Contains(local.Config, "172.19.0.1/30") || strings.Contains(local.Config, rpcSecret) || len(local.Ticket) != 32 {
		t.Fatal("authorized local profile did not contain its isolated tunnel configuration")
	}
	_, err = f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_ENABLE_DHCP, Confirmed: true, Revision: 1})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	s = f.action(1, pb.Action_START, false)
	if s.Revision != 2 || !s.Running || s.Ready || s.DhcpEnabled || s.VmMac != "02:00:00:00:00:aa" {
		t.Fatal("startup must probe the VM address before enabling services")
	}
	_, err = f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_ENABLE_DHCP, Confirmed: true, Revision: 2})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	s = f.tick(4)
	if !s.Ready || !s.Ipv6Ready || s.Dns6 == "" || !s.Traffic.GetRunning() ||
		s.Traffic.GetUploadBytes() != 1234 || f.lab.link.Load().frames.Load() < 4 {
		t.Fatalf("gateway probe or worker snapshot missing: %s", s.Fault)
	}
	_, err = f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_ENABLE_DHCP, Revision: 2})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	if s = f.inspect(); s.DhcpEnabled || s.Revision != 2 {
		t.Fatal("unconfirmed DHCP request mutated the service")
	}
	s = f.action(2, pb.Action_ENABLE_DHCP, true)
	if !s.DhcpEnabled || s.DhcpReady || s.Revision != 3 {
		t.Fatal("DHCP must check for competing servers after confirmation")
	}
	if s = f.tick(2); !s.DhcpReady {
		t.Fatal("DHCP did not finish the competing-server probe")
	}
	s = f.action(3, pb.Action_PAUSE_DHCP, false)
	if s.DhcpEnabled || s.DhcpReady || !s.Running || !s.Ready || !s.Traffic.GetRunning() {
		t.Fatal("pausing DHCP also stopped forwarding or kept allocating")
	}
	s = f.action(s.Revision, pb.Action_STOP, false)
	if s.Revision != 5 || s.Running || s.DhcpEnabled || f.lab.workers.Load() != 0 {
		t.Fatal("stop left a running link or worker")
	}
	select {
	case <-f.lab.link.Load().closed:
	default:
		t.Fatal("blocked link reader was not interrupted")
	}
	s = f.action(s.Revision, pb.Action_START, false)
	if !s.Running || s.Ready || s.DhcpEnabled || f.lab.opens.Load() != 2 {
		t.Fatal("a manual restart reused the old probe result or DHCP authorization")
	}
	f.action(s.Revision, pb.Action_STOP, false)
	f.service.Close()
	_, err = f.client.Inspect(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.Unavailable)
}

func TestRPCOwnerAndWatchRevocation(t *testing.T) {
	f := rpcNewFixture(t)
	f.lab.denied.Store(true)
	_, err := f.client.Apply(f.ctx, rpcDraft())
	rpcRequireCode(t, err, codes.PermissionDenied)
	f.lab.denied.Store(false)
	f.lab.uid.Store(0)
	_, err = f.client.Inspect(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.PermissionDenied)
	f.lab.uid.Store(rpcOwner)
	current := f.apply(rpcDraft())
	ctx, cancel := context.WithCancel(f.ctx)
	defer cancel()
	stream, err := f.client.Watch(ctx, &pb.Empty{})
	if err != nil {
		t.Fatal(err)
	}
	first, err := stream.Recv()
	if err != nil || !proto.Equal(first, current) {
		t.Fatal("watch did not deliver the initial authorized snapshot")
	}
	// Simulate fast user switching on an already authenticated stream.
	f.lab.uid.Store(rpcOwner + 1)
	_, err = f.client.Inspect(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.PermissionDenied)
	_, err = f.client.LocalProfile(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.PermissionDenied)
	_, err = f.client.SetState(f.ctx, &pb.Action{Revision: 1, Operation: pb.Action_START})
	rpcRequireCode(t, err, codes.PermissionDenied)
	draft := rpcDraft()
	draft.Revision = 1
	draft.Config.LeaseHours++
	_, err = f.client.Apply(f.ctx, draft)
	rpcRequireCode(t, err, codes.PermissionDenied)
	untrusted, err := f.client.Watch(f.ctx, &pb.Empty{})
	if err == nil {
		_, err = untrusted.Recv()
	}
	rpcRequireCode(t, err, codes.PermissionDenied)
	_, err = stream.Recv()
	rpcRequireCode(t, err, codes.PermissionDenied)
	f.lab.uid.Store(rpcOwner)
	if after := f.inspect(); !proto.Equal(after, current) || f.lab.opens.Load() != 0 || f.lab.checks.Load() != 1 {
		t.Fatal("unauthorized calls changed state, opened a port or invoked the verifier")
	}
}

func TestRPCRestartRestoresOnlyTheOriginalNetwork(t *testing.T) {
	storage := Storage{Dir: t.TempDir()}
	lab := rpcNetwork()
	expiry := lab.now().Add(time.Hour)
	key := leaseKey(rpcDraft().Config)
	if err := storage.write(key, lan.State{Leases: []lan.Lease{
		{MAC: lan.MAC{2, 0, 0, 0, 0, 0x11}, IP: netip.MustParseAddr("192.168.70.75"),
			Hostname: "TV", Managed: true, LastSeen: lab.now(), Expires: expiry},
		{MAC: lan.MAC{2, 0, 0, 0, 0, 0x12}, IP: netip.MustParseAddr("192.168.70.76"),
			Hostname: "expired", Expires: lab.now().Add(-time.Second)},
	}}); err != nil {
		t.Fatal(err)
	}
	f := rpcServe(t, storage, lab)
	before := f.dhcp()
	if len(before.Devices) != 1 || before.Devices[0].Expires != expiry.Unix() || !before.Devices[0].Granted {
		t.Fatal("active lease not restored or expired lease survived")
	}
	f.stop()
	stored, change, err := storage.loadProfile()
	if err != nil || stored.Owner != rpcOwner || !stored.Enabled || !stored.DHCP || stored.Unclean ||
		change.Revision != before.Revision || change.SingBox != rpcPolicy || !proto.Equal(before.Config, change.Config) {
		t.Fatal("clean shutdown lost owner, settings, enabled state or DHCP intent")
	}
	for _, name := range []string{"state", key, "dhcp-armed"} {
		info, err := os.Stat(filepath.Join(storage.Dir, name))
		if err != nil || info.Mode().Perm()&0077 != 0 || !info.Mode().IsRegular() {
			t.Fatal("state was not persisted as a private file")
		}
	}
	original := lab.port.Load()
	moved := *original
	moved.IPv4 = []string{"192.168.90.10/24"}
	lab.port.Store(&moved)
	resumed := rpcServe(t, storage, lab)
	resumed.service.maintain()
	if s := resumed.inspect(); s.Running || s.DhcpReady || s.Fault == "" || lab.opens.Load() != 1 {
		t.Fatal("service started on a different subnet")
	}
	_, err = resumed.client.LocalProfile(resumed.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	lab.port.Store(original)
	if s := resumed.tick(4); s.Running || lab.opens.Load() != 1 {
		t.Fatal("ignored retry delay")
	}
	if s := resumed.tick(1); !s.Running || s.Ready || s.DhcpReady || !s.DhcpEnabled {
		t.Fatal("automatic restart did not re-probe the restored link")
	}
	s := resumed.tick(4)
	if !s.Ready || !s.DhcpReady || s.Revision != before.Revision || s.Fault != "" || len(s.Devices) != 1 ||
		s.Devices[0].Ipv4 != "192.168.70.75" || s.Devices[0].Expires != expiry.Unix() {
		t.Fatal("configuration or active lease was lost after restart")
	}
	lab.uid.Store(rpcOwner + 7)
	_, err = resumed.client.Inspect(resumed.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.PermissionDenied)
	lab.uid.Store(rpcOwner)
	resumed.action(s.Revision, pb.Action_STOP, false)
	resumed.stop()
	stopped := rpcServe(t, storage, lab)
	stopped.service.maintain()
	if s := stopped.tick(10); s.Running || s.DhcpEnabled || s.DhcpReady || lab.opens.Load() != 2 {
		t.Fatal("explicit stop was forgotten after restart")
	}
}

func TestRPCLinkAndWorkerFailuresRecoverIndependently(t *testing.T) {
	f := rpcNewFixture(t)
	initial := f.dhcp()
	previous := f.lab.current.Load()
	f.lab.rejectStart.Store(true)
	previous.Close() // a worker crash must not stop the independent DHCP clock
	s := f.tick(1)
	if !s.Running || !s.DhcpReady || s.Traffic.GetRunning() || s.Fault == "" || strings.Contains(s.Fault, rpcSecret) {
		t.Fatal("worker crash was hidden, leaked its error or disabled DHCP")
	}
	s = f.action(s.Revision, pb.Action_PAUSE_DHCP, false)
	if s.DhcpEnabled || s.DhcpReady || !s.Running {
		t.Fatal("unable to pause address allocation without a worker")
	}
	s = f.action(s.Revision, pb.Action_ENABLE_DHCP, true)
	if !s.DhcpEnabled || s.DhcpReady {
		t.Fatal("DHCP restart skipped the competing-server check")
	}
	f.lab.rejectStart.Store(false)
	s = f.tick(4)
	if !s.DhcpReady || !s.Traffic.GetRunning() || f.lab.current.Load() == previous ||
		f.lab.opens.Load() != 1 || s.Fault != "" || s.Revision != initial.Revision+2 {
		t.Fatal("worker recovery did not preserve the active LAN session")
	}
	oldLink := f.lab.link.Load()
	original := f.lab.port.Swap(nil)
	// Exactly one scan starts the retry timer, regardless of cache age.
	f.lab.unix.Add(9)
	f.service.maintain()
	s = f.inspect()
	if s.Running || s.DhcpReady || s.Fault == "" || f.lab.workers.Load() != 0 {
		t.Fatal("missing port did not shut down the active session")
	}
	select {
	case <-oldLink.closed:
	default:
		t.Fatal("missing port retained a blocked reader")
	}
	f.lab.port.Store(original)
	if s = f.tick(3); s.Running || f.lab.opens.Load() != 1 {
		t.Fatal("reconnected before retry deadline")
	}
	if s = f.tick(1); !s.Running || s.Ready || s.DhcpReady || f.lab.link.Load() == oldLink {
		t.Fatal("link recovery should create a fresh, probing session")
	}
	if s = f.tick(4); !s.Ready || !s.DhcpReady || s.Fault != "" || !s.Traffic.GetRunning() {
		t.Fatal("service did not recover automatically")
	}
}

func TestRPCFailedChangesPreserveActiveConfiguration(t *testing.T) {
	f := rpcNewFixture(t)
	before := f.dhcp()
	first := f.lab.current.Load()
	next := rpcDraft()
	next.Revision = before.Revision
	next.Config.LeaseHours = 4
	next.SingBox = strings.Replace(next.SingBox, `"final":"direct"`, `"final":"alternate"`, 1)
	unchanged := func() {
		t.Helper()
		after := f.inspect()
		if after.Revision != before.Revision || !proto.Equal(before.Config, after.Config) ||
			!after.DhcpReady || !after.Traffic.GetRunning() || strings.Contains(after.String(), rpcSecret) ||
			after.Traffic.GetCurrentNode() != "direct" || f.lab.workers.Load() != 1 {
			t.Fatal("failed apply changed the live configuration or leaked the profile")
		}
		local, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
		if err != nil || strings.Contains(local.Config, "outbounds") || len(local.Ticket) != 32 || local.Revision != before.Revision {
			t.Fatal("failed change affected Mac configuration")
		}
		st, saved, err := f.service.store.loadProfile()
		if err != nil || !st.Enabled || !st.DHCP || saved.Revision != before.Revision ||
			!proto.Equal(saved.Config, before.Config) || saved.SingBox != rpcPolicy {
			t.Fatal("failed apply changed durable settings")
		}
	}
	for _, alter := range []func(*pb.Change){
		func(c *pb.Change) { c.Config.Port = "en9" },
		func(c *pb.Change) { c.Config.Vm = "192.168.70.4" },
		func(c *pb.Change) { c.Config.Excluded = []string{c.Config.Devices[rpcDevice].Fixed} },
		func(c *pb.Change) { c.Config.Devices[rpcDevice].Outbound = "missing" },
		func(c *pb.Change) { c.SingBox = `{"outbounds":[],"route":{"final":"missing"}}` },
	} {
		invalid := proto.CloneOf(next)
		alter(invalid)
		_, err := f.client.Apply(f.ctx, invalid)
		rpcRequireCode(t, err, codes.FailedPrecondition)
		unchanged()
	}
	f.lab.rejectCheck.Store(true)
	_, err := f.client.Apply(f.ctx, next)
	rpcRequireCode(t, err, codes.FailedPrecondition)
	f.lab.rejectCheck.Store(false)
	unchanged()
	f.lab.rejectStart.Store(true)
	_, err = f.client.Apply(f.ctx, next)
	rpcRequireCode(t, err, codes.FailedPrecondition)
	f.lab.rejectStart.Store(false)
	unchanged()
	if !first.running.Load() || f.lab.current.Load() != first {
		t.Fatal("rejected replacement stopped the working proxy")
	}

	// A failed atomic rename occurs after the new settings were accepted by
	// the in-memory worker. The service must restore the old active profile.
	rpcBlockStateFile(t, f.service.store, func() {
		_, err := f.client.Apply(f.ctx, next)
		rpcRequireCode(t, err, codes.Internal)
	})
	unchanged()
	after := f.apply(next)
	if after.Revision != before.Revision+1 || after.Config.LeaseHours != 4 || !after.DhcpReady ||
		after.Traffic.GetCurrentNode() != "alternate" || f.lab.workers.Load() != 1 || !first.running.Load() || f.lab.current.Load() != first {
		t.Fatal("a valid update could not replace the prior profile after rollback")
	}
	local, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || strings.Contains(local.Config, "outbounds") || len(local.Ticket) != 32 || local.Revision != after.Revision {
		t.Fatal("successful change not reflected in the Mac profile")
	}
}

func TestRPCUncleanRestartAndRunCancellation(t *testing.T) {
	first := rpcNewFixture(t)
	initial := first.ready()
	// Save the image that an interruption would leave, then close the first
	// fixture cleanly so no goroutines or simulated links are leaked.
	active, _, err := first.service.store.loadProfile()
	if err != nil || !active.Unclean {
		t.Fatal("missing crash-recovery marker")
	}
	first.stop()
	storage := Storage{Dir: t.TempDir()}
	if err := storage.write("state", active); err != nil {
		t.Fatal(err)
	}
	f := rpcServe(t, storage, rpcNetwork())
	pre := f.inspect()
	if len(pre.Events) == 0 || pre.Events[0].Level != "warning" || !strings.Contains(pre.Events[0].Message, "意外中断") {
		t.Fatal("lost unexpected shutdown diagnostic")
	}
	run, cancel := context.WithCancel(f.ctx)
	defer cancel()
	finished := make(chan struct{})
	go func() { defer close(finished); f.service.Run(run) }()
	watch, err := f.client.Watch(f.ctx, &pb.Empty{})
	if err != nil {
		t.Fatal(err)
	}
	for {
		s, err := watch.Recv()
		if err != nil {
			t.Fatal(err)
		}
		if s.Running {
			if s.Revision != initial.Revision || s.DhcpEnabled || s.DhcpReady {
				t.Fatal("recovery changed revision or enabled an unapproved DHCP service")
			}
			break
		}
	}
	cancel()
	select {
	case <-finished:
	case <-time.After(2 * time.Second):
		t.Fatal("service did not stop on cancellation")
	}
	saved, _, err := storage.loadProfile()
	if err != nil || saved.Unclean || !saved.Enabled || saved.DHCP || f.lab.workers.Load() != 0 {
		t.Fatal("orderly process exit did not release the link or preserve operator intent")
	}
	_, err = f.client.Inspect(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.Unavailable)
}

// Block only the final state-file rename inside this fixture's temporary
// directory. This remains effective regardless of the test user's privileges.
func rpcBlockStateFile(t *testing.T, storage Storage, run func()) {
	t.Helper()
	path := filepath.Join(storage.Dir, "state")
	previous := path + ".before"
	if err := os.Rename(path, previous); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if err := os.Remove(path); err != nil {
			t.Error(err)
		}
		if err := os.Rename(previous, path); err != nil {
			t.Error(err)
		}
	}()
	run()
}

func TestRPCDHCPDurabilityFailure(t *testing.T) {
	f := rpcNewFixture(t)
	initial := f.ready()
	rpcBlockStateFile(t, f.service.store, func() {
		_, err := f.client.SetState(f.ctx, &pb.Action{
			Operation: pb.Action_ENABLE_DHCP, Revision: initial.Revision, Confirmed: true,
		})
		rpcRequireCode(t, err, codes.Internal)
	})
	if s := f.tick(2); !s.Running || s.DhcpEnabled || s.DhcpReady || s.Revision != initial.Revision {
		t.Fatal("DHCP enabled without durable intent")
	}
	s := f.action(initial.Revision, pb.Action_ENABLE_DHCP, true)
	if !f.tick(2).DhcpReady {
		t.Fatal("allocation failed after storage recovery")
	}
	rpcBlockStateFile(t, f.service.store, func() {
		_, err := f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_PAUSE_DHCP, Revision: s.Revision})
		rpcRequireCode(t, err, codes.Internal)
	})
	s = f.inspect()
	if s.Running || s.DhcpReady || s.DhcpEnabled || s.Fault == "" || f.lab.workers.Load() != 0 {
		t.Fatal("pause failure must stop allocating and show the storage fault")
	}
	// Simulate a crash here, before Close has any chance to repair the
	// state file. The stale settings still say DHCP is enabled, but the
	// independently revoked permit must prevent another responder.
	var stale serviceState
	if err := f.service.store.read("state", &stale); err != nil || !stale.DHCP {
		t.Fatal("test did not reproduce stale enabled intent")
	}
	restarted, err := newServer(f.service.store, rpcNetwork().platform(), f.service.auth)
	if err != nil {
		t.Fatal(err)
	}
	if restarted.state.DHCP {
		t.Fatal("crash immediately after a failed pause resurrected DHCP from stale settings")
	}
}

func TestRPCRestartRequiresMatchingDHCPPermit(t *testing.T) {
	f := rpcNewFixture(t)
	f.dhcp()
	f.stop()
	store := f.service.store
	st, change, err := store.loadProfile()
	if err != nil || !st.DHCP {
		t.Fatal("missing permit for an explicitly authorized service")
	}
	moved := proto.CloneOf(change)
	moved.Config.Vm = "192.168.70.8"
	for _, permit := range []string{permitKey(change, st.Owner+1), permitKey(moved, st.Owner), ""} {
		if err := store.write("dhcp-armed", permit); err != nil {
			t.Fatal(err)
		}
		restarted, err := newServer(store, rpcNetwork().platform(), f.service.auth)
		if err != nil || restarted.state.DHCP || !restarted.state.Enabled {
			t.Fatal("a stale or mismatched permit enabled DHCP or stopped the independent gateway")
		}
	}
}

func TestRPCConcurrentChangesUseOneRevision(t *testing.T) {
	f := rpcNewFixture(t)
	initial := f.ready()
	for round := range 5 {
		before := f.inspect()
		const writers = 12
		type outcome struct {
			state *pb.Status
			err   error
		}
		start := make(chan struct{})
		results := make(chan outcome, writers)
		var wg sync.WaitGroup
		for i := range writers {
			wg.Go(func() {
				<-start
				var r outcome
				if i%3 == 0 {
					update := rpcDraft()
					update.Revision = before.Revision
					update.Config.LeaseHours = int32(40 + i + 12*round)
					r.state, r.err = f.client.Apply(f.ctx, update)
				} else {
					op := pb.Action_PAUSE_DHCP
					if i%3 == 1 {
						op = pb.Action_ENABLE_DHCP
					}
					r.state, r.err = f.client.SetState(f.ctx, &pb.Action{
						Revision: before.Revision, Operation: op, Confirmed: op == pb.Action_ENABLE_DHCP,
					})
				}
				results <- r
			})
		}
		close(start)
		for range 4 {
			state := f.inspect()
			if state.Revision < before.Revision || state.Revision > before.Revision+1 {
				t.Fatal("concurrent observer saw an impossible version")
			}
		}
		wg.Wait()
		close(results)
		var winner *pb.Status
		for r := range results {
			if r.err != nil {
				rpcRequireCode(t, r.err, codes.Aborted)
				continue
			}
			if winner != nil {
				t.Fatal("multiple changes committed against the same revision")
			}
			winner = r.state
		}
		after := f.inspect()
		if winner == nil || after.Revision != initial.Revision+int64(round)+1 ||
			!proto.Equal(winner.Config, after.Config) || winner.DhcpEnabled != after.DhcpEnabled ||
			!after.Running || !after.Traffic.GetRunning() {
			t.Fatal("committed revision differs from the only successful response")
		}
		stored, change, err := f.service.store.loadProfile()
		if err != nil || change.Revision != after.Revision || stored.DHCP != after.DhcpEnabled ||
			!proto.Equal(change.Config, after.Config) {
			t.Fatal("committed revision was not persisted atomically")
		}
	}
}
