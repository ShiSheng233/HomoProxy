package control

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
	dhcp "github.com/insomniacslk/dhcp/dhcpv4"
	"google.golang.org/protobuf/proto"
)

var (
	sessVM   = lan.MAC{2, 1, 2, 3, 4, 1}
	sessA    = lan.MAC{2, 1, 2, 3, 4, 10}
	sessB    = lan.MAC{2, 1, 2, 3, 4, 11}
	sessIP   = netip.MustParseAddr
	sessAIP  = sessIP("192.168.73.49")
	sessBase = time.Unix(1800000000, 0)
)

func sessChange() *pb.Change {
	return &pb.Change{
		Config: &pb.Settings{
			Port: "en0", Host: "192.168.73.9", Prefix: 24, Router: "192.168.73.1",
			Vm: "192.168.73.2", Dns: "192.168.73.1", Ipv6: true, LeaseHours: 1,
			First: "192.168.73.40", Last: "192.168.73.80",
			Devices: map[string]*pb.Policy{
				sessA.String(): {Managed: true, Outbound: "blue"},
				sessB.String(): {Managed: true, Outbound: "green"},
			},
		},
		SingBox: `{"outbounds":[{"type":"direct","tag":"blue"},{"type":"direct","tag":"green"}],"route":{"final":"blue"}}`,
	}
}

// DNS can match a client before route-level neighbor lookup. These
// profiles intentionally retain the static source-CIDR replacement path.
func sessMACDNS() *pb.Change {
	c := sessChange()
	c.SingBox = `{
		"outbounds":[{"type":"direct","tag":"blue"},{"type":"direct","tag":"green"}],
		"dns":{"servers":[{"type":"udp","tag":"home","server":"192.0.2.53"}],
		       "rules":[{"source_mac_address":["` + sessA.String() + `"],"server":"home"}]},
		"route":{"final":"blue"}
	}`
	return c
}

// The process and Ethernet boundary are both memory-only. In particular no
// native platform, child process, host interface query or socket is needed.
type sessLink struct {
	clock       atomic.Int64
	input       chan []byte
	closed      chan struct{}
	closeCount  atomic.Int32
	starts      atomic.Int32
	inputCalls  atomic.Int32
	rejectNext  atomic.Bool
	shortWrite  atomic.Bool
	saveFailure atomic.Bool
	startHook   func()
	mu          sync.Mutex
	frames      [][]byte
	saves       []lan.State
	events      []string
}

func sessNewLink() *sessLink {
	l := &sessLink{input: make(chan []byte, 4), closed: make(chan struct{})}
	l.clock.Store(sessBase.UnixNano())
	return l
}

func (l *sessLink) now() time.Time { return time.Unix(0, l.clock.Load()) }
func (*sessLink) MAC() [6]byte     { return sessVM }
func (*sessLink) MTU() int         { return 1500 }
func (l *sessLink) Read() ([]byte, error) {
	select {
	case packet := <-l.input:
		return packet, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}
func (l *sessLink) Write(packet []byte) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closeCount.Load() != 0 {
		return net.ErrClosed
	}
	l.frames = append(l.frames, bytes.Clone(packet))
	l.events = append(l.events, "write")
	return nil
}
func (l *sessLink) WriteBatch(packets [][]byte) (int, error) {
	if l.shortWrite.Swap(false) {
		return 0, nil
	}
	for i, p := range packets {
		if err := l.Write(p); err != nil {
			return i, err
		}
	}
	return len(packets), nil
}
func (l *sessLink) Close() error {
	if l.closeCount.Add(1) == 1 {
		close(l.closed)
	}
	return nil
}
func (l *sessLink) save(state lan.State) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.events = append(l.events, "save")
	if l.saveFailure.Load() {
		return errors.New("storage unavailable")
	}
	l.saves = append(l.saves, state)
	return nil
}
func (l *sessLink) reset() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.frames = nil
	l.events = nil
}
func (l *sessLink) platform() platform {
	return platform{
		open: func(string) (link, error) { return l, nil }, now: l.now,
		worker: func(write func([]byte) error) (process, error) {
			l.starts.Add(1)
			return &sessProcess{
				write: write, done: make(chan struct{}), in: make(chan []byte, 16),
				lab: l, calls: &l.inputCalls,
			}, nil
		},
	}
}

