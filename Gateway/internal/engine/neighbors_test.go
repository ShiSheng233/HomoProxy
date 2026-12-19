//go:build with_gvisor

package engine

import (
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	"google.golang.org/protobuf/proto"
)

const (
	clientA = "02:00:00:00:00:10"
	clientB = "02:00:00:00:00:11"
)

func neighborConfig() string {
	return strings.NewReplacer(
		`"route":{`, `"route":{"find_neighbor":true,`,
		`"source_ip_cidr":["192.168.1.11/32","fd00:1::11/128"]`, `"source_mac_address":["`+clientB+`"]`,
	).Replace(fixtureConfig)
}

func neighborBook() *api.RouteBook {
	return &api.RouteBook{
		Rules:     []*api.RuleSource{{Kind: "builtin"}, {Kind: "device", Mac: clientB}},
		Neighbors: map[string]string{"192.168.1.10": clientA},
	}
}

func TestNeighborsPreserveTCPAndApplyMACBeforeFirstPacket(t *testing.T) {
	f := newFixture(t)
	config, book := neighborConfig(), neighborBook()
	if err := f.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	first := f.active.Load()
	resolver := first.core.Router().NeighborResolver()
	if resolver == nil || first.platform.neighbors.listener == nil {
		t.Fatal("isolated platform resolver was not registered")
	}
	if mac, ok := resolver.LookupMAC(netip.MustParseAddr("192.168.1.10")); !ok || mac.String() != clientA {
		t.Fatal("initial table was not available on startup")
	}
	stream := f.dial(t, "tcp", "192.168.1.10", "203.0.113.8", 9000)
	echo(t, stream, []byte("old household stream"))
	if f.Snapshot().Connections[0].Outbound != "alpha" {
		t.Fatal("wrong initial route")
	}
	checkDevice := func(network, src, dst string, port uint16) {
		t.Helper()
		echo(t, f.dial(t, network, src, dst, port), []byte("new device"))
		c := f.Snapshot().Connections[0]
		if c.Network != network || c.Source != src || c.Outbound != "beta" ||
			c.Trace.GetIndex() != 2 || c.Trace.GetRule().GetMac() != clientB {
			t.Fatalf("first packet missed the device rule: %+v", c)
		}
	}
	book.Neighbors["192.168.1.11"] = clientB
	if err := f.StartTraced(config, book); err != nil || f.active.Load() != first {
		t.Fatalf("new IPv4 address replaced a live instance: %v", err)
	}
	checkDevice("udp", "192.168.1.11", "203.0.113.9", 9001)
	book.Neighbors["2001:db8:45::abcd"] = clientB
	if err := f.StartTraced(config, book); err != nil || f.active.Load() != first {
		t.Fatalf("new IPv6 privacy address replaced a live instance: %v", err)
	}
	checkDevice("tcp", "2001:db8:45::abcd", "2001:db8::9", 9002)
	echo(t, stream, []byte("still connected"))

	next := strings.Replace(config, `"default":"alpha"`, `"default":"beta"`, 1)
	book.Manual = map[string]string{"proxy": "beta"}
	book.Neighbors["fd00:1::11"] = clientB
	if err := f.StartTraced(next, book); err != nil || f.active.Load() != first {
		t.Fatalf("manual selector changed the packet engine: %v", err)
	}
	checkDevice("udp", "fd00:1::11", "2001:db8::9", 9003)
	echo(t, f.dial(t, "tcp", "192.168.1.10", "203.0.113.8", 9004), []byte("new selection"))
	echo(t, stream, []byte("old stream after selection"))
	records := f.Snapshot().Connections
	last := records[len(records)-1]
	if !last.Active || last.Outbound != "alpha" || records[0].Outbound != "beta" ||
		len(records[0].Trace.Hops) != 1 || records[0].Trace.Hops[0].Reason != "manual" {
		t.Fatal("active sessions did not keep their original choices")
	}
	if err := f.Select("proxy", "alpha"); err != nil {
		t.Fatal(err)
	}
	checkDevice("tcp", "192.168.1.11", "203.0.113.9", 9005)
	// A full replacement also needs to register the initial table again.
	if err := f.StartTraced(strings.Replace(next, "1500", "1400", 1), book); err != nil || f.active.Load() == first {
		t.Fatalf("cannot replace gateway: %v", err)
	}
	if first.platform.neighbors.listener != nil {
		t.Fatal("retired instance retained a live listener")
	}
	checkDevice("udp", "192.168.1.11", "203.0.113.9", 9006)
}

