package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"google.golang.org/protobuf/proto"
)

func TestProtobufSnapshotExcludesRawConfigurationErrors(t *testing.T) {
	s := engine.Snapshot{
		Running: true, CurrentNode: "unit-test", UploadBytes: 42,
		LastError: "decode config: private-test-credential",
	}
	encoded, err := encodeSnapshot(s)
	if err != nil {
		t.Fatal(err)
	}
	var traffic api.Traffic
	if err := proto.Unmarshal(encoded, &traffic); err != nil {
		t.Fatal(err)
	}
	if !traffic.Running || traffic.CurrentNode != s.CurrentNode || traffic.UploadBytes != 42 ||
		traffic.LastError == "" || bytes.Contains(encoded, []byte("private-test-credential")) {
		t.Fatal("wire snapshot leaked private configuration or lost counters")
	}
}

func TestBatchWrapAndCapacity(t *testing.T) {
	f := newPacketFlow(1)
	defer f.stop()
	f.ring = make([]byte, 24)
	f.readAt = len(f.ring) - 1 // wrap the length field itself
	ip := []byte{0x45, 1, 2, 3, 4, 5, 6, 7, 8, 9}
	for range 2 {
		if err := f.enqueue(ip); err != nil {
			t.Fatal(err)
		}
	}
	if f.enqueue(ip) == nil || f.enqueue(nil) == nil {
		t.Fatal("output queue accepted an invalid frame or exceeded its bound")
	}
	frame := make([]byte, 12)
	if f.read(frame[:11]) != -1 {
		t.Fatal("partial frame read")
	}
	for range 2 {
		if f.read(frame) != 12 || binary.BigEndian.Uint16(frame) != 10 || !bytes.Equal(frame[2:], ip) {
			t.Fatalf("damaged frame: %x", frame)
		}
	}
	for _, bad := range [][]byte{{1}, {0, 0}, {0, 3, 0x45}} {
		if f.input(bad) != -1 {
			t.Errorf("invalid batch accepted: %x", bad)
		}
	}
}

func TestStopReleasesReader(t *testing.T) {
	f := newPacketFlow(2)
	done := make(chan int, 1)
	go func() { done <- f.read(make([]byte, maxFrame)) }()
	f.stop()
	f.stop()
	select {
	case result := <-done:
		if result != 0 {
			t.Fatalf("read after stop returned %d", result)
		}
	case <-time.After(time.Second):
		t.Fatal("pending read never completed")
	}
	if err := f.enqueue([]byte{0x45}); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("stopped queue accepted packet: %v", err)
	}
}

func TestLargeBatchAndFrameLimit(t *testing.T) {
	f := newPacketFlow(3)
	defer f.stop()
	packet := bytes.Repeat([]byte{0x60}, maxFrame-2)
	if err := f.enqueue(packet); err != nil {
		t.Fatal(err)
	}
	if f.enqueue(append(packet, 0)) == nil {
		t.Fatal("accepted more than 65535 bytes")
	}
	dest := make([]byte, maxBatch)
	if n := f.read(dest); n != maxFrame || !bytes.Equal(dest[2:n], packet) {
		t.Fatal("length overflow")
	}
	for range 130 {
		if err := f.enqueue(packet[:40]); err != nil {
			t.Fatal(err)
		}
	}
	if f.read(dest) != 128*42 || f.read(dest) != 2*42 {
		t.Fatal("packet-count limit did not preserve batch boundaries")
	}
}

func TestTracedTunnelMessageLimits(t *testing.T) {
	value := &api.TracedConfig{Config: "{}", Book: &api.RouteBook{Rules: []*api.RuleSource{{Kind: "profile", Number: 3}}, Manual: map[string]string{"媒体": "线路 A"}}}
	message, err := proto.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	result, err := decodeProfile(message)
	if err != nil || !proto.Equal(result, value) {
		t.Fatalf("provider profile mismatch: %v", err)
	}
	malformed := [][]byte{nil, {1, 2, 3}, message[:len(message)-1]}
	for _, cfg := range []*api.TracedConfig{{Config: "{}"}, {Book: &api.RouteBook{}}, {Config: string(bytes.Repeat([]byte{'x'}, (8<<20)+1)), Book: &api.RouteBook{}}} {
		b, err := proto.Marshal(cfg)
		if err != nil {
			t.Fatal(err)
		}
		malformed = append(malformed, b)
	}
	for i, data := range malformed {
		if _, err := decodeProfile(data); err == nil {
			t.Fatalf("accepted invalid message %d", i)
		}
	}
}