type sessProcess struct {
	lab        *sessLink
	write      func([]byte) error
	done       chan struct{}
	in         chan []byte
	closed     sync.Once
	closeCount atomic.Int32
	calls      *atomic.Int32
	reject     bool
	startHook  func()
	config     string
	book       *api.RouteBook
	updates    atomic.Int32
}

func (*sessProcess) Check(string) error { return nil }
func (p *sessProcess) StartTraced(config string, book *api.RouteBook) error {
	p.updates.Add(1)
	if book == nil || len(book.Rules) < 2 {
		return errors.New("missing rule index")
	}
	if p.startHook != nil {
		p.startHook()
	} else if p.lab != nil && p.lab.startHook != nil {
		p.lab.startHook()
	}
	if p.reject || p.lab != nil && p.lab.rejectNext.Swap(false) {
		return errors.New("failed to start")
	}
	p.config = config
	p.book = proto.CloneOf(book)
	return nil
}
func (p *sessProcess) Input(b []byte) error {
	p.calls.Add(1)
	select {
	case <-p.done:
		return net.ErrClosed
	default:
	}
	select {
	case p.in <- bytes.Clone(b):
		return nil
	default:
		return errors.New("queue full")
	}
}
func (p *sessProcess) Snapshot() *api.Traffic {
	select {
	case <-p.done:
		return &api.Traffic{}
	default:
		return &api.Traffic{Running: true}
	}
}
func (p *sessProcess) TestLatency(context.Context, *pb.LatencyRequest) (*pb.LatencyReply, error) {
	return nil, errors.New("unexpected latency request")
}
func (p *sessProcess) Done() <-chan struct{} { return p.done }
func (p *sessProcess) die()                  { p.closed.Do(func() { close(p.done) }) }
func (p *sessProcess) Close() error          { p.closeCount.Add(1); p.die(); return nil }

// Drive the production DHCP and forwarding steps against a logical clock.
// The last test separately exercises the running reader, clock and forwarder.
func sessReady(t *testing.T, c *pb.Change, leases lan.State) (*session, *sessLink) {
	t.Helper()
	l := sessNewLink()
	cfg, err := parseSettings(c.Config, sessVM, true)
	if err != nil {
		t.Fatal(err)
	}
	server, err := lan.New(cfg, leases)
	if err != nil {
		t.Fatal(err)
	}
	s := &session{plat: l.platform(), link: l, lan: server, persist: l.save, change: c, quitting: make(chan struct{}), incoming: make(chan datagram, 8)}
	t.Cleanup(s.stop)
	sessProbe(t, s, l)
	s.ensure()
	if s.current == nil {
		t.Fatalf("initial profile: %s", s.fault)
	}
	l.reset()
	return s, l
}
func sessProbe(t *testing.T, s *session, l *sessLink) {
	t.Helper()
	for range 12 {
		l.clock.Add(int64(time.Second))
		if !s.handle(nil) {
			t.Fatal("failed to probe virtual addresses")
		}
	}
	if st := s.lan.Status(l.now()); !st.VMReady || !st.IPv6Ready || !st.DHCPReady {
		t.Fatalf("not ready: %+v", st)
	}
}

