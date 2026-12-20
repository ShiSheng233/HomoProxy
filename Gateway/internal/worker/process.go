package worker

import (
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"google.golang.org/protobuf/proto"
)

const (
	// Darwin's fixed nobody account is uid -2 and gid -2. Darwin stores
	// the effective group in slot zero. setgroups(0) inserts group zero,
	// so give the kernel the exact permitted group instead.
	nobody       = ^uint32(1)
	startTimeout = 5 * time.Second
	queryTimeout = 4 * time.Second
	setupTimeout = 30 * time.Second
	stopTimeout  = 3 * time.Second
)

// Process owns one child and both ends of the parent's private IPC channels.
// All methods are safe for concurrent use. A failed reload keeps the active
// engine. A transport failure is terminal and closes Done after reaping.
type Process struct {
	cmd       *exec.Cmd
	control   net.Conn
	packets   *packetPipe
	requestMu sync.Mutex
	latencyMu sync.Mutex
	running   atomic.Bool
	dropped   atomic.Bool

	once     sync.Once
	stopping chan struct{}
	failure  error // immutable after stopping closes
	done     chan struct{}
	waitErr  error // immutable after done closes
	drained  chan struct{}
}

// New is only for the root launch daemon. The child starts without elevated
// credentials. writePacket borrows its argument until return and must not
// synchronously call Close, which waits for the callback to finish.
func New(writePacket func([]byte) error) (*Process, error) {
	if runtime.GOOS != "darwin" || os.Getuid() != 0 || os.Geteuid() != 0 {
		return nil, errors.New("the approved macOS gateway service must start the worker")
	}
	path, err := os.Executable()
	if err != nil || !filepath.IsAbs(path) {
		return nil, errors.New("cannot locate the gateway executable")
	}
	return launch(workerCommand(path), writePacket)
}

func workerCommand(path string) *exec.Cmd {
	cmd := exec.Command(path, "--engine-worker")
	cmd.Dir = "/var/empty"
	// os/exec connects unused standard streams to /dev/null. In particular,
	// native libraries cannot write profiles or stack traces to daemon logs.
	cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=/var/empty", "TMPDIR=/var/empty", "GOTRACEBACK=none"}
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Credential: &syscall.Credential{Uid: nobody, Gid: nobody, Groups: []uint32{nobody}},
	}
	return cmd
}

// Use unnamed socket pairs, never a filesystem socket accessible to other
// processes. Protect the creation/CLOEXEC gap against concurrent fork/exec.
func socketPair() (*net.UnixConn, *os.File, error) {
	syscall.ForkLock.RLock()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err == nil {
		syscall.CloseOnExec(fds[0])
		syscall.CloseOnExec(fds[1])
	}
	syscall.ForkLock.RUnlock()
	if err != nil {
		return nil, nil, err
	}
	parent, err := takeStream(fds[0])
	if err != nil {
		_ = syscall.Close(fds[1])
		return nil, nil, err
	}
	return parent, os.NewFile(uintptr(fds[1]), "worker-child"), nil
}

// FileConn duplicates fd as a nonblocking, close-on-exec descriptor.
func takeStream(fd int) (*net.UnixConn, error) {
	f := os.NewFile(uintptr(fd), "worker-ipc")
	if f == nil {
		return nil, ErrProtocol
	}
	defer f.Close()
	conn, err := net.FileConn(f)
	if err != nil {
		return nil, err
	}
	u, ok := conn.(*net.UnixConn)
	if !ok || u.LocalAddr().Network() != "unix" || u.RemoteAddr() == nil {
		conn.Close()
		return nil, ErrProtocol
	}
	return u, nil
}

func launch(cmd *exec.Cmd, writePacket func([]byte) error) (*Process, error) {
	if writePacket == nil {
		return nil, errors.New("missing gateway packet writer")
	}
	control, childControl, err := socketPair()
	if err != nil {
		return nil, err
	}
	data, childData, err := socketPair()
	if err != nil {
		control.Close()
		childControl.Close()
		return nil, err
	}
	cmd.ExtraFiles = []*os.File{childControl, childData} // child fd 3 and 4
	err = cmd.Start()
	childControl.Close()
	childData.Close()
	if err != nil {
		control.Close()
		data.Close()
		return nil, err
	}
	p := &Process{
		cmd: cmd, control: control, packets: &packetPipe{Conn: data},
		stopping: make(chan struct{}), done: make(chan struct{}), drained: make(chan struct{}),
	}
	go func() {
		p.waitErr = cmd.Wait()
		p.finish(ErrExited)
		close(p.done)
	}()
	go func() {
		defer close(p.drained)
		err := p.packets.receive(func(packet []byte) {
			if p.terminal() == nil && writePacket(packet) != nil {
				// A single departed client need not take down the entire LAN.
				p.dropped.Store(true)
			}
		})
		p.finish(transportError(err))
	}()
	if _, err := p.request(hello, "", nil, startTimeout); err != nil {
		_ = p.Close()
		return nil, err
	}
	return p, nil
}

