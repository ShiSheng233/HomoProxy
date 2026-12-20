// Package worker runs the LAN proxy core in a separate, unprivileged
// process. Only the parent owns the vmnet interface and the lease database.
package worker

import (
	"bufio"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"sync"
	"time"

	"dev.shisheng.homoproxy/gateway/internal/engine"
)

// Control and packet traffic use separate, full-duplex local streams.
// There is exactly one outstanding control request per process. Never put
// configuration in process arguments, the environment, logs or error text.
const (
	hello byte = 1 + iota
	check
	reload
	snapshot
	reloadTraced
	startLatency
	readLatency
	cancelLatency
)

const (
	success byte = iota
	rejected
	tooLarge
)

const (
	maxConfig    = 8 << 20
	maxRouteBook = 4 << 20
	maxTraced    = maxConfig + maxRouteBook + 10 // two one-byte tags plus two four-byte lengths
	maxSnapshot  = 4 << 20
	maxPacket    = 65535
	packetTTL    = 3 * time.Second
)

var (
	ErrProtocol = errors.New("invalid gateway worker message")
	ErrConfig   = errors.New("gateway worker rejected the configuration")
	ErrTooLarge = errors.New("gateway worker message exceeds the size limit")
	ErrExited   = errors.New("gateway worker disconnected")
	ErrTimeout  = errors.New("gateway worker timed out")
	errForward  = errors.New("gateway could not deliver a packet")
	errCore     = errors.New("gateway packet engine reported an error")
)

// A control frame contains a one-byte command/status, a big-endian length
// and either the original sing-box configuration or a Protobuf message.
func writeMessage(w io.Writer, code byte, body []byte) error {
	var header [5]byte
	header[0] = code
	binary.BigEndian.PutUint32(header[1:], uint32(len(body)))
	if err := writeAll(w, header[:]); err != nil || len(body) == 0 {
		return err
	}
	return writeAll(w, body)
}

func readMessage(r io.Reader, limit uint32) (byte, []byte, error) {
	return readBounded(r, func(byte) uint32 { return limit })
}

func requestLimit(op byte) uint32 {
	switch op {
	case startLatency:
		return maxSnapshot
	case check, reload:
		return maxConfig
	case reloadTraced:
		return maxTraced
	default:
		return 0
	}
}

func readBounded(r io.Reader, limit func(byte) uint32) (byte, []byte, error) {
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return 0, nil, err
	}
	n := binary.BigEndian.Uint32(header[1:])
	if n > limit(header[0]) {
		return 0, nil, ErrTooLarge
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(r, body); err != nil {
		clear(body)
		return 0, nil, err
	}
	return header[0], body, nil
}

func writeAll(w io.Writer, data []byte) error {
	n, err := w.Write(data)
	if err == nil && n != len(data) {
		return io.ErrShortWrite
	}
	return err
}

// packetPipe never serializes IP packets. A two-byte prefix preserves the
// original boundary over SOCK_STREAM, including split or coalesced reads.
// Only one reader accesses the receive buffer. Replies may come from many
// sing-box goroutines at once.
type packetPipe struct {
	net.Conn
	mu  sync.Mutex
	buf [2 + maxPacket]byte
}

// PacketStream carries the same length-delimited frames on the authenticated
// Network Extension socket. It owns neither the socket nor the handshake.
type PacketStream struct{ pipe packetPipe }

func NewPacketStream(conn net.Conn) *PacketStream {
	return &PacketStream{pipe: packetPipe{Conn: conn}}
}
func (p *PacketStream) Send(packet []byte) error           { return p.pipe.send(packet) }
func (p *PacketStream) Receive(deliver func([]byte)) error { return p.pipe.receive(deliver) }

func validPacket(p []byte) bool {
	if len(p) < 20 || len(p) > maxPacket {
		return false
	}
	switch p[0] >> 4 {
	case 4:
		header := int(p[0]&15) * 4
		return header >= 20 && header <= len(p) && int(binary.BigEndian.Uint16(p[2:4])) == len(p)
	case 6:
		return len(p) >= 40 && 40+int(binary.BigEndian.Uint16(p[4:6])) == len(p)
	default:
		return false
	}
}

func (c *packetPipe) send(packet []byte) error {
	if !validPacket(packet) {
		return engine.ErrInvalidPacket
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if err := c.SetWriteDeadline(time.Now().Add(packetTTL)); err != nil {
		return err
	}
	binary.BigEndian.PutUint16(c.buf[:2], uint16(len(packet)))
	copy(c.buf[2:], packet)
	return writeAll(c.Conn, c.buf[:2+len(packet)])
}

// deliver borrows the packet only until it returns. A malformed length or
// payload is a protocol failure, never an invitation to resynchronise.
func (c *packetPipe) receive(deliver func([]byte)) error {
	r := bufio.NewReaderSize(c.Conn, 2+maxPacket)
	for {
		header, err := r.Peek(2)
		if err != nil {
			return err
		}
		n := int(binary.BigEndian.Uint16(header))
		if n < 20 {
			return ErrProtocol
		}
		frame, err := r.Peek(2 + n)
		if err != nil {
			return err
		}
		if !validPacket(frame[2:]) {
			return ErrProtocol
		}
		deliver(frame[2:len(frame):len(frame)])
		_, _ = r.Discard(len(frame))
	}
}