func sessFrame(t *testing.T, src, dst lan.MAC, from, to netip.Addr, srcPort, dstPort uint16, tcp bool, payload []byte) []byte {
	t.Helper()
	eth := &layers.Ethernet{SrcMAC: src[:], DstMAC: dst[:]}
	protocol := layers.IPProtocolUDP
	if tcp {
		protocol = layers.IPProtocolTCP
	}
	var network interface {
		gopacket.NetworkLayer
		gopacket.SerializableLayer
	}
	if from.Is4() {
		eth.EthernetType = layers.EthernetTypeIPv4
		network = &layers.IPv4{Version: 4, TTL: 64, SrcIP: from.AsSlice(), DstIP: to.AsSlice(), Protocol: protocol}
	} else {
		eth.EthernetType = layers.EthernetTypeIPv6
		network = &layers.IPv6{Version: 6, HopLimit: 64, SrcIP: from.AsSlice(), DstIP: to.AsSlice(), NextHeader: protocol}
	}
	var transport interface {
		gopacket.SerializableLayer
		SetNetworkLayerForChecksum(gopacket.NetworkLayer) error
	}
	if tcp {
		transport = &layers.TCP{SrcPort: layers.TCPPort(srcPort), DstPort: layers.TCPPort(dstPort), ACK: true, Window: 4096}
	} else {
		transport = &layers.UDP{SrcPort: layers.UDPPort(srcPort), DstPort: layers.UDPPort(dstPort)}
	}
	if err := transport.SetNetworkLayerForChecksum(network); err != nil {
		t.Fatal(err)
	}
	if payload == nil {
		payload = bytes.Repeat([]byte{42}, 24)
	}
	out := gopacket.NewSerializeBuffer()
	if err := gopacket.SerializeLayers(out, gopacket.SerializeOptions{FixLengths: true, ComputeChecksums: true}, eth, network, transport, gopacket.Payload(payload)); err != nil {
		t.Fatal(err)
	}
	return out.Bytes()
}
func sessQueue(t *testing.T, s *session, packet []byte) datagram {
	t.Helper()
	if !s.handle(packet) {
		t.Fatal("link rejected packet")
	}
	select {
	case d := <-s.incoming:
		return d
	default:
		t.Fatal("datagram missing from queue")
		return datagram{}
	}
}
func sessCurrent(s *session) *sessProcess {
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	if s.current == nil {
		return nil
	}
	return s.current.process.(*sessProcess)
}
func sessExpectInput(t *testing.T, p *sessProcess, packet []byte) {
	t.Helper()
	select {
	case got := <-p.in:
		if !bytes.Equal(got, packet) {
			t.Fatal("incorrect raw IP packet")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("worker did not receive packet")
	}
}
func sessCheckRule(t *testing.T, p *sessProcess, ip netip.Addr, want string) {
	t.Helper()
	var parsed struct {
		Route struct {
			Rules []struct {
				Source   []string `json:"source_ip_cidr"`
				MAC      []string `json:"source_mac_address"`
				Outbound string   `json:"outbound"`
			} `json:"rules"`
		} `json:"route"`
	}
	if err := json.Unmarshal([]byte(p.config), &parsed); err != nil {
		t.Fatal(err)
	}
	var found []string
	mac := p.book.GetNeighbors()[ip.String()]
	for _, rule := range parsed.Route.Rules {
		if slices.Contains(rule.Source, netip.PrefixFrom(ip, ip.BitLen()).String()) ||
			mac != "" && slices.Contains(rule.MAC, mac) {
			found = append(found, rule.Outbound)
		}
	}
	if !slices.Equal(found, []string{want}) {
		t.Fatalf("source %v routed to %v instead of %s", ip, found, want)
	}
}

func TestSessionFirstPacketAndReplyBothFamilies(t *testing.T) {
	s, l := sessReady(t, sessChange(), lan.State{})
	first := sessCurrent(s)
	if !strings.Contains(first.config, `"source_mac_address"`) || len(first.book.GetNeighbors()) != 0 {
		t.Fatal("device rules must exist before the first address is learned")
	}
	for _, tc := range []struct {
		m        lan.MAC
		src, dst string
		tcp      bool
		port     uint16
		policy   string
	}{
		{sessA, "192.168.73.41", "198.51.100.19", true, 443, "blue"},
		{sessA, "192.168.73.41", "192.168.73.2", false, 53, "blue"},
		{sessB, "2001:db8:73::42", "2001:db8:ffff::80", false, 443, "green"},
		{sessB, "2001:db8:73::42", lan.DNS6(sessVM).String(), true, 53, "green"},
	} {
		src, dst := sessIP(tc.src), sessIP(tc.dst)
		frame := sessFrame(t, tc.m, sessVM, src, dst, 55331, tc.port, tc.tcp, nil)
		d := sessQueue(t, s, frame)
		if d.mac != tc.m || d.version != s.version.Load() {
			t.Fatal("lost Ethernet source or configuration revision")
		}
		s.send(d)
		p := sessCurrent(s)
		if p != first || p.book.GetNeighbors()[tc.src] != tc.m.String() {
			t.Fatal("new address did not update the original worker before input")
		}
		sessExpectInput(t, p, frame[14:])
		sessCheckRule(t, p, src, tc.policy)
		reply := sessFrame(t, sessVM, tc.m, dst, src, tc.port, 55331, tc.tcp, nil)
		l.reset()
		if err := p.write(reply[14:]); err != nil {
			t.Fatal(err)
		}
		if len(l.frames) != 1 || !bytes.Equal(l.frames[0], reply) {
			t.Fatal("reply went to the wrong device")
		}
		if err := p.write([]byte{0x45}); err != nil || len(l.frames) != 1 {
			t.Fatal("accepted truncated reply")
		}
	}
	if l.starts.Load() != 1 || first.updates.Load() != 3 {
		t.Fatalf("expected one start and two in-place updates, got %d starts and %d installs", l.starts.Load(), first.updates.Load())
	}
}

func TestSessionAddressTransferAndDelayedReplies(t *testing.T) {
	t.Run("plain gateway", func(t *testing.T) { sessTransfer(t, false) })
	t.Run("dynamic device policies", func(t *testing.T) { sessTransfer(t, true) })
}

func sessTransfer(t *testing.T, dynamic bool) {
	c := sessChange()
	// Both profiles keep the same JSON when the lease changes owner.
	// Session identity must still isolate late responses.
	if !dynamic {
		for _, d := range c.Config.Devices {
			d.Outbound = ""
		}
	}
	s, l := sessReady(t, c, sessLease())
	src, dst := sessAIP, sessIP("203.0.113.77")
	a := sessFrame(t, sessA, sessVM, src, dst, 42000, 443, true, nil)
	b := sessFrame(t, sessB, sessVM, src, dst, 42000, 443, true, nil)
	initial := sessCurrent(s)
	if dynamic {
		sessCheckRule(t, initial, src, "blue")
	} else if len(initial.book.GetNeighbors()) != 0 {
		t.Fatal("a profile without MAC rules was given a neighbor list")
	}
	late := sessFrame(t, sessVM, sessA, dst, src, 443, 42000, true, nil)
	_ = initial.write(late[14:])
	if len(l.frames) != 0 {
		t.Fatal("a restored lease alone authorized a return path")
	}
	s.send(sessQueue(t, s, a))
	sessExpectInput(t, initial, a[14:])
	stale := sessQueue(t, s, a)
	// The lease expires before the independently learned neighbor expires.
	l.clock.Add(int64(3 * time.Minute))
	s.handle(nil)
	fresh := sessQueue(t, s, b)
	s.send(stale)
	if len(initial.in) != 0 {
		t.Fatal("expired queued packet reached the previous worker")
	}
	l.reset()
	_ = initial.write(late[14:])
	if len(l.frames) != 0 {
		t.Fatal("delayed response delivered to a recycled IP before rule update")
	}
	s.send(fresh)
	current := sessCurrent(s)
	if initial == current || initial.closeCount.Load() != 1 || initial.config != current.config {
		t.Fatal("ownership transfer reused the old worker")
	}
	if dynamic {
		sessCheckRule(t, current, src, "green")
		if current.book.GetNeighbors()[src.String()] != sessB.String() ||
			initial.book.GetNeighbors()[src.String()] != sessA.String() {
			t.Fatal("old and new owners did not retain separate neighbor tables")
		}
	} else if len(current.book.GetNeighbors()) != 0 {
		t.Fatal("a plain gateway retained device metadata across a transfer")
	}
	sessExpectInput(t, current, b[14:])
	_ = initial.write(late[14:])
	if len(l.frames) != 0 {
		t.Fatal("retired worker delivered a delayed response")
	}
	if err := current.write(late[14:]); err != nil || len(l.frames) != 1 || lan.MAC(l.frames[0]) != sessB {
		t.Fatal("new owner did not receive the reply")
	}
}

func sessLease() lan.State {
	return lan.State{Leases: []lan.Lease{{
		MAC: sessA, IP: sessAIP, Managed: true, LastSeen: sessBase,
		Expires: sessBase.Add(2 * time.Minute),
	}}}
}

func sessRenew(t *testing.T) []byte {
	t.Helper()
	ip := sessAIP
	q, err := dhcp.New(dhcp.WithHwAddr(sessA[:]), dhcp.WithClientIP(ip.AsSlice()), dhcp.WithMessageType(dhcp.MessageTypeRequest))
	if err != nil {
		t.Fatal(err)
	}
	return sessFrame(t, sessA, sessVM, ip, sessIP("192.168.73.2"), 68, 67, false, q.ToBytes())
}

func sessExpectACK(t *testing.T, l *sessLink) {
	t.Helper()
	l.mu.Lock()
	defer l.mu.Unlock()
	if !slices.Equal(l.events, []string{"save", "write"}) || len(l.frames) != 1 || len(l.saves) != 1 {
		t.Fatalf("renewal did not persist exactly once before reply: %v", l.events)
	}
	frame := l.frames[0]
	if len(frame) < 42 {
		t.Fatal("short DHCP reply")
	}
	msg, err := dhcp.FromBytes(frame[42:])
	if err != nil || msg.MessageType() != dhcp.MessageTypeAck || !msg.YourIPAddr.Equal(sessAIP.AsSlice()) {
		t.Fatalf("expected an ACK for the existing address: %v", err)
	}
	if leases := l.saves[0].Leases; len(leases) != 1 || leases[0].MAC != sessA || !leases[0].Expires.Equal(l.now().Add(time.Hour)) {
		t.Fatalf("incorrect durable lease: %+v", leases)
	}
}

func TestSessionLeaseWriteFailureNeverAcknowledges(t *testing.T) {
	s, l := sessReady(t, sessChange(), sessLease())
	l.saveFailure.Store(true)
	frame := sessRenew(t)
	if s.handle(frame) || s.linkFailure.Load() == nil || s.handle(frame) {
		t.Fatal("failed lease storage did not suspend processing")
	}
	if len(l.frames) != 0 || !slices.Equal(l.events, []string{"save"}) {
		t.Fatalf("ACK escaped despite failed write: %v", l.events)
	}
}

func TestSessionFailedSettingsWriteKeepsPreviousRevision(t *testing.T) {
	before := sessChange()
	s, l := sessReady(t, before, sessLease())
	after := proto.CloneOf(before)
	after.Config.Devices[sessA.String()].Managed = false
	after.Config.Devices[sessB.String()].Outbound = "blue"
	// Expiry during Configure forces a durable lease update.
	l.clock.Add(int64(3 * time.Minute))
	l.saveFailure.Store(true)
	rev := s.version.Load()
	if err := s.configure(after, true); err == nil {
		t.Fatal("failed durable change was accepted")
	}
	if s.version.Load() != rev || !proto.Equal(s.change, before) || s.linkFailure.Load() == nil {
		t.Fatal("published a configuration that had not been persisted")
	}
	state := s.lan.Status(l.now())
	for _, d := range state.Devices {
		if d.MAC == sessA && !d.Managed {
			t.Fatal("LAN retained a rejected policy")
		}
	}
	if state.DHCPReady || len(l.frames) != 0 {
		t.Fatal("DHCP still advertised after durable settings failure")
	}
}

func TestSessionDevicePolicyInvalidatesQueuedTraffic(t *testing.T) {
	c := sessChange()
	s, l := sessReady(t, c, lan.State{})
	ip, dest := sessIP("192.168.73.46"), sessIP("203.0.113.30")
	frame := sessFrame(t, sessA, sessVM, ip, dest, 32001, 443, false, nil)
	s.send(sessQueue(t, s, frame))
	old := sessCurrent(s)
	sessExpectInput(t, old, frame[14:])
	waiting := sessQueue(t, s, frame)
	next := proto.CloneOf(c)
	next.Config.Devices[sessA.String()].Outbound = "green"
	l.rejectNext.Store(true)
	if err := s.configure(next, true); err == nil || sessCurrent(s) != old || s.version.Load() != waiting.version {
		t.Fatal("worker startup failure displaced the active configuration")
	}
	if err := s.configure(next, true); err != nil {
		t.Fatal(err)
	}
	replacement := sessCurrent(s)
	s.send(waiting)
	if len(replacement.in) != 0 || len(old.in) != 0 {
		t.Fatal("queued traffic crossed a policy revision")
	}
	s.send(sessQueue(t, s, frame))
	sessExpectInput(t, replacement, frame[14:])
	sessCheckRule(t, replacement, ip, "green")
	unmanaged := proto.CloneOf(next)
	unmanaged.Config.Devices[sessA.String()].Managed = false
	if err := s.configure(unmanaged, true); err != nil {
		t.Fatal(err)
	}
	reply := sessFrame(t, sessVM, sessA, dest, ip, 443, 32001, false, nil)
	l.reset()
	_ = replacement.write(reply[14:])
	if !s.handle(frame) || len(s.incoming) != 0 || len(l.frames) != 0 {
		t.Fatal("disabled device retained ingress or return access")
	}
}

func TestSessionRestartBackoffKeepsDHCPAlive(t *testing.T) {
	s, l := sessReady(t, sessChange(), sessLease())
	old := sessCurrent(s)
	old.die()
	l.rejectNext.Store(true)
	s.ensure()
	if stats, reason := s.traffic(); stats.Running || reason == "" {
		t.Fatal("worker failure not reflected in status")
	}
	if !s.handle(sessRenew(t)) {
		t.Fatal("proxy exit interrupted DHCP renewal")
	}
	sessExpectACK(t, l)
	if err := s.configure(s.change, false); err != nil || s.lan.Status(l.now()).DHCPReady {
		t.Fatal("unable to pause DHCP without a proxy process")
	}
	count := l.starts.Load()
	l.clock.Add(int64(9 * time.Second))
	s.ensure()
	if l.starts.Load() != count {
		t.Fatal("worker restarted during the backoff interval")
	}
	l.clock.Add(int64(time.Second))
	s.ensure()
	if stats, reason := s.traffic(); !stats.Running || reason != "" || sessCurrent(s) == old {
		t.Fatal("worker did not recover after retry")
	}
	sessCheckRule(t, sessCurrent(s), sessAIP, "blue")
}

func TestFailedOwnershipChangeRestoresPreviousStream(t *testing.T) {
	c := sessChange()
	s, l := sessReady(t, c, sessLease())
	frame := sessFrame(t, sessA, sessVM, sessAIP, sessIP("203.0.113.72"), 40090, 443, true, nil)
	s.send(sessQueue(t, s, frame))
	first := sessCurrent(s)
	sessExpectInput(t, first, frame[14:])
	next := proto.CloneOf(c)
	next.Config.Devices[sessA.String()].Managed = false
	l.rejectNext.Store(true)
	l.startHook = func() {
		if first.closeCount.Load() != 1 {
			t.Fatal("overlapping cores during rotation")
		}
	}
	if err := s.configure(next, true); err == nil {
		t.Fatal("unexpected success")
	}
	restored := sessCurrent(s)
	if restored == nil || restored == first || restored.config != first.config || !proto.Equal(restored.book, first.book) ||
		!s.lan.Status(l.now()).DHCPReady || s.change != c {
		t.Fatal("failed change displaced the working policy")
	}
	s.send(sessQueue(t, s, frame))
	sessExpectInput(t, restored, frame[14:])
}

func TestSessionCongestionDoesNotBlockLeaseRenewal(t *testing.T) {
	s, l := sessReady(t, sessChange(), sessLease())
	frame := sessFrame(t, sessA, sessVM, sessAIP, sessIP("203.0.113.45"), 53001, 443, false, nil)
	for range cap(s.incoming) + 3 {
		if !s.handle(bytes.Clone(frame)) {
			t.Fatal("full forwarding queue stopped the packet loop")
		}
	}
	if s.drops.Load() != 3 || len(s.incoming) != cap(s.incoming) {
		t.Fatal("congestion did not stay within the packet limit")
	}
	if !s.handle(sessRenew(t)) {
		t.Fatal("DHCP request was queued behind proxy traffic")
	}
	sessExpectACK(t, l)
}

func TestSessionFailedRemapBacksOffOnlyUnmappedTraffic(t *testing.T) {
	s, l := sessReady(t, sessMACDNS(), sessLease())
	before := sessCurrent(s)
	if len(before.book.GetNeighbors()) != 0 || !strings.Contains(before.config, `"source_ip_cidr"`) {
		t.Fatal("MAC-based DNS must retain explicit address expansion")
	}
	dst := sessIP("203.0.113.77")
	src := sessIP("192.168.73.60")
	known := sessFrame(t, sessA, sessVM, sessAIP, dst, 40001, 443, true, nil)
	newSource := sessFrame(t, sessB, sessVM, src, dst, 40002, 443, false, nil)
	s.send(sessQueue(t, s, known))
	sessExpectInput(t, before, known[14:])
	l.rejectNext.Store(true)
	s.send(sessQueue(t, s, newSource))
	if stats, reason := s.traffic(); !stats.Running || reason == "" || sessCurrent(s) != before {
		t.Fatal("failed remap interrupted the working proxy or lost its diagnostic")
	}
	attempts := before.updates.Load()
	l.clock.Add(int64(3*time.Second - time.Millisecond))
	for range 10 {
		s.send(sessQueue(t, s, newSource))
	}
	if before.updates.Load() != attempts || l.inputCalls.Load() != 1 {
		t.Fatal("remap failure caused per-packet restarts or forwarded an unmapped source")
	}
	s.send(sessQueue(t, s, known))
	sessExpectInput(t, before, known[14:])
	l.clock.Add(int64(time.Millisecond))
	s.send(sessQueue(t, s, newSource))
	after := sessCurrent(s)
	if _, reason := s.traffic(); after != before || reason != "" || l.starts.Load() != 1 || after.updates.Load() != attempts+1 {
		t.Fatal("healthy remap did not recover at the three-second boundary")
	}
	sessCheckRule(t, after, src, "green")
	sessExpectInput(t, after, newSource[14:])
}

func TestSessionLinkFailureOrShutdownDuringRemap(t *testing.T) {
	for _, mode := range []string{"storage failure", "shutdown"} {
		t.Run(mode, func(t *testing.T) {
			s, l := sessReady(t, sessMACDNS(), sessLease())
			active := sessCurrent(s)
			src, dst := sessIP("192.168.73.50"), sessIP("198.51.100.33")
			frame := sessFrame(t, sessB, sessVM, src, dst, 30000, 443, false, nil)
			renew := sessRenew(t)
			l.startHook = func() {
				if mode == "storage failure" {
					l.saveFailure.Store(true)
					if s.handle(renew) || s.linkFailure.Load() == nil {
						t.Fatal("renewal failed to latch off the link")
					}
					return
				}
				go s.stop()
				<-s.quitting
			}
			d := sessQueue(t, s, frame)
			if mode == "shutdown" {
				// Keep the LAN ownership map alive until send returns. This
				// isolates the quit check from the later Shutdown cleanup.
				s.ioMu.Lock()
				s.send(d)
				s.ioMu.Unlock()
			} else {
				s.send(d)
			}
			s.stop()
			if l.starts.Load() != 1 || active.updates.Load() != 2 || l.inputCalls.Load() != 0 {
				t.Fatal("a packet was submitted after the link failed or stopped")
			}
		})
	}
}

func TestSessionBlockedReloadDoesNotDelayDHCP(t *testing.T) {
	s, l := sessReady(t, sessMACDNS(), sessLease())
	src, dst := sessIP("192.168.73.60"), sessIP("203.0.113.35")
	frame := sessFrame(t, sessB, sessVM, src, dst, 54000, 80, true, nil)
	packet := sessQueue(t, s, frame)
	waiting, resume, finished := make(chan struct{}), make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(resume) })
	defer release()
	l.startHook = func() { close(waiting); <-resume }
	go func() { defer close(finished); s.send(packet) }()
	select {
	case <-waiting:
	case <-time.After(2 * time.Second):
		t.Fatal("missing source did not trigger a rule update")
	}
	req := sessRenew(t)
	renewed := make(chan bool, 1)
	go func() { renewed <- s.handle(req) }()
	select {
	case ok := <-renewed:
		if !ok {
			t.Fatal("DHCP renewal failed during proxy reload")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("DHCP renewal waited on a blocked worker")
	}
	sessExpectACK(t, l)
	// The address expires before worker startup finishes. A second
	// ownership check must reject this otherwise valid pending packet.
	l.clock.Add(int64(31 * time.Minute))
	if !s.handle(nil) {
		t.Fatal("could not expire stale neighbor")
	}
	release()
	select {
	case <-finished:
	case <-time.After(2 * time.Second):
		t.Fatal("worker startup did not return")
	}
	if len(sessCurrent(s).in) != 0 {
		t.Fatal("expired source reached the replacement worker")
	}
}

