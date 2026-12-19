package main

import (
	"encoding/binary"
	"errors"
	"net"
	"sync"

	"dev.shisheng.homoproxy/gateway/internal/engine"
	"dev.shisheng.homoproxy/gateway/internal/wire"
	"google.golang.org/protobuf/proto"
)

// Library errors may include fragments of a rejected configuration. Never
// transmit them through the system extension's management channel.
func encodeSnapshot(snapshot engine.Snapshot) ([]byte, error) {
	if snapshot.LastError != "" {
		snapshot.LastError = "本机代理上次操作失败，请检查网络接口和配置。"
	}
	return proto.Marshal(wire.Traffic(snapshot))
}

const (
	maxFrame = 65535 + 2
	maxBatch = 512 << 10
)

// Both directions use a two-byte big-endian length before each IP packet.
// This queue bounds memory and amortizes the Swift/Go boundary over batches.
// No Go or Swift pointer is retained across that boundary.
type packetFlow struct {
	token        uint64
	core         *engine.Engine
	mu           sync.Mutex
	ready        *sync.Cond
	ring         []byte
	readAt, used int
	closed       bool
}

func newPacketFlow(token uint64) *packetFlow {
	f := &packetFlow{token: token, ring: make([]byte, 2<<20)}
	f.ready = sync.NewCond(&f.mu)
	f.core = engine.NewPacketFlow(f.enqueue)
	return f
}

func (f *packetFlow) stop() {
	f.mu.Lock()
	f.closed = true
	f.ready.Broadcast()
	f.mu.Unlock()
}

func (f *packetFlow) enqueue(packet []byte) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return net.ErrClosed
	}
	if len(packet) == 0 || len(packet)+2 > maxFrame {
		return engine.ErrInvalidPacket
	}
	if len(packet)+2 > len(f.ring)-f.used {
		return errors.New("packet tunnel output queue is full")
	}
	head := (f.readAt + f.used) % len(f.ring)
	f.ring[head] = byte(len(packet) >> 8)
	f.ring[(head+1)%len(f.ring)] = byte(len(packet))
	offset := (head + 2) % len(f.ring)
	n := copy(f.ring[offset:], packet)
	copy(f.ring, packet[n:])
	f.used += 2 + len(packet)
	f.ready.Signal()
	return nil
}

// read blocks until at least one whole packet is ready or the tunnel stops.
func (f *packetFlow) read(dst []byte) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	for !f.closed && f.used == 0 {
		f.ready.Wait()
	}
	if f.closed {
		return 0
	}
	n := 0
	for count := 0; f.used > 0 && count < 128; count++ {
		size := 2 + (int(f.ring[f.readAt]) << 8) + int(f.ring[(f.readAt+1)%len(f.ring)])
		if size > len(dst)-n {
			if n == 0 {
				return -1
			}
			break
		}
		end := n + size
		k := copy(dst[n:end], f.ring[f.readAt:])
		copy(dst[n+k:end], f.ring)
		f.used -= size
		f.readAt = (f.readAt + size) % len(f.ring)
		n = end
	}
	return n
}

func (f *packetFlow) input(batch []byte) int {
	accepted := 0
	for len(batch) > 0 {
		if len(batch) < 2 {
			return -1
		}
		size := int(binary.BigEndian.Uint16(batch))
		if size == 0 || size > len(batch)-2 {
			return -1
		}
		if err := f.core.Input(batch[2 : 2+size]); err == nil {
			accepted++
		}
		batch = batch[2+size:]
	}
	return accepted
}