func TestNeighborsRejectMissingAndUntrustedSources(t *testing.T) {
	f := newFixture(t)
	config, book := neighborConfig(), neighborBook()
	if err := f.StartOrReload(config); err == nil {
		t.Fatal("missing route book accepted")
	}
	if err := f.StartTraced(fixtureConfig, book); err == nil {
		t.Fatal("ordinary profile silently ignored an unexpected table")
	}
	clear(book.Neighbors)
	if err := f.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	core := f.active.Load()
	// This source encodes clientB's MAC. The upstream resolver can infer
	// that MAC even without any known entries, so ingress must reject it.
	src := netip.MustParseAddr("2001:db8::ff:fe00:11")
	if mac, ok := core.core.Router().NeighborResolver().LookupMAC(src); !ok || mac.String() != clientB {
		t.Fatal("fixture did not exercise EUI-64 inference")
	}
	v6 := make([]byte, 40)
	v6[0], v6[6], v6[7] = 0x60, 59, 64
	copy(v6[8:24], src.AsSlice())
	copy(v6[24:], netip.MustParseAddr("2001:db8::8").AsSlice())
	v4 := []byte{0x45, 0, 0, 20, 0, 0, 0, 0, 64, 1, 0, 0, 192, 168, 1, 10, 203, 0, 113, 8}
	for _, packet := range [][]byte{v4, v6} {
		if err := f.Input(packet); !errors.Is(err, ErrInvalidPacket) {
			t.Fatal("unknown address admitted to an empty table")
		}
	}
	book.Neighbors["192.168.1.10"], book.Neighbors[src.String()] = clientA, clientA
	if err := f.StartTraced(config, book); err != nil || f.active.Load() != core {
		t.Fatalf("first registration required a restart: %v", err)
	}
	clear(book.Neighbors)
	for _, packet := range [][]byte{v4, v6} {
		if err := f.Input(packet); err != nil {
			t.Fatalf("registered source not admitted: %v", err)
		}
	}
	echo(t, f.dial(t, "udp", src.String(), "2001:db8::8", 8888), []byte("explicit owner"))
	if f.Snapshot().Connections[0].Outbound != "alpha" {
		t.Fatal("EUI-64 inference superseded the trusted Ethernet identity")
	}
	if err := f.StartTraced(config, book); err == nil {
		t.Fatal("empty replacement dropped live ownership")
	}
}

func TestNeighborsRefuseInvalidUpdatesAtomically(t *testing.T) {
	f := newFixture(t)
	config, book := neighborConfig(), neighborBook()
	book.Neighbors["fd00:1::10"] = clientA
	if err := f.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	first := f.active.Load()
	stream := f.dial(t, "tcp", "192.168.1.10", "203.0.113.8", 9000)
	echo(t, stream, []byte("assigned"))
	next := strings.Replace(config, `"default":"alpha"`, `"default":"beta"`, 1)
	reject := func(candidate *api.RouteBook) {
		t.Helper()
		for _, raw := range []string{config, next} {
			if err := f.StartTraced(raw, candidate); err == nil ||
				f.active.Load() != first || first.config != config || f.Snapshot().CurrentNode != "alpha" {
				t.Fatal("bad table changed the active configuration or selector")
			}
		}
	}
	reject(nil)
	missing := proto.CloneOf(book)
	delete(missing.Neighbors, "192.168.1.10")
	reject(missing)
	for _, ip := range []string{
		"", "192.168.1.10", "fd00:1::10", "fd00:1:0:0::10", "FD00:1::10", "::ffff:192.168.1.10",
		"192.168.1.0", "192.168.1.2", "192.168.1.255", "198.51.100.10", "fd00:1::2",
		"0.0.0.0", "127.0.0.1", "fe80::1", "fd00:1::1%en0", "ff02::1",
	} {
		candidate := proto.CloneOf(book)
		candidate.Neighbors[ip] = clientB
		candidate.Neighbors["192.168.1.12"] = clientB
		reject(candidate)
	}
	for _, mac := range []string{"", "00:00:00:00:00:00", "01:00:00:00:00:10", "02:00:00:00:00:FF", "02-00-00-00-00-11", "02:00:00:00:00:00:00:11"} {
		candidate := proto.CloneOf(book)
		candidate.Neighbors["192.168.1.12"] = mac
		reject(candidate)
	}
	badBook := proto.CloneOf(book)
	badBook.Neighbors["192.168.1.12"] = clientB
	badBook.Rules = nil
	reject(badBook)
	resolver := first.core.Router().NeighborResolver()
	if _, ok := resolver.LookupMAC(netip.MustParseAddr("192.168.1.12")); ok {
		t.Fatal("part of a rejected table leaked to the active resolver")
	}
	if mac, ok := resolver.LookupMAC(netip.MustParseAddr("192.168.1.10")); !ok || mac.String() != clientA {
		t.Fatal("failed update replaced previous owner")
	}
	echo(t, stream, []byte("still assigned"))
}

