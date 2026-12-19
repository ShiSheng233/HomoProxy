package control

import (
	"bytes"
	"maps"
	"strings"
	"sync"
	"testing"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"google.golang.org/protobuf/proto"
)

func TestRPCManagedGatewayUsesDynamicRulesButMacDoesNot(t *testing.T) {
	f := rpcNewFixture(t)
	draft := rpcDraft()
	draft.Config.Devices[rpcDevice].Outbound = "alternate"
	// There are no leases or observed clients yet. Apply must still verify
	// the actual device rule the gateway will execute on the first packet.
	s := f.apply(draft)
	checked := f.lab.lastCheck.Load()
	if checked == nil || !strings.Contains(*checked, `"source_mac_address":["`+rpcDevice+`"]`) ||
		!strings.Contains(*checked, `"find_neighbor":true`) {
		t.Fatal("gateway preflight omitted the configured device rule")
	}
	f.action(s.Revision, pb.Action_START, false)
	if status := f.tick(4); !status.Traffic.GetRunning() {
		t.Fatal("unable to start the simulated gateway")
	}
	worker := f.lab.current.Load()
	if worker == nil || len(worker.book.Load().GetNeighbors()) != 0 {
		t.Fatal("a static reservation was presented as a learned source")
	}
	f.service.mu.Lock()
	active := f.service.live
	f.service.mu.Unlock()
	mac, err := lan.ParseMAC(rpcDevice)
	if err != nil {
		t.Fatal(err)
	}
	ip := sessIP(draft.Config.Devices[rpcDevice].Fixed)
	frame := sessFrame(t, mac, active.link.MAC(), ip, sessIP("203.0.113.11"), 46010, 443, true, nil)
	result := active.lan.Handle(frame, f.lab.now())
	if len(result.IP) == 0 {
		t.Fatal("fixture client was not admitted")
	}
	active.send(datagram{packet: result.IP, mac: result.Source, version: active.version.Load()})
	if f.lab.current.Load() != worker || worker.book.Load().GetNeighbors()[ip.String()] != rpcDevice {
		t.Fatal("configured device did not become a live neighbor on the original worker")
	}
	local, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || len(local.GetBook().GetNeighbors()) != 0 || strings.Contains(local.Config, rpcDevice) ||
		strings.Contains(local.Config, `"find_neighbor":true`) {
		t.Fatal("LAN identities leaked into the Mac's local profile")
	}
}

func TestSessionPendingNeighborIsNotVisibleOnReplyPath(t *testing.T) {
	s, l := sessReady(t, sessChange(), sessLease())
	worker := sessCurrent(s)
	ip, dest := sessIP("192.168.73.67"), sessIP("198.51.100.9")
	packet := sessFrame(t, sessB, sessVM, ip, dest, 55990, 443, true, nil)
	reply := sessFrame(t, sessVM, sessB, dest, ip, 443, 55990, true, nil)
	pending := sessQueue(t, s, packet)
	entered, resume, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	unblock := sync.OnceFunc(func() { close(resume) })
	defer unblock()
	worker.startHook = func() { close(entered); <-resume }
	go func() { defer close(done); s.send(pending) }()
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("the existing worker did not receive a neighbor update")
	}
	if err := worker.write(reply[14:]); err != nil || len(l.frames) != 0 || len(worker.in) != 0 {
		t.Fatal("pending address forwarded before the worker acknowledged it")
	}
	// The real packet clock should still be able to renew unrelated leases.
	renew := sessRenew(t)
	renewed := make(chan bool, 1)
	go func() { renewed <- s.handle(renew) }()
	select {
	case ok := <-renewed:
		if !ok {
			t.Fatal("DHCP stopped while applying the neighbor table")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("DHCP blocked behind the in-place update")
	}
	sessExpectACK(t, l)
	unblock()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("in-place update did not complete")
	}
	sessExpectInput(t, worker, packet[14:])
	l.reset()
	if err := worker.write(reply[14:]); err != nil || len(l.frames) != 1 || !bytes.Equal(l.frames[0], reply) {
		t.Fatal("reply route was not published after the acknowledged update")
	}
}