func TestSessionProbeFailureAndConcurrentStop(t *testing.T) {
	broken := sessNewLink()
	broken.shortWrite.Store(true)
	if live, err := openSession(broken.platform(), sessChange(), true, lan.State{}, broken.save); err == nil || live != nil || broken.closeCount.Load() != 1 || broken.starts.Load() != 0 {
		t.Fatal("short probe write leaked the link or started a worker")
	}
	l := sessNewLink()
	s, err := openSession(l.platform(), sessChange(), true, sessLease(), l.save)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.stop)
	sessProbe(t, s, l)
	s.ensure()
	p := sessCurrent(s)
	dst := sessIP("203.0.113.55")
	frame := sessFrame(t, sessA, sessVM, sessAIP, dst, 43000, 443, true, nil)
	l.input <- frame
	sessExpectInput(t, p, frame[14:])
	reply := sessFrame(t, sessVM, sessA, dst, sessAIP, 443, 43000, true, nil)
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(s.stop)
		wg.Go(func() { _, _ = s.traffic(); _ = p.write(reply[14:]) })
	}
	done := make(chan struct{})
	go func() { wg.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("reader, forwarder or clock blocked shutdown")
	}
	if l.closeCount.Load() != 1 || p.closeCount.Load() != 1 || s.linkFailure.Load() != nil || sessCurrent(s) != nil {
		t.Fatal("concurrent stop did not close resources exactly once")
	}
	l.reset()
	_ = p.write(reply[14:])
	if s.handle(frame) || len(l.frames) != 0 {
		t.Fatal("late packet escaped after shutdown")
	}
}

