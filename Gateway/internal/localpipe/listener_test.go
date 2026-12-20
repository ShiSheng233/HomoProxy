package localpipe

import (
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Only an in-memory replacement for the XPC handoff. Do not open a socket,
// look up an identity, or register a Mach service in these tests.
func TestPacketServiceName(t *testing.T) {
	if name, err := serviceName("ABC1234567"); err != nil || name != "ABC1234567.dev.shisheng.homoproxy.packets" {
		t.Fatalf("unexpected service name %q: %v", name, err)
	}
	for _, team := range []string{"", "A123", "01234567890", "abc1234567", "ABC.234567", "ABC\x00234567"} {
		if _, err := serviceName(team); err == nil {
			t.Fatalf("accepted invalid signing team %q", team)
		}
	}
}

func TestHandoffFailure(t *testing.T) {
	if _, err := Listen(nil); err == nil {
		t.Fatal("missing handler accepted")
	}
	if l, err := listen(func(net.Conn) { t.Error("unexpected peer") },
		func(func(net.Conn)) (func(), error) { return nil, errUnavailable }); l != nil || !errors.Is(err, errUnavailable) {
		t.Fatal("listener setup failure was hidden")
	}
}

func TestHandoffLifetime(t *testing.T) {
	var handoff func(net.Conn)
	var stops atomic.Int32
	accepted := make(chan net.Conn, 2)
	l, err := listen(func(c net.Conn) { accepted <- c }, func(f func(net.Conn)) (func(), error) {
		handoff = f
		return func() { stops.Add(1) }, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	local, remote := net.Pipe()
	defer local.Close()
	defer remote.Close()
	handoff(local)
	select {
	case c := <-accepted:
		if c != local {
			t.Fatal("wrong connection handed over")
		}
	case <-time.After(time.Second):
		t.Fatal("no handoff")
	}
	var closers sync.WaitGroup
	for range 16 {
		closers.Go(func() { _ = l.Close() })
	}
	closers.Wait()
	if stops.Load() != 1 {
		t.Fatal("listener not stopped exactly once")
	}
	_ = remote.SetDeadline(time.Now().Add(time.Second))
	go func() { _, _ = local.Write([]byte{1}) }()
	var b [1]byte
	if _, err := io.ReadFull(remote, b[:]); err != nil || b[0] != 1 {
		t.Fatal("closing the listener interrupted an accepted connection")
	}
	late, other := net.Pipe()
	defer late.Close()
	defer other.Close()
	_ = other.SetDeadline(time.Now().Add(time.Second))
	handoff(late)
	if _, err := other.Read(b[:]); !errors.Is(err, io.EOF) {
		t.Fatal("a late handoff survived shutdown")
	}
}
