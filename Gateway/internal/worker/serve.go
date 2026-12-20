package worker

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"runtime"
	"sync/atomic"
	"syscall"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"dev.shisheng.homoproxy/gateway/internal/wire"
	"google.golang.org/protobuf/proto"
)

func isolated(uid, euid, gid, egid int, groups []int) bool {
	if uint32(uid) != nobody || uint32(euid) != nobody || uint32(gid) != nobody || uint32(egid) != nobody {
		return false
	}
	// Some systems report the primary group in getgroups as well.
	return len(groups) == 0 || (len(groups) == 1 && uint32(groups[0]) == nobody)
}

// Serve is the executable's --engine-worker entry point. Fail closed before
// reading profiles if exec did not install the exact unprivileged identity.
// Return an exit code so that only main owns the call to os.Exit.
func Serve() int {
	groups, err := os.Getgroups()
	if runtime.GOOS != "darwin" || err != nil ||
		!isolated(os.Getuid(), os.Geteuid(), os.Getgid(), os.Getegid(), groups) {
		return 77
	}
	if syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{}) != nil {
		return 77
	}
	control, packets, err := inheritedStreams()
	if err != nil {
		return 74
	}
	core := engine.NewWorker(func(packet []byte) error {
		err := packets.send(packet)
		if err != nil && !errors.Is(err, engine.ErrInvalidPacket) {
			// A partial stream write can never be retried as a new frame.
			packets.Close()
		}
		return err
	}, tailscaleDirectories)
	if err := serve(control, packets, core, engine.Check); err != nil {
		return 1
	}
	return 0
}

func inheritedStreams() (*net.UnixConn, *packetPipe, error) {
	control, err := takeStream(3)
	if err != nil {
		return nil, nil, err
	}
	data, err := takeStream(4)
	if err != nil {
		control.Close()
		return nil, nil, err
	}
	return control, &packetPipe{Conn: data}, nil
}

type packetEngine interface {
	StartOrReload(string) error
	Input([]byte) error
	Snapshot() engine.Snapshot
	TestLatency(context.Context, *pb.LatencyRequest) (*pb.LatencyReply, error)
	Close() error
}

// The packet reader stays live during a configuration check or a reload.
// Either channel closing releases both. No command exposes arbitrary
// descriptors, filenames, environment variables or executable arguments.
func serve(control net.Conn, packets *packetPipe, core packetEngine, validate func(string) error) error {
	var dropped atomic.Bool
	readerDone := make(chan error, 1)
	go func() {
		err := packets.receive(func(packet []byte) {
			if core.Input(packet) != nil {
				dropped.Store(true)
			}
		})
		control.Close()
		readerDone <- err
	}()
	err := commands(control, core, validate, &dropped)
	control.Close()
	packets.Close()
	readErr := <-readerDone
	return errors.Join(unexpected(err), unexpected(readErr), core.Close())
}

func unexpected(err error) error {
	if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
		return nil
	}
	return err
}

func commands(c net.Conn, core packetEngine, validate func(string) error, dropped *atomic.Bool) error {
	greeted := false
	var probes latencyJob
	defer probes.stop()
	for {
		op, body, err := readBounded(c, requestLimit)
		if err != nil {
			return err
		}
		if !greeted && op != hello {
			clear(body)
			return ErrProtocol
		}
		var reply []byte
		code := success
		if op == reload || op == reloadTraced {
			probes.stop()
		}
		switch {
		case op == hello && !greeted && len(body) == 0:
			greeted = true
		case op == startLatency:
			code = probes.start(core, body)
		case op == readLatency:
			reply, code = probes.read()
		case op == cancelLatency:
			probes.stop()
		case op == check || op == reload:
			apply := validate
			if op == reload {
				apply = core.StartOrReload
			}
			if len(body) == 0 || apply(string(body)) != nil {
				code = rejected // do not transmit a library's raw error
			}
		case op == reloadTraced:
			code = applyTraced(core, body)
		case op == snapshot && len(body) == 0:
			s := core.Snapshot()
			if s.LastError != "" || dropped.Swap(false) {
				s.LastError = errCore.Error()
			}
			stats := wire.Traffic(s)
			if proto.Size(stats) > maxSnapshot {
				code = tooLarge
			} else if reply, err = proto.Marshal(stats); err != nil {
				return ErrProtocol
			}
		default:
			clear(body)
			return ErrProtocol
		}
		clear(body)
		if err := c.SetWriteDeadline(time.Now().Add(queryTimeout)); err != nil {
			return err
		}
		if err := writeMessage(c, code, reply); err != nil {
			return err
		}
	}
}
