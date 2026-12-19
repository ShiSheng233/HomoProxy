package worker

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/engine"
)

// Never start a gateway, a real proxy, a network listener, or change OS
// credentials in tests. This executable runs as the test user, with inherited
// anonymous local IPC streams and an in-memory echo implementation.
const secret = "synthetic-test-secret-never-return"

type echoEngine struct {
	pipe   *packetPipe
	active atomic.Bool
	failed atomic.Bool
	bytes  atomic.Int64
}

func (e *echoEngine) StartOrReload(cfg string) error {
	e.failed.Store(cfg != "valid")
	if e.failed.Load() {
		return errors.New(cfg)
	}
	e.active.Store(true)
	return nil
}

func (e *echoEngine) Input(b []byte) error {
	if !e.active.Load() {
		return engine.ErrNotRunning
	}
	e.bytes.Add(int64(len(b)))
	return e.pipe.send(b)
}

func (e *echoEngine) Snapshot() engine.Snapshot {
	s := engine.Snapshot{
		Running: e.active.Load(), UploadBytes: e.bytes.Load(), CurrentNode: "sample",
		Groups: []engine.Group{{Tag: "media", Candidates: []string{"A", "B"}, Selected: "B"}},
	}
	if e.failed.Load() {
		s.LastError = secret
	}
	return s
}

func (*echoEngine) Close() error { return nil }

// TestOfflineWorker is only a child entry point for the tests below. It
// intentionally never calls Serve, Check, engine.New, or the daemon main.
func TestOfflineWorker(t *testing.T) {
	mode := os.Getenv("HOMOPROXY_TEST_CHILD")
	if mode == "" {
		return
	}
	control, packets, err := inheritedStreams()
	if err != nil {
		t.Fatal(err)
	}
	if mode == "echo" || mode == "trace" {
		base := &echoEngine{pipe: packets}
		var backend packetEngine = base
		if mode == "trace" {
			backend = &traceEcho{echoEngine: base}
		}
		err := serve(control, packets, backend, func(cfg string) error {
			if cfg == "valid" {
				return nil
			}
			return errors.New(cfg)
		})
		if err != nil {
			t.Fatal(err)
		}
		return
	}
	op, _, err := readMessage(control, 0)
	if op != hello || err != nil || writeMessage(control, success, nil) != nil {
		t.Fatal("handshake")
	}
	if _, _, err := readBounded(control, requestLimit); err != nil {
		t.Fatal(err)
	}
	switch mode {
	case "exit":
		os.Exit(42)
	case "invalid":
		_ = writeMessage(control, success, []byte{0xff, 0xff, 0xff})
	case "oversize":
		_ = writeAll(control, []byte{success, 0xff, 0xff, 0xff, 0xff})
	case "badPacket":
		_ = writeAll(packets, []byte{0, 1, 0xff})
	case "stall":
		// Never reply. The parent's bounded RPC must tear down both pipes.
	default:
		t.Fatal("unexpected mode")
	}
	_, _ = io.Copy(io.Discard, control)
}

func offline(t *testing.T, mode string, write func([]byte) error) *Process {
	t.Helper()
	path, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(path, "-test.run=^TestOfflineWorker$")
	cmd.Env = []string{"HOMOPROXY_TEST_CHILD=" + mode, "GORACE=atexit_sleep_ms=0"}
	cmd.Stderr = os.Stderr
	p, err := launch(cmd, write)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = p.Close() })
	return p
}

func TestPrivilegePlan(t *testing.T) {
	cmd := workerCommand("/mock/daemon")
	cred := cmd.SysProcAttr.Credential
	if cred.Uid != nobody || cred.Gid != nobody || cred.NoSetGroups ||
		!slices.Equal(cred.Groups, []uint32{nobody}) ||
		cmd.Dir != "/var/empty" || cmd.Stdout != nil || cmd.Stderr != nil ||
		!slices.Equal(cmd.Args, []string{"/mock/daemon", "--engine-worker"}) {
		t.Fatal("child would inherit elevated privileges or a parent stream")
	}
	if !slices.Equal(cmd.Env, []string{"PATH=/usr/bin:/bin", "HOME=/var/empty", "TMPDIR=/var/empty", "GOTRACEBACK=none"}) {
		t.Fatal("child inherited environment")
	}
	n := int(nobody)
	if !isolated(n, n, n, n, []int{n}) || !isolated(-2, -2, -2, -2, nil) {
		t.Fatal("valid Darwin identity rejected")
	}
	if isolated(0, n, n, n, nil) || isolated(n, 0, n, n, nil) ||
		isolated(n, n, 0, n, nil) || isolated(n, n, n, 0, nil) ||
		isolated(n, n, n, n, []int{0}) || isolated(n, n, n, n, []int{n, 80}) {
		t.Fatal("accepted privileged child or supplementary group")
	}
}

func testPacket(v6 bool, n int, tag byte) []byte {
	b := bytes.Repeat([]byte{tag}, n)
	if v6 {
		b[0] = 0x60
		binary.BigEndian.PutUint16(b[4:6], uint16(n-40))
	} else {
		b[0] = 0x45
		binary.BigEndian.PutUint16(b[2:4], uint16(n))
	}
	return b
}

