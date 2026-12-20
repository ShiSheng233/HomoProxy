package control

import (
	"bytes"
	"context"
	"errors"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/test/bufconn"
	"google.golang.org/protobuf/proto"
)

// No test in this suite constructs the native platform. The only transport is
// bufconn, with an explicit passthrough resolver and an in-memory dialer.
const (
	rpcOwner  = 508
	rpcDevice = "02:00:00:00:00:11"
	rpcSecret = "fixture-private-password"
	rpcPolicy = `{"outbounds":[{"type":"direct","tag":"direct"},{"type":"socks","tag":"alternate","server":"192.0.2.5","server_port":1080,"username":"fixture","password":"` + rpcSecret + `"}],"route":{"final":"direct"}}`
)

func rpcDraft() *pb.Change {
	return &pb.Change{
		Config: &pb.Settings{
			Port: "en8", Host: "192.168.70.10", Prefix: 23, Router: "192.168.70.1",
			Vm: "192.168.70.2", Dns: "192.168.70.1", Ipv6: true,
			First: "192.168.70.50", Last: "192.168.71.125", LeaseHours: 16,
			Excluded: []string{"192.168.70.51"},
			Devices: map[string]*pb.Policy{
				rpcDevice: {Alias: "TV", Icon: "tv", Managed: true, Fixed: "192.168.70.75"},
			},
		},
		SingBox: rpcPolicy,
	}
}

type rpcLink struct {
	closed chan struct{}
	once   sync.Once
	frames atomic.Int64
}

func (*rpcLink) MAC() [6]byte { return [6]byte{2, 0, 0, 0, 0, 0xaa} }
func (*rpcLink) MTU() int     { return 1500 }
func (l *rpcLink) Read() ([]byte, error) {
	<-l.closed
	return nil, net.ErrClosed
}
func (l *rpcLink) Write([]byte) error {
	select {
	case <-l.closed:
		return net.ErrClosed
	default:
		l.frames.Add(1)
		return nil
	}
}
func (l *rpcLink) WriteBatch(frames [][]byte) (int, error) {
	for i, f := range frames {
		if err := l.Write(f); err != nil {
			return i, err
		}
	}
	return len(frames), nil
}
func (l *rpcLink) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

type rpcWorker struct {
	write   func([]byte) error
	lab     *rpcLab
	done    chan struct{}
	once    sync.Once
	running atomic.Bool
	node    string
	book    atomic.Pointer[api.RouteBook]
}

func (w *rpcWorker) Check(config string) error {
	w.lab.checks.Add(1)
	w.lab.lastCheck.Store(&config)
	if w.lab.rejectCheck.Load() || !strings.Contains(config, `"stack":"gvisor"`) {
		return errors.New(rpcSecret)
	}
	return nil
}
func (w *rpcWorker) StartTraced(config string, book *api.RouteBook) error {
	if book == nil || len(book.LocalSources) != 2 {
		return errors.New("missing rule index")
	}
	if w.lab.rejectStart.Load() || !strings.Contains(config, `"default_interface":"en8"`) {
		return errors.New(rpcSecret)
	}
	w.node = "direct"
	if strings.Contains(config, `"final":"alternate"`) {
		w.node = "alternate"
	}
	w.book.Store(proto.CloneOf(book))
	w.running.Store(true)
	w.lab.current.Store(w)
	return nil
}
func (w *rpcWorker) Input(p []byte) error {
	if w.lab.capture != nil {
		w.lab.capture <- bytes.Clone(p)
	}
	return nil
}
func (w *rpcWorker) Snapshot() *api.Traffic {
	if traffic := w.lab.traffic.Load(); traffic != nil {
		return proto.CloneOf(traffic)
	}
	return &api.Traffic{Running: w.running.Load(), UploadBytes: 1234, CurrentNode: w.node}
}
func (w *rpcWorker) Close() error {
	w.once.Do(func() {
		w.running.Store(false)
		w.lab.workers.Add(-1)
		close(w.done)
	})
	return nil
}
func (w *rpcWorker) Done() <-chan struct{} { return w.done }

type rpcLab struct {
	capture     chan []byte
	traffic     atomic.Pointer[api.Traffic]
	unix        atomic.Int64
	uid         atomic.Uint32
	denied      atomic.Bool
	rejectCheck atomic.Bool
	rejectStart atomic.Bool
	port        atomic.Pointer[vmbridge.Interface]
	link        atomic.Pointer[rpcLink]
	current     atomic.Pointer[rpcWorker]
	opens       atomic.Int64
	checks      atomic.Int64
	lastCheck   atomic.Pointer[string]
	workers     atomic.Int64
}

