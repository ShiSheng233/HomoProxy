package vmbridge

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"slices"
	"sync"
	"testing"
	"time"
)

// These tests inject a memory link. They never call Interfaces or Open.
type memoryLink struct {
	receive func([]byte, []uint32, int) (int, error)
	send    func([]byte, []uint32, int) (int, error)
	wake    func()
	shut    func() error
}

func (m *memoryLink) read(b []byte, n []uint32, s int) (int, error)  { return m.receive(b, n, s) }
func (m *memoryLink) write(b []byte, n []uint32, s int) (int, error) { return m.send(b, n, s) }
func (m *memoryLink) interrupt() {
	if m.wake != nil {
		m.wake()
	}
}
func (m *memoryLink) stop() error {
	if m.shut != nil {
		return m.shut()
	}
	return nil
}

const hostMAC = "02:00:00:00:01:01"

var testInfo = linkInfo{mac: "02:00:00:00:02:02", mtu: 1500, maxFrame: 1518, readLimit: 3, writeLimit: 2}

func memoryBridge(t testing.TB, m *memoryLink) *Bridge {
	t.Helper()
	b, err := newBridge(m, testInfo, hostMAC)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestSelectionAndIdentity(t *testing.T) {
	ports := []Interface{
		{Name: "en7", Kind: "wifi", MAC: hostMAC, Up: true, Running: true},
		{Name: "en3", Kind: "ethernet", MAC: "02:00:00:00:01:03", Up: true, Running: true},
		{Name: "en5", Up: true, Running: false},
	}
	for _, name := range []string{"", "en", "EN3", "en3\x00en7", "en5", "en6"} {
		if _, err := selectInterface(name, ports); !errors.Is(err, ErrInterfaceUnavailable) {
			t.Fatalf("unexpected fallback from %q", name)
		}
	}
	selected, err := selectInterface("en3", ports)
	if err != nil || selected.Name != "en3" {
		t.Fatalf("wrong device: %+v %v", selected, err)
	}
	key := interfaceID(selected)
	selected.IPv4 = []string{"192.0.2.22/24"}
	if key != interfaceID(selected) || key == interfaceID(ports[0]) || key[6]>>4 != 8 || key[8]>>6 != 2 {
		t.Fatalf("invalid or unstable interface ID %x", key)
	}
}

func TestMetadataLimitsAndCleanup(t *testing.T) {
	for _, edit := range []func(*linkInfo){
		func(i *linkInfo) { i.mac = "" },
		func(i *linkInfo) { i.mac = hostMAC },
		func(i *linkInfo) { i.mac = "00:00:00:00:00:00" },
		func(i *linkInfo) { i.mac = "33:33:00:00:00:01" },
		func(i *linkInfo) { i.mtu = 0 },
		func(i *linkInfo) { i.maxFrame = 1500 },
		func(i *linkInfo) { i.maxFrame = maxBatchBytes + 1 },
	} {
		i := testInfo
		edit(&i)
		stopped := 0
		m := &memoryLink{shut: func() error { stopped++; return nil }}
		if b, err := newBridge(m, i, hostMAC); b != nil || err == nil || stopped != 1 {
			t.Fatalf("invalid device was not rejected and stopped: %+v", i)
		}
	}
	for _, size := range []int{1518, 9018, 65536} {
		i := testInfo
		i.maxFrame, i.readLimit, i.writeLimit = size, 1000000, 0
		b, err := newBridge(&memoryLink{}, i, hostMAC)
		if err != nil || len(b.rx) > maxBatchBytes || len(b.rxLengths) > maxBatch || len(b.txLengths) != 1 {
			t.Fatalf("invalid allocation for %d byte frames: %v", size, err)
		}
		b.Close()
	}
}

func TestEthernetDelivery(t *testing.T) {
	vm := [6]byte{2, 0, 0, 0, 2, 2}
	broadcast := [6]byte{255, 255, 255, 255, 255, 255}
	frame := func(dst [6]byte, kind uint16, length int) []byte {
		data := bytes.Repeat([]byte{byte(length)}, length)
		copy(data, dst[:])
		copy(data[6:], vm[:])
		binary.BigEndian.PutUint16(data[12:], kind)
		return data
	}
	// Wire images stand in for a DHCP broadcast, a unicast renewal, ARP,
	// all-nodes, all-routers, solicited-node and unicast IPv6 delivery.
	want := [][]byte{
		frame(broadcast, 0x0800, 342), frame(vm, 0x0800, 346),
		frame(broadcast, 0x0806, 42),
		frame([6]byte{0x33, 0x33, 0, 0, 0, 1}, 0x86dd, 94),
		frame([6]byte{0x33, 0x33, 0, 0, 0, 2}, 0x86dd, 70),
		frame([6]byte{0x33, 0x33, 0xff, 0, 2, 2}, 0x86dd, 86),
		frame(vm, 0x86dd, 1518),
	}
	in := append([][]byte{{0x01}}, want...) // a runt must not lose its neighbour
	reads := 0
	var sent [][]byte
	var chunks []int
	m := &memoryLink{
		receive: func(buf []byte, sizes []uint32, stride int) (int, error) {
			n := min(len(in), len(sizes))
			for i, f := range in[:n] {
				sizes[i] = uint32(copy(buf[i*stride:], f))
			}
			reads++
			in = in[n:]
			return n, nil
		},
		send: func(buf []byte, sizes []uint32, stride int) (int, error) {
			for i, n := range sizes {
				sent = append(sent, bytes.Clone(buf[i*stride:i*stride+int(n)]))
			}
			chunks = append(chunks, len(sizes))
			return len(sizes), nil
		},
	}
	b := memoryBridge(t, m)
	defer b.Close()
	if b.MAC() != vm || b.MTU() != 1500 {
		t.Fatal("virtual interface metadata lost")
	}
	var received [][]byte
	for range want {
		f, err := b.Read()
		if err != nil {
			t.Fatal(err)
		}
		received = append(received, f)
	}
	if reads != 3 || !slices.EqualFunc(received, want, bytes.Equal) {
		t.Fatal("receive batching changed frame ownership, content or order")
	}
	n, err := b.WriteBatch(received)
	if err != nil || n != len(want) || !slices.Equal(chunks, []int{2, 2, 2, 1}) ||
		!slices.EqualFunc(sent, want, bytes.Equal) {
		t.Fatalf("send batching changed contents or chunk boundaries: %v %d %v", chunks, n, err)
	}
}

func TestFailedIO(t *testing.T) {
	m := &memoryLink{}
	b := memoryBridge(t, m)
	defer b.Close()
	good := make([]byte, 64)
	for _, bad := range [][]byte{nil, make([]byte, 13), make([]byte, 1519)} {
		if n, err := b.WriteBatch([][]byte{good, good, bad}); err == nil || n != 0 {
			t.Fatal("sent part of an invalid batch")
		}
	}
	if n, err := b.WriteBatch(nil); n != 0 || err != nil {
		t.Fatal("empty write should have no effect")
	}
	m.send = func([]byte, []uint32, int) (int, error) { return 1, nil }
	if n, err := b.WriteBatch([][]byte{good, good}); !errors.Is(err, io.ErrShortWrite) || n != 1 {
		t.Fatal("partial write must stop without replay")
	}
	calls := 0
	m.send = func([]byte, []uint32, int) (int, error) {
		calls++
		if calls == 1 {
			return 2, nil
		}
		return 0, io.ErrClosedPipe
	}
	if n, err := b.WriteBatch([][]byte{good, good, good}); !errors.Is(err, io.ErrClosedPipe) || n != 2 || calls != 2 {
		t.Fatal("lost failure or progress across chunks")
	}
	for _, count := range []int{-1, 0, 1, 4} {
		m.receive = func(_ []byte, sizes []uint32, _ int) (int, error) {
			sizes[0] = 99999
			return count, nil
		}
		if frame, err := b.Read(); err == nil || frame != nil {
			t.Fatal("trusted malformed native result")
		}
	}
	m.receive = func([]byte, []uint32, int) (int, error) { return 0, io.EOF }
	if _, err := b.Read(); !errors.Is(err, io.EOF) {
		t.Fatal("lost receive error")
	}
}

func TestConcurrentCloseInterruptsReadAndDrainsWrite(t *testing.T) {
	reading, writing := make(chan struct{}), make(chan struct{})
	wake, release, stopped := make(chan struct{}), make(chan struct{}), make(chan struct{})
	stopErr := errors.New("simulated stop failure")
	b := memoryBridge(t, &memoryLink{
		receive: func([]byte, []uint32, int) (int, error) {
			close(reading)
			<-wake
			return 0, io.EOF
		},
		send: func([]byte, []uint32, int) (int, error) {
			close(writing)
			<-release
			return 1, nil
		},
		wake: func() { close(wake) },
		shut: func() error { close(stopped); return stopErr },
	})
	readDone, writeDone := make(chan error, 1), make(chan error, 1)
	go func() { _, err := b.Read(); readDone <- err }()
	go func() { writeDone <- b.Write(make([]byte, 60)) }()
	<-reading
	<-writing
	var closes sync.WaitGroup
	for range 8 {
		closes.Go(func() {
			if !errors.Is(b.Close(), stopErr) {
				t.Error("Close returned inconsistent result")
			}
		})
	}
	select {
	case err := <-readDone:
		if !errors.Is(err, net.ErrClosed) {
			t.Error(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Close did not interrupt the receiver")
	}
	select {
	case <-stopped:
		t.Fatal("disposed of a busy link")
	default:
	}
	close(release)
	if err := <-writeDone; err != nil {
		t.Fatal(err)
	}
	closes.Wait()
	if _, err := b.Read(); !errors.Is(err, net.ErrClosed) {
		t.Fatal("read after close")
	}
	if err := b.Write(make([]byte, 60)); !errors.Is(err, net.ErrClosed) {
		t.Fatal("write after close")
	}
}