func TestWorkerLifecycleAndRedaction(t *testing.T) {
	replies := make(chan []byte, 8)
	p := offline(t, "echo", func(b []byte) error { replies <- bytes.Clone(b); return nil })
	if !errors.Is(p.Input(testPacket(false, 80, 1)), engine.ErrNotRunning) ||
		p.Check("valid") != nil || p.Snapshot().Running {
		t.Fatal("checking should not start the engine")
	}
	if err := p.Check(strings.Repeat("x", maxConfig+1)); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("oversized profile was accepted: %v", err)
	}
	if err := p.Check(secret); !errors.Is(err, ErrConfig) || strings.Contains(err.Error(), secret) {
		t.Fatal("profile error leaked or was ignored")
	}
	if err := p.StartOrReload("valid"); err != nil {
		t.Fatal(err)
	}
	if err := p.StartOrReload(secret); !errors.Is(err, ErrConfig) || strings.Contains(err.Error(), secret) {
		t.Fatal("reload error leaked or was ignored")
	}
	s := p.Snapshot()
	if !s.Running || s.LastError != errCore.Error() || len(s.Groups) != 1 || s.Groups[0].Selected != "B" {
		t.Fatal("reload did not preserve old state or redact the fault")
	}
	if err := p.StartOrReload("valid"); err != nil {
		t.Fatal(err)
	}
	if err := p.Input([]byte{0xff}); !errors.Is(err, engine.ErrInvalidPacket) {
		t.Fatal("accepted malformed IP")
	}
	var total int
	for _, frame := range [][]byte{testPacket(false, 64, 1), testPacket(true, 1280, 2), testPacket(true, maxPacket, 3)} {
		want := bytes.Clone(frame)
		total += len(want)
		if err := p.Input(frame); err != nil {
			t.Fatal(err)
		}
		clear(frame)
		select {
		case got := <-replies:
			if !bytes.Equal(got, want) {
				t.Fatal("IP packet changed across IPC")
			}
		case <-time.After(2 * time.Second):
			t.Fatal("missing reply")
		}
	}
	if s := p.Snapshot(); s.UploadBytes != int64(total) || s.LastError != "" {
		t.Fatal("missing traffic counters or stale fault")
	}
	if err := p.Close(); err != nil {
		t.Fatal(err)
	}
	if p.Close() != nil || !errors.Is(p.Check("valid"), net.ErrClosed) ||
		!errors.Is(p.Input(nil), net.ErrClosed) || p.Snapshot().Running {
		t.Fatal("incorrect state after close")
	}
	select {
	case <-p.Done():
	default:
		t.Fatal("child was not reaped")
	}
}

func TestConcurrentPacketsAndControl(t *testing.T) {
	const n = 100
	seen := make(chan []byte, n)
	p := offline(t, "echo", func(b []byte) error { seen <- bytes.Clone(b); return nil })
	if err := p.StartOrReload("valid"); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := range n {
		wg.Go(func() {
			if err := p.Input(testPacket(i%2 == 0, 1500+i, byte(i))); err != nil {
				t.Error(err)
			}
		})
		if i%10 == 0 {
			wg.Go(func() {
				if !p.Snapshot().Running || p.Check("valid") != nil {
					t.Error("control channel blocked or corrupted")
				}
			})
		}
	}
	wg.Wait()
	var got [n]bool
	for range n {
		select {
		case b := <-seen:
			id := len(b) - 1500
			if id < 0 || id >= n || got[id] || !bytes.Equal(b, testPacket(id%2 == 0, len(b), byte(id))) {
				t.Fatal("interleaved, duplicate, or corrupt packet")
			}
			got[id] = true
		case <-time.After(2 * time.Second):
			t.Fatal("lost packet")
		}
	}
	for range 5 {
		wg.Go(func() {
			if err := p.Close(); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
}

func TestWorkerFailureAndTimeout(t *testing.T) {
	for _, tc := range []struct {
		mode string
		want error
	}{
		{"exit", ErrExited}, {"invalid", ErrProtocol}, {"oversize", ErrProtocol},
		{"badPacket", ErrProtocol}, {"stall", ErrTimeout},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			p := offline(t, tc.mode, func([]byte) error {
				t.Error("invalid data reached the gateway")
				return nil
			})
			if tc.mode == "stall" {
				if _, err := p.request(check, "valid", nil, 100*time.Millisecond); !errors.Is(err, tc.want) {
					t.Fatalf("timeout: %v", err)
				}
			} else if s := p.Snapshot(); s.Running || s.LastError != tc.want.Error() {
				t.Fatalf("unreported failure: %v", s.LastError)
			}
			select {
			case <-p.Done():
			case <-time.After(2 * time.Second):
				t.Fatal("failed process not reaped")
			}
			if !errors.Is(p.Close(), tc.want) {
				t.Fatal("lost terminal error")
			}
		})
	}
}

func TestMessageBoundaries(t *testing.T) {
	for _, p := range [][]byte{
		nil, make([]byte, 19), make([]byte, 128),
		testPacket(true, 60, 1)[:59], testPacket(false, 80, 1)[:75], testPacket(false, maxPacket+1, 1),
	} {
		if validPacket(p) {
			t.Errorf("accepted malformed packet with %d bytes", len(p))
		}
	}
	h := testPacket(false, 40, 0)
	h[0] = 0x4f
	if validPacket(h) {
		t.Fatal("accepted IPv4 header beyond packet end")
	}
	if _, _, err := readMessage(bytes.NewReader([]byte{1, 255, 255, 255, 255}), maxConfig); !errors.Is(err, ErrTooLarge) {
		t.Fatal("unbounded request length")
	}
	if _, _, err := readMessage(bytes.NewReader([]byte{1, 0, 0, 0, 2, 1}), maxConfig); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatal("accepted truncated request")
	}
}
