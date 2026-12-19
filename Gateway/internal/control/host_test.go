package control

import (
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
	"google.golang.org/grpc/codes"
	"google.golang.org/protobuf/proto"
)

// Inventory is supplied only by the in-memory platform. No host lookup.
const physicalMAC = "02:aa:00:00:00:ef"

func hostFixture(t *testing.T) (*rpcFixture, vmbridge.Interface) {
	t.Helper()
	lab := rpcNetwork()
	port := *lab.port.Load()
	port.MAC = strings.ToUpper(physicalMAC)
	port.IPv4 = []string{"192.168.70.10/23", "192.168.70.88/23"}
	port.IPv6 = []string{
		"2001:db8:42::29/64", "2001:db8:42::20/64", "fd12:3456:8888:9::11/64",
		"fe80::abcd%en8/64", "::/0", "::1/128", "ff02::1/16", "::ffff:192.0.2.1/128", "invalid",
	}
	lab.port.Store(&port)
	return rpcServe(t, Storage{Dir: t.TempDir()}, lab), port
}

func TestRPCPhysicalHostCannotBeAClient(t *testing.T) {
	f, _ := hostFixture(t)
	for _, edit := range []func(*pb.Settings){
		func(c *pb.Settings) { c.Devices[physicalMAC] = &pb.Policy{Managed: true} },
		func(c *pb.Settings) { c.Devices[physicalMAC] = &pb.Policy{Alias: "Mac"} },
		func(c *pb.Settings) {
			c.Rules = []*pb.Rule{{Mac: physicalMAC, Kind: "domain", Value: "test.invalid", Outbound: "direct"}}
		},
		func(c *pb.Settings) { c.Vm = "192.168.70.88" },
		func(c *pb.Settings) { c.Devices[rpcDevice].Fixed = "192.168.70.88" },
		func(c *pb.Settings) { c.Dns = "192.168.70.88" },
		func(c *pb.Settings) { c.Router = "192.168.70.88" },
	} {
		draft := rpcDraft()
		edit(draft.Config)
		_, err := f.client.Apply(f.ctx, draft)
		rpcRequireCode(t, err, codes.FailedPrecondition)
		if !strings.Contains(err.Error(), "本机") && !strings.Contains(err.Error(), "Mac") {
			t.Fatal("host collision requires an actionable message")
		}
	}
	if f.inspect().Revision != 0 || f.lab.opens.Load() != 0 || f.lab.checks.Load() != 0 {
		t.Fatal("an invalid client changed the settings or opened a network")
	}
	before := f.dhcp()
	invalid := rpcDraft()
	invalid.Revision = before.Revision
	invalid.Config.Devices[physicalMAC] = &pb.Policy{Managed: true}
	_, err := f.client.Apply(f.ctx, invalid)
	rpcRequireCode(t, err, codes.FailedPrecondition)
	after := f.inspect()
	if after.Revision != before.Revision || !after.DhcpReady || !after.Traffic.GetRunning() ||
		!proto.Equal(after.Config, before.Config) {
		t.Fatal("rejecting a new self-policy disturbed existing clients")
	}
}

func TestPortInventoryProtectsAllHostAliases(t *testing.T) {
	f, selected := hostFixture(t)
	other := vmbridge.Interface{Name: "en0", Kind: "wifi", MAC: "02:11:22:33:44:55",
		IPv4: []string{"192.168.70.2/23"}, IPv6: []string{"2001:db8:999::88/64"}}
	ports := []vmbridge.Interface{selected, other}
	h := physicalHost(ports)
	if !h.Addresses[netip.MustParseAddr("fe80::abcd")] || !h.Addresses[netip.MustParseAddr("2001:db8:42::29")] ||
		!h.Addresses[netip.MustParseAddr("192.168.70.88")] || h.Addresses[netip.MustParseAddr("192.168.70.0")] {
		t.Fatal("host identity contains a network instead of the assigned addresses")
	}
	for _, snapshot := range [][]vmbridge.Interface{ports, {other, selected}} {
		if _, err := requirePort(rpcDraft().Config, snapshot); err == nil {
			t.Fatal("VM address already belongs to a second Mac interface")
		}
	}
	f.service.mu.Lock()
	f.service.platform.ports = func() ([]vmbridge.Interface, error) { return ports, nil }
	f.service.mu.Unlock()
	_, err := f.client.Apply(f.ctx, rpcDraft())
	rpcRequireCode(t, err, codes.FailedPrecondition)
}

