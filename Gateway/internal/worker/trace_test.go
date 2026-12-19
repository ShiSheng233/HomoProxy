package worker

import (
	"bytes"
	"encoding/binary"
	"errors"
	"strings"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"google.golang.org/protobuf/proto"
)

// The ordinary echo engine intentionally lacks StartTraced. The trace
// fixture adds just enough behaviour to prove the child received both
// messages together, with rule order and manual group choices intact.
type traceEcho struct {
	*echoEngine
	book *api.RouteBook
}

func traceFixture() *api.RouteBook {
	return &api.RouteBook{
		Rules: []*api.RuleSource{
			{Kind: "device", Number: 7, Mac: "02:11:22:33:44:55", Match: "domain_suffix", Value: "media.invalid"},
			{Kind: "profile", Number: 2, Match: "ip_cidr", Value: "192.0.2.0/24"},
		},
		Manual: map[string]string{"家庭": "media", "media": "B"},
		Neighbors: map[string]string{
			"192.168.1.20": "02:11:22:33:44:55",
			"2001:db8::20": "02:11:22:33:44:55",
		},
	}
}

func (e *traceEcho) StartTraced(config string, book *api.RouteBook) error {
	if strings.TrimRight(config, " ") != "valid" || book == nil {
		e.failed.Store(true)
		return errors.New(secret)
	}
	e.failed.Store(false)
	e.book = book
	e.active.Store(true)
	return nil
}

func (e *traceEcho) StartOrReload(config string) error {
	if err := e.echoEngine.StartOrReload(config); err != nil {
		return err
	}
	e.book = nil
	return nil
}

func (e *traceEcho) Snapshot() engine.Snapshot {
	s := e.echoEngine.Snapshot()
	if e.book != nil {
		switch {
		case proto.Equal(e.book, traceFixture()):
			s.CurrentNode = e.book.Manual[e.book.Manual["家庭"]]
			s.Connections = []engine.Connection{{
				ID: 9, Network: "tcp", Outbound: s.CurrentNode,
				Trace: &api.RouteTrace{
					Index: 1, Rule: e.book.Rules[0], FinalType: "socks",
					Hops: []*api.RouteHop{
						{Type: "selector", Tag: "家庭", Selected: e.book.Manual["家庭"], Reason: "manual"},
						{Type: "selector", Tag: "media", Selected: e.book.Manual["media"], Reason: "manual"},
					},
				},
			}}
		case proto.Size(e.book) == maxRouteBook:
			s.CurrentNode = "at-limit"
		case proto.Size(e.book) == 0:
			s.CurrentNode = "empty"
		default:
			s.CurrentNode = "unexpected"
		}
	}
	return s
}