func TestNeighborsNeverReadSystemOrMacTunnel(t *testing.T) {
	if !(&platform{}).UsePlatformNeighborResolver() {
		t.Fatal("operating system neighbor lookup enabled")
	}
	local := newPacketFixture(t, NewPacketFlow, fixtureConfig)
	if err := local.StartTraced(neighborConfig(), neighborBook()); err == nil {
		t.Fatal("Mac tunnel accepted household device rules")
	}
	f := newFixture(t)
	config := strings.Replace(neighborConfig(), `,"final":"static"`,
		`,"final":"static","rules":[{"type":"logical","mode":"and","rules":[{"source_mac_address":"`+clientB+`"}],"action":"route","server":"static"}]`, 1)
	if err := f.StartTraced(config, neighborBook()); err == nil || !strings.Contains(err.Error(), "gateway routing rules") {
		t.Fatalf("unsafe neighbor DNS rule accepted: %v", err)
	}
	single := strings.Replace(neighborConfig(), `,"fd00:1::2/64"`, "", 1)
	book := neighborBook()
	book.Neighbors["2001:db8::1"] = clientA
	if err := f.StartTraced(single, book); err == nil {
		t.Fatal("IPv4-only gateway accepted an IPv6 source")
	}
}

func TestNeighborsRequireRegistrationAndRestorePreviousTable(t *testing.T) {
	f := newFixture(t)
	config, book := neighborConfig(), neighborBook()
	unregistered, err := prepare(config, f.Engine)
	if err != nil {
		t.Fatal(err)
	}
	// sing-box itself logs and continues when the resolver fails to start.
	// Without a staged ownership table our wrapper must close the instance.
	if err := unregistered.start(); err == nil {
		_ = unregistered.close()
		t.Fatal("started with a failed neighbor monitor")
	}
	unregistered.cancel()
	book.Neighbors["192.168.1.11"] = clientB
	if err := f.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	clear(book.Neighbors)
	// Exercise rollback against the same in-memory platform, without
	// creating a kernel tunnel or opening any descriptors.
	cause := errors.New("replacement unavailable")
	f.control.Lock()
	previous := f.active.Swap(nil)
	err = previous.close()
	if err == nil {
		err = f.restore(previous, cause)
	}
	f.control.Unlock()
	if !errors.Is(err, cause) || f.active.Load() == nil || f.active.Load() == previous {
		t.Fatalf("failed to restore a live instance: %v", err)
	}
	echo(t, f.dial(t, "tcp", "192.168.1.11", "203.0.113.8", 9000), []byte("restored"))
	c := f.Snapshot().Connections[0]
	if c.Outbound != "beta" || c.Trace.GetRule().GetMac() != clientB {
		t.Fatal("restored gateway lost its device identities or rule metadata")
	}
}

func TestNeighborsConcurrentRefresh(t *testing.T) {
	f := newFixture(t)
	config, book := neighborConfig(), neighborBook()
	if err := f.StartTraced(config, book); err != nil {
		t.Fatal(err)
	}
	stream := f.dial(t, "tcp", "192.168.1.10", "203.0.113.8", 9000)
	echo(t, stream, []byte("before"))
	resolver := f.active.Load().core.Router().NeighborResolver()
	var wg sync.WaitGroup
	wg.Go(func() {
		for i := 1; i <= 32; i++ {
			ip := fmt.Sprintf("2001:db8::%x", i)
			book.Neighbors[ip] = clientB
			if err := f.StartTraced(config, book); err != nil {
				t.Error(err)
				return
			}
		}
	})
	for range 8 {
		// Each exchange has the fixture's normal timeout. With the race
		// detector a series of gVisor round trips can take several seconds.
		if err := stream.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
			t.Fatal(err)
		}
		echo(t, stream, []byte("during"))
		if mac, ok := resolver.LookupMAC(netip.MustParseAddr("192.168.1.10")); !ok || mac.String() != clientA {
			t.Error("owner changed while adding an unrelated device")
		}
	}
	wg.Wait()
	echo(t, stream, []byte("after"))
}