func TestRPCIdentityChangeRechecksAtStartAndWhileRunning(t *testing.T) {
	f, original := hostFixture(t)
	draft := rpcDraft()
	s := f.apply(draft)
	draft.Revision = s.Revision
	moved := original
	moved.MAC = rpcDevice
	f.lab.port.Store(&moved)
	_, err := f.client.Apply(f.ctx, draft) // otherwise an idempotent apply
	rpcRequireCode(t, err, codes.FailedPrecondition)
	_, err = f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_START, Revision: s.Revision})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	if f.lab.opens.Load() != 0 {
		t.Fatal("port change between apply and start was ignored")
	}
	f.lab.port.Store(&original)
	f.action(s.Revision, pb.Action_START, false)
	s = f.tick(4)
	if !s.Ready {
		t.Fatal("valid physical interface did not recover")
	}
	rotated := original
	rotated.IPv6 = []string{"fd12:3456:8888:9::55/64"}
	f.lab.port.Store(&rotated)
	f.service.maintain()
	if current := f.inspect(); !current.Ready || f.lab.opens.Load() != 1 {
		t.Fatal("a privacy address change restarted the entire gateway")
	}
	f.service.mu.Lock()
	current := f.service.live
	f.service.mu.Unlock()
	m := lan.MAC{2, 0, 0, 0, 0, 0x11}
	virtual := lan.MAC(current.link.MAC())
	frame := sessFrame(t, m, virtual, netip.MustParseAddr("fd12:3456:8888:9::55"),
		netip.MustParseAddr("2001:db8:ff::2"), 40000, 443, false, []byte("data"))
	if result := current.lan.Handle(frame, f.lab.now()); len(result.IP) != 0 || len(result.Frames) != 0 {
		t.Fatal("the latest physical IPv6 address was accepted as a client")
	}
	f.lab.port.Store(&moved)
	f.service.maintain()
	if current := f.inspect(); current.Running || current.DhcpReady || current.Fault == "" {
		t.Fatal("a MAC collision did not stop the live session")
	}
	if s := f.tick(8); s.Running || f.lab.opens.Load() != 1 {
		t.Fatal("automatic retries bypassed the physical MAC check")
	}
}

func TestRPCLocalProfileIPv6Exclusions(t *testing.T) {
	f, port := hostFixture(t)
	s := f.apply(rpcDraft())
	want := []string{"2001:db8:42::/64", "fd12:3456:8888:9::/64"}
	local, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || !slices.Equal(local.LanIpv6, want) {
		t.Fatalf("wrong physical prefixes before VM start: %v, %v", local.GetLanIpv6(), err)
	}
	s = f.action(s.Revision, pb.Action_START, false)
	want = append(want, s.Dns6+"/128")
	slices.Sort(want)
	local, err = f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || !slices.Equal(local.LanIpv6, want) {
		t.Fatalf("active VM DNS address missing or broadened: %v, %v", local.GetLanIpv6(), err)
	}
	for _, prefix := range []string{"fdfe:dcba:9876::88/64", "fdfe:dcba:9876::2/128", "2001:db8::1/32", "fc00::1/7"} {
		badPort := port
		badPort.IPv6 = []string{prefix}
		f.lab.port.Store(&badPort)
		_, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
		rpcRequireCode(t, err, codes.FailedPrecondition)
	}
	f.lab.port.Store(&port)
	change := rpcDraft()
	change.Revision, change.Config.Ipv6 = s.Revision, false
	f.apply(change)
	local, err = f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || !slices.Equal(local.LanIpv6, []string{"2001:db8:42::/64", "fd12:3456:8888:9::/64"}) ||
		!strings.Contains(local.Config, "fdfe:dcba:9876::1/126") {
		t.Fatal("turning off client IPv6 must keep the Mac dual stack and remove only the VM DNS exclusion")
	}
}

func TestLocalIPv6Boundaries(t *testing.T) {
	port := vmbridge.Interface{IPv6: []string{"2001:db8::11/48", "fd00::abcd/128", "2001:db8::ff/48"}}
	got, err := localIPv6(port, netip.Addr{})
	if err != nil || !slices.Equal(got, []string{"2001:db8::/48", "fd00::abcd/128"}) {
		t.Fatalf("prefix boundary/deduplication: %v %v", got, err)
	}
	if _, err := localIPv6(port, netip.MustParseAddr("fdfe:dcba:9876::1")); err == nil {
		t.Fatal("VM DNS collides with the local tunnel")
	}
	for i := range 129 {
		port.IPv6 = append(port.IPv6, fmt.Sprintf("2001:db8:%x::1/64", i))
	}
	if _, err := localIPv6(port, netip.Addr{}); err == nil {
		t.Fatal("sent more prefixes than the tunnel provider accepts")
	}
}