func rpcNetwork() *rpcLab {
	l := &rpcLab{}
	l.unix.Store(1_800_000_000)
	l.uid.Store(rpcOwner)
	l.port.Store(&vmbridge.Interface{Name: "en8", DisplayName: "Offline Ethernet", Kind: "ethernet",
		Up: true, Running: true, IPv4: []string{"192.168.70.10/23"}, MTU: 1500})
	return l
}

func (l *rpcLab) now() time.Time { return time.Unix(l.unix.Load(), 0) }

func (l *rpcLab) platform() platform {
	return platform{
		now: l.now,
		ports: func() ([]vmbridge.Interface, error) {
			if port := l.port.Load(); port != nil {
				return []vmbridge.Interface{*port}, nil
			}
			return nil, nil
		},
		open: func(name string) (link, error) {
			l.opens.Add(1)
			if name != "en8" {
				return nil, errors.New("wrong test interface")
			}
			v := &rpcLink{closed: make(chan struct{})}
			l.link.Store(v)
			return v, nil
		},
		worker: func(write func([]byte) error) (process, error) {
			l.workers.Add(1)
			return &rpcWorker{lab: l, write: write, done: make(chan struct{})}, nil
		},
	}
}

type rpcFixture struct {
	t       *testing.T
	ctx     context.Context
	client  pb.GatewayClient
	service *Server
	lab     *rpcLab
	stop    func()
}

func rpcServe(t *testing.T, storage Storage, lab *rpcLab) *rpcFixture {
	t.Helper()
	s, err := newServer(storage, lab.platform(), func(context.Context) (uint32, bool) {
		return lab.uid.Load(), !lab.denied.Load()
	})
	if err != nil {
		t.Fatal(err)
	}
	lis := bufconn.Listen(256 << 10)
	g := grpc.NewServer()
	pb.RegisterGatewayServer(g, s)
	finished := make(chan error, 1)
	go func() { finished <- g.Serve(lis) }()
	cc, err := grpc.NewClient("passthrough:///offline",
		grpc.WithTransportCredentials(insecure.NewCredentials()), grpc.WithNoProxy(),
		grpc.WithContextDialer(func(ctx context.Context, _ string) (net.Conn, error) { return lis.DialContext(ctx) }))
	if err != nil {
		g.Stop()
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 12*time.Second)
	stop := sync.OnceFunc(func() {
		cancel()
		cc.Close()
		g.Stop()
		s.Close()
		if err := <-finished; err != nil && !errors.Is(err, grpc.ErrServerStopped) {
			t.Errorf("in-memory server: %v", err)
		}
		if n := lab.workers.Load(); n != 0 {
			t.Errorf("%d fake workers left running", n)
		}
	})
	t.Cleanup(stop)
	return &rpcFixture{t, ctx, pb.NewGatewayClient(cc), s, lab, stop}
}

func rpcNewFixture(t *testing.T) *rpcFixture {
	t.Helper()
	return rpcServe(t, Storage{Dir: t.TempDir()}, rpcNetwork())
}

func (f *rpcFixture) inspect() *pb.Status {
	f.t.Helper()
	s, err := f.client.Inspect(f.ctx, &pb.Empty{})
	if err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *rpcFixture) apply(change *pb.Change) *pb.Status {
	f.t.Helper()
	s, err := f.client.Apply(f.ctx, change)
	if err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *rpcFixture) action(revision int64, op pb.Action_Operation, confirmed bool) *pb.Status {
	f.t.Helper()
	s, err := f.client.SetState(f.ctx, &pb.Action{Revision: revision, Operation: op, Confirmed: confirmed})
	if err != nil {
		f.t.Fatal(err)
	}
	return s
}

// Drive the real LAN timers with deterministic time, without sleeping through
// address conflict detection. Only periodic maintenance is invoked directly.
func (f *rpcFixture) tick(steps int) *pb.Status {
	f.t.Helper()
	for range steps {
		f.lab.unix.Add(3)
		f.service.mu.Lock()
		live := f.service.live
		if live != nil {
			live.handle(nil)
			live.ensure()
		}
		f.service.mu.Unlock()
		f.service.maintain()
	}
	return f.inspect()
}

func (f *rpcFixture) ready() *pb.Status {
	f.t.Helper()
	s := f.apply(rpcDraft())
	f.action(s.Revision, pb.Action_START, false)
	s = f.tick(4)
	if !s.Running || !s.Ready || !s.Traffic.GetRunning() {
		f.t.Fatalf("fixture gateway did not start: %s", s.Fault)
	}
	return s
}

func (f *rpcFixture) dhcp() *pb.Status {
	f.t.Helper()
	s := f.ready()
	f.action(s.Revision, pb.Action_ENABLE_DHCP, true)
	s = f.tick(2)
	if !s.DhcpEnabled || !s.DhcpReady {
		f.t.Fatal("fixture DHCP did not become ready")
	}
	return s
}