func TestTracedWorkerTransaction(t *testing.T) {
	replies := make(chan []byte, 1)
	p := offline(t, "trace", func(packet []byte) error { replies <- bytes.Clone(packet); return nil })
	book := traceFixture()
	if err := p.StartTraced("valid", book); err != nil {
		t.Fatal(err)
	}
	book.Rules[0].Number = 999
	book.Manual["media"] = "A"
	delete(book.Neighbors, "192.168.1.20")
	got := p.Snapshot()
	if !got.Running || got.CurrentNode != "B" || got.LastError != "" || len(got.Connections) != 1 {
		t.Fatal("rule order, source metadata or nested manual selection did not reach the child")
	}
	trace := got.Connections[0].GetTrace()
	if trace.GetIndex() != 1 || !proto.Equal(trace.GetRule(), traceFixture().Rules[0]) ||
		trace.GetFinalType() != "socks" || len(trace.GetHops()) != 2 ||
		trace.Hops[0].Selected != trace.Hops[1].Tag || trace.Hops[1].Selected != "B" || trace.Hops[1].Reason != "manual" {
		t.Fatal("the matched rule or policy chain did not survive the return trip")
	}
	if err := p.StartTraced(secret, traceFixture()); !errors.Is(err, ErrConfig) || strings.Contains(err.Error(), secret) {
		t.Fatal("worker rejection was ignored or leaked the profile")
	}
	if got := p.Snapshot(); !got.Running || got.CurrentNode != "B" || got.LastError != errCore.Error() {
		t.Fatal("failed traced update changed the active policy or exposed its error")
	}
	packet := testPacket(true, 1280, 3)
	if err := p.Input(packet); err != nil {
		t.Fatal(err)
	}
	select {
	case reply := <-replies:
		if !bytes.Equal(reply, packet) {
			t.Fatal("traced reload altered the data channel")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the previous engine stopped forwarding")
	}
	if p.StartTraced("valid", &api.RouteBook{}) != nil || p.Snapshot().CurrentNode != "empty" {
		t.Fatal("an explicit empty rule book must replace the old one")
	}
	if p.StartOrReload("valid") != nil || p.Snapshot().CurrentNode != "sample" || len(p.Snapshot().Connections) != 0 {
		t.Fatal("ordinary reload retained stale rule information")
	}
}

func TestTracedRequestLimits(t *testing.T) {
	p := offline(t, "trace", func([]byte) error { return nil })
	// Both the enclosing rule and its string use a one-byte tag and a
	// four-byte encoded size at this boundary.
	book := &api.RouteBook{Rules: []*api.RuleSource{{Value: strings.Repeat("a", maxRouteBook-10)}}}
	config := "valid" + strings.Repeat(" ", maxConfig-len("valid"))
	if proto.Size(book) != maxRouteBook || proto.Size(&api.TracedConfig{Config: config, Book: book}) != maxTraced {
		t.Fatal("incorrect maximum-size fixture")
	}
	if err := p.StartTraced(config, book); err != nil || p.Snapshot().CurrentNode != "at-limit" {
		t.Fatalf("full-size configuration and rule book rejected: %v", err)
	}
	if err := p.StartTraced(config+" ", traceFixture()); !errors.Is(err, ErrTooLarge) {
		t.Fatal("oversized configuration accepted")
	}
	book.Rules[0].Value += "a"
	if err := p.StartTraced("valid", book); !errors.Is(err, ErrTooLarge) {
		t.Fatal("oversized rule book accepted")
	}
	if !errors.Is(p.StartTraced("valid", nil), ErrConfig) || !errors.Is(p.StartTraced("", traceFixture()), ErrConfig) ||
		!errors.Is(p.StartTraced("valid\xff", traceFixture()), ErrConfig) {
		t.Fatal("missing or invalid configuration accepted")
	}
	if got := p.Snapshot(); !got.Running || got.CurrentNode != "at-limit" {
		t.Fatal("invalid input disturbed a working engine")
	}
	for op, size := range map[byte]uint32{reloadTraced: maxTraced + 1, reload: maxConfig + 1, check: maxConfig + 1, snapshot: 1} {
		var header [5]byte
		header[0] = op
		binary.BigEndian.PutUint32(header[1:], size)
		if _, _, err := readBounded(bytes.NewReader(header[:]), requestLimit); !errors.Is(err, ErrTooLarge) {
			t.Fatalf("operation %d did not check size before allocation", op)
		}
	}
}

func TestTracedChildRejectsMalformedFrames(t *testing.T) {
	p := offline(t, "trace", func([]byte) error { return nil })
	if err := p.StartTraced("valid", traceFixture()); err != nil {
		t.Fatal(err)
	}
	// Bypass the parent's preflight checks. This is a private offline
	// fixture with one writer, using only its inherited local stream.
	send := func(data []byte, want byte) {
		t.Helper()
		defer clear(data)
		if err := p.control.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
			t.Fatal(err)
		}
		if err := writeMessage(p.control, reloadTraced, data); err != nil {
			t.Fatal(err)
		}
		if code, _, err := readMessage(p.control, 0); err != nil || code != want {
			t.Fatalf("expected bounded rejection %d, received %d (%v)", want, code, err)
		}
	}
	for _, body := range [][]byte{
		nil, {0xff}, {0x0a, 9, 'v'}, {0x12, 0}, {0x0a, 1, 'v'},
		{0x0a, 1, 'v', 0x12, 1, 0xff},         // invalid nested book
		{0x0a, 1, 0xff, 0x12, 0},              // invalid UTF-8
		{0x0a, 1, 'v', 0x12, 0, 0x12, 0},      // duplicate book
		{0x0a, 1, 'v', 0x0a, 1, 'v', 0x12, 0}, // duplicate configuration
	} {
		send(body, rejected)
	}
	for _, change := range []*api.TracedConfig{
		{Config: strings.Repeat("x", maxConfig+1), Book: &api.RouteBook{}},
		{Config: "valid", Book: &api.RouteBook{Rules: []*api.RuleSource{{Value: strings.Repeat("x", maxRouteBook)}}}},
	} {
		body, err := proto.Marshal(change)
		if err != nil {
			t.Fatal(err)
		}
		send(body, tooLarge)
	}
	if s := p.Snapshot(); !s.Running || s.CurrentNode != "B" || s.LastError != "" {
		t.Fatal("bad wire data reached the engine")
	}
}

func TestTracedUnsupportedAndCrash(t *testing.T) {
	write := func([]byte) error { return nil }
	p := offline(t, "echo", write)
	if err := p.StartTraced("valid", traceFixture()); !errors.Is(err, ErrConfig) || p.Snapshot().Running {
		t.Fatal("unsupported engine silently started without tracing")
	}
	if err := p.StartOrReload("valid"); err != nil || !p.Snapshot().Running {
		t.Fatal("ordinary startup failed after unsupported tracing request")
	}
	crash := offline(t, "exit", write)
	if err := crash.StartTraced(secret, traceFixture()); !errors.Is(err, ErrExited) {
		t.Fatalf("worker crash was not detected: %v", err)
	}
	select {
	case <-crash.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("crashed worker not reaped")
	}
}