func TestPhysicalInputAndStableLinkEpoch(t *testing.T) {
	f, selected := hostFixture(t)
	other := vmbridge.Interface{Name: "en2", Kind: "wifi", MAC: "02:00:00:00:7a:11", Up: true, Running: true,
		IPv4: []string{"10.253.255.2/24"}, IPv6: []string{"2001:db8:fe::2/64"}}
	selected.IPv4 = append(slices.Clone(selected.IPv4), "172.19.0.200/24")
	ports := []vmbridge.Interface{selected, other}
	input := physicalInput("en8", ports)
	if !slices.Contains(input.HostAddresses, netip.MustParseAddr("10.253.255.2")) ||
		!slices.Contains(input.HostAddresses, netip.MustParseAddr("2001:db8:fe::2")) ||
		!slices.Contains(input.HostAddresses, netip.MustParseAddr("fe80::abcd")) {
		t.Fatal("host addresses from physical adapters were lost")
	}
	want := []netip.Prefix{
		netip.MustParsePrefix("192.168.70.0/23"), netip.MustParsePrefix("172.19.0.0/24"),
		netip.MustParsePrefix("2001:db8:42::/64"), netip.MustParsePrefix("fd12:3456:8888:9::/64"),
	}
	slices.SortFunc(want, netip.Prefix.Compare)
	if !slices.Equal(input.LANPrefixes, want) {
		t.Fatalf("included an unrelated route, omitted an alias or failed to deduplicate: %v", input.LANPrefixes)
	}
	epoch := linkEpoch(ports)
	reordered := selected
	reordered.DisplayName = "Renamed port"
	reordered.MAC = strings.ToLower(reordered.MAC)
	reordered.IPv4 = slices.Clone(reordered.IPv4)
	reordered.IPv6 = slices.Clone(reordered.IPv6)
	slices.Reverse(reordered.IPv4)
	slices.Reverse(reordered.IPv6)
	if epoch == "" || epoch != linkEpoch([]vmbridge.Interface{other, reordered}) {
		t.Fatal("inventory order or a display label triggered a spurious reload")
	}
	moved := other
	moved.IPv6 = []string{"2001:db8:fe::2/80"}
	if epoch == linkEpoch([]vmbridge.Interface{selected, moved}) {
		t.Fatal("a physical prefix change was missed")
	}
	f.service.mu.Lock()
	f.service.platform.ports = func() ([]vmbridge.Interface, error) { return ports, nil }
	f.service.mu.Unlock()
	state := f.apply(rpcDraft())
	if state.LinkEpoch != epoch || f.inspect().LinkEpoch != epoch {
		t.Fatal("RPC response lost or changed the physical link identifier")
	}
	local, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	// The first candidate overlaps the selected port's secondary prefix.
	// The second includes another physical port's own address.
	if err != nil || !strings.Contains(local.Config, "192.168.254.1/30") || len(local.LanIpv6) != 2 {
		t.Fatal("Mac tunnel selection did not account for all of the host's addresses")
	}
}

func TestRPCRoutingChangesWithThePhysicalHost(t *testing.T) {
	f, port := hostFixture(t)
	s := f.dhcp()
	if s.LinkEpoch == "" || s.Dns6 == "" {
		t.Fatal("missing active link identity or VM DNS")
	}
	for _, reserved := range []string{"192.168.70.88", "2001:db8:42::20", s.Dns6} {
		draft := rpcDraft()
		draft.Revision = s.Revision
		draft.SingBox = strings.Replace(rpcPolicy, "192.0.2.5", reserved, 1)
		_, err := f.client.Apply(f.ctx, draft)
		rpcRequireCode(t, err, codes.FailedPrecondition)
	}
	if same := f.tick(1); same.LinkEpoch != s.LinkEpoch || !same.Traffic.GetRunning() {
		t.Fatal("unchanged snapshots triggered a restart")
	}

	// A previously remote endpoint is now the Mac itself. Neither engine
	// may connect back to it, even with the same stored profile revision.
	changed := port
	changed.IPv4 = append(slices.Clone(port.IPv4), "192.0.2.5/24")
	f.lab.port.Store(&changed)
	fail := f.tick(1)
	if fail.Revision != s.Revision || fail.LinkEpoch == s.LinkEpoch || !fail.DhcpReady ||
		fail.Traffic.GetRunning() || fail.Fault == "" || f.lab.workers.Load() != 0 {
		t.Fatal("worker retained an unsafe upstream or broke independent DHCP")
	}
	_, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	f.lab.port.Store(&port)
	recovered := f.tick(2)
	if recovered.LinkEpoch != s.LinkEpoch || !recovered.Traffic.GetRunning() || !recovered.DhcpReady ||
		recovered.Fault != "" || f.lab.opens.Load() != 1 {
		t.Fatal("removing the conflicting alias failed to restore the worker on the original link")
	}
}