func TestMenuSwitchDoesNotRecreateGateway(t *testing.T) {
	c := sessChange()
	c.SingBox = `{"outbounds":[{"type":"direct","tag":"blue"},{"type":"direct","tag":"green"},{"type":"selector","tag":"media","outbounds":["blue","green"],"default":"blue"}],"route":{"final":"media"}}`
	s, l := sessReady(t, c, lan.State{})
	first, starts := sessCurrent(s), l.starts.Load()
	next := proto.CloneOf(c)
	next.Config.Selections = map[string]string{"media": "green"}
	if err := s.configure(next, true); err != nil {
		t.Fatal(err)
	}
	if l.starts.Load() != starts || sessCurrent(s) != first || first.closeCount.Load() != 0 || !s.lan.Status(l.now()).DHCPReady {
		t.Fatal("node switch disrupted DHCP or replaced the worker")
	}
	if !bytes.Contains([]byte(first.config), []byte(`"default":"green"`)) {
		t.Fatal("selector unchanged")
	}
	first.reject = true
	if err := s.configure(c, true); err == nil || s.change != next || sessCurrent(s) != first {
		t.Fatal("rejected switch overwrote the previous selection")
	}
	first.reject = false
	reset := proto.CloneOf(c)
	reset.SingBox = `{"outbounds":[{"type":"direct","tag":"green"},{"type":"direct","tag":"blue"}],"route":{"final":"green"}}`
	if err := s.configure(reset, true); err != nil || sessCurrent(s) != first || l.starts.Load() != starts ||
		!strings.Contains(first.config, `"final":"green"`) || strings.Contains(first.config, `"tag":"media"`) {
		t.Fatalf("full change did not reach the shared worker: %v", err)
	}
}