func TestSessionNewNeighborsKeepExistingTCPAndUDP(t *testing.T) {
	s, l := sessReady(t, sessChange(), sessLease())
	worker := sessCurrent(s)
	original := worker.config
	v4dest := sessIP("198.51.100.7")
	v6dest := sessIP("2001:db8:ff::7")
	client6 := sessIP("2001:db8:73::71")
	second := sessIP("192.168.73.72")
	expected := map[string]string{sessAIP.String(): sessA.String()}
	exchanges := func() {
		t.Helper()
		// Reuse the original source ports and the original worker's reply
		// callback after each change. A replaced worker cannot pass this.
		for _, tcp := range []bool{true, false} {
			frame := sessFrame(t, sessA, sessVM, sessAIP, v4dest, 45800, 443, tcp, nil)
			s.send(sessQueue(t, s, frame))
			sessExpectInput(t, worker, frame[14:])
			reply := sessFrame(t, sessVM, sessA, v4dest, sessAIP, 443, 45800, tcp, nil)
			l.reset()
			if err := worker.write(reply[14:]); err != nil || len(l.frames) != 1 || !bytes.Equal(reply, l.frames[0]) {
				t.Fatal("existing connection lost its original return path")
			}
		}
	}
	exchanges()
	for step, frame := range [][]byte{
		sessFrame(t, sessA, sessVM, client6, v6dest, 45801, 443, true, nil),
		sessFrame(t, sessB, sessVM, second, v4dest, 45802, 443, false, nil),
	} {
		packet := sessQueue(t, s, frame)
		src := endpoint(packet.packet, false)
		expected[src.String()] = packet.mac.String()
		s.send(packet)
		if sessCurrent(s) != worker || worker.closeCount.Load() != 0 || worker.config != original || l.starts.Load() != 1 {
			t.Fatal("an additive neighbor change replaced the worker or recompiled the route structure")
		}
		if !maps.Equal(worker.book.GetNeighbors(), expected) || worker.updates.Load() != int32(2+step) {
			t.Fatal("the worker did not receive the complete table exactly once")
		}
		sessExpectInput(t, worker, frame[14:])
		sessCheckRule(t, worker, sessAIP, "blue")
		sessCheckRule(t, worker, client6, "blue")
		if step == 1 {
			sessCheckRule(t, worker, second, "green")
		}
		exchanges()
	}
	if worker.updates.Load() != 3 {
		t.Fatal("ordinary packets reinstalled an unchanged table")
	}
}

func TestSessionRejectedNeighborUpdateIsNotPublished(t *testing.T) {
	s, l := sessReady(t, sessChange(), sessLease())
	worker := sessCurrent(s)
	dst := sessIP("203.0.113.81")
	newIP := sessIP("192.168.73.63")
	existing := sessFrame(t, sessA, sessVM, sessAIP, dst, 42000, 443, true, nil)
	newPacket := sessFrame(t, sessB, sessVM, newIP, dst, 42001, 443, false, nil)
	s.send(sessQueue(t, s, existing))
	sessExpectInput(t, worker, existing[14:])
	oldBook := proto.CloneOf(worker.book)
	worker.reject = true
	s.send(sessQueue(t, s, newPacket))
	if _, fault := s.traffic(); fault != errNeighborUpdate.Error() || sessCurrent(s) != worker ||
		!proto.Equal(worker.book, oldBook) || !proto.Equal(s.current.book, oldBook) ||
		(*s.current.routes.Load())[newIP].Valid() || len(worker.in) != 0 {
		t.Fatal("worker rejection leaked the new source into input, reverse routes or provenance")
	}
	late := sessFrame(t, sessVM, sessB, dst, newIP, 443, 42001, false, nil)
	l.reset()
	if err := worker.write(late[14:]); err != nil || len(l.frames) != 0 {
		t.Fatal("worker could deliver a reply for an unaccepted address")
	}
	worker.reject = false
	l.clock.Add(int64(3*time.Second - time.Millisecond))
	s.send(sessQueue(t, s, newPacket))
	if worker.updates.Load() != 2 || len(worker.in) != 0 {
		t.Fatal("unmapped source bypassed retry backoff")
	}
	s.send(sessQueue(t, s, existing))
	sessExpectInput(t, worker, existing[14:])
	l.clock.Add(int64(time.Millisecond))
	s.send(sessQueue(t, s, newPacket))
	sessExpectInput(t, worker, newPacket[14:])
	if _, fault := s.traffic(); fault != "" || worker.updates.Load() != 3 || l.starts.Load() != 1 {
		t.Fatal("retry did not recover the old worker at the expected boundary")
	}
	sessCheckRule(t, worker, newIP, "green")
	if err := worker.write(late[14:]); err != nil || len(l.frames) != 1 || !bytes.Equal(l.frames[0], late) {
		t.Fatal("successful retry did not publish the return path")
	}
}

func TestSessionPlainAddressAdditionSkipsWorkerUpdate(t *testing.T) {
	cfg := sessChange()
	for _, item := range cfg.Config.Devices {
		item.Outbound = ""
	}
	s, l := sessReady(t, cfg, lan.State{})
	worker := sessCurrent(s)
	frame := sessFrame(t, sessA, sessVM, sessAIP, sessIP("192.0.2.4"), 49000, 443, true, nil)
	s.send(sessQueue(t, s, frame))
	sessExpectInput(t, worker, frame[14:])
	if l.starts.Load() != 1 || worker.updates.Load() != 1 || len(worker.book.GetNeighbors()) != 0 ||
		(*s.current.routes.Load())[sessAIP] != sessA {
		t.Fatal("plain forwarding needs a return route but no worker metadata")
	}
}