func transportError(err error) error {
	switch {
	case errors.Is(err, os.ErrDeadlineExceeded):
		return ErrTimeout
	case errors.Is(err, ErrProtocol), errors.Is(err, ErrTooLarge):
		return ErrProtocol
	default:
		return ErrExited
	}
}

func (p *Process) finish(err error) {
	p.once.Do(func() {
		p.failure = err
		close(p.stopping)
		p.control.Close()
		p.packets.Close()
		if err != nil {
			_ = p.cmd.Process.Kill()
		}
	})
}

func (p *Process) terminal() error {
	select {
	case <-p.stopping:
		if p.failure != nil {
			return p.failure
		}
		return net.ErrClosed
	default:
		return nil
	}
}

func (p *Process) request(op byte, config string, book *api.RouteBook, timeout time.Duration) ([]byte, error) {
	if len(config) > maxConfig {
		return nil, ErrTooLarge
	}
	var data []byte
	var err error
	if op == reloadTraced {
		data, err = encodeTraced(config, book)
		if err != nil {
			return nil, err
		}
	} else {
		data = []byte(config)
	}
	return p.exchange(op, data, timeout)
}

func (p *Process) exchange(op byte, data []byte, timeout time.Duration) ([]byte, error) {
	defer clear(data)
	p.requestMu.Lock()
	defer p.requestMu.Unlock()
	if err := p.terminal(); err != nil {
		return nil, err
	}
	err := p.control.SetDeadline(time.Now().Add(timeout))
	if err == nil {
		err = writeMessage(p.control, op, data)
	}
	var code byte
	var reply []byte
	if err == nil {
		var limit uint32
		if op == snapshot || op == readLatency {
			limit = maxSnapshot
		}
		code, reply, err = readMessage(p.control, limit)
	}
	if err != nil {
		p.finish(transportError(err))
		return nil, p.terminal()
	}
	switch {
	case code == success:
		if op == reload || op == reloadTraced {
			p.running.Store(true)
		}
		return reply, nil
	case code == rejected && (op == startLatency || op == readLatency) && len(reply) == 0:
		return nil, engine.ErrNotRunning
	case code == rejected && (op == check || op == reload || op == reloadTraced) && len(reply) == 0:
		return nil, ErrConfig
	case code == tooLarge && (op == snapshot || op == reloadTraced) && len(reply) == 0:
		return nil, ErrTooLarge
	default:
		p.finish(ErrProtocol)
		return nil, ErrProtocol
	}
}

func (p *Process) Check(config string) error {
	_, err := p.request(check, config, nil, setupTimeout)
	return err
}

func (p *Process) StartOrReload(config string) error {
	if err := prepareState(config); err != nil {
		return err
	}
	_, err := p.request(reload, config, nil, setupTimeout)
	return err
}

// StartTraced installs the configuration and its matching rule provenance in
// one command. A rejected command leaves the current engine active.
func (p *Process) StartTraced(config string, book *api.RouteBook) error {
	if err := prepareState(config); err != nil {
		return err
	}
	_, err := p.request(reloadTraced, config, book, setupTimeout)
	return err
}

// Input confirms delivery to the worker's packet stream. The worker does
// not round-trip a management message for every packet.
func (p *Process) Input(packet []byte) error {
	if err := p.terminal(); err != nil {
		return err
	}
	if !p.running.Load() {
		return engine.ErrNotRunning
	}
	if err := p.packets.send(packet); err != nil {
		if errors.Is(err, engine.ErrInvalidPacket) {
			return err
		}
		p.finish(transportError(err))
		return p.terminal()
	}
	return nil
}

func (p *Process) Snapshot() *api.Traffic {
	data, err := p.request(snapshot, "", nil, queryTimeout)
	if err != nil {
		return &api.Traffic{LastError: err.Error()}
	}
	var result api.Traffic
	opts := proto.UnmarshalOptions{RecursionLimit: 8, DiscardUnknown: true}
	if err := opts.Unmarshal(data, &result); err != nil {
		p.finish(ErrProtocol)
		return &api.Traffic{LastError: ErrProtocol.Error()}
	}
	// A configuration error from a library can contain the original input.
	if result.LastError != "" {
		result.LastError = errCore.Error()
	}
	if p.dropped.Swap(false) && result.LastError == "" {
		result.LastError = errForward.Error()
	}
	return &result
}

// Done closes after the child is reaped, including unexpected exits.
func (p *Process) Done() <-chan struct{} { return p.done }

// Close also interrupts an in-flight command. EOF asks the worker to release
// its resources. A hung worker must not block a daemon restart indefinitely.
func (p *Process) Close() error {
	p.finish(nil)
	timer := time.NewTimer(stopTimeout)
	defer timer.Stop()
	select {
	case <-p.done:
	case <-timer.C:
		_ = p.cmd.Process.Kill()
		select {
		case <-p.done:
		case <-time.After(stopTimeout):
		}
		return ErrTimeout
	}
	select {
	case <-p.drained:
	case <-timer.C:
		return ErrTimeout
	}
	if p.failure != nil {
		return p.failure
	}
	if p.waitErr != nil {
		return ErrExited
	}
	return nil
}
