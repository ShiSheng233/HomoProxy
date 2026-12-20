// Package vmbridge carries complete Ethernet frames between the gateway and
// one explicitly selected macOS vmnet bridge. It does not configure host IP
// addresses, routes, Internet Sharing, or a vmnet-managed DHCP service.
package vmbridge

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
)

const (
	ethernetHeader = 14
	maxBatch       = 64
	maxBatchBytes  = 256 * 1024 // vmnet's aggregate limit per call
)

// Stable categories for the controller. Raw SDK and OS diagnostics are not
// suitable for display in management responses or durable event history.
var (
	ErrInterfaceUnavailable = errors.New("vmnet: physical interface unavailable")
	ErrNotReady             = errors.New("vmnet: interface setup incomplete")
	ErrSharingBusy          = errors.New("vmnet: conflicting sharing service")
	ErrEnumeration          = errors.New("vmnet: cannot enumerate bridgeable interfaces")
)

// Interface describes a physical interface that vmnet reports as bridgeable.
// Addresses include their CIDR prefix lengths. MAC belongs to the host, not
// to the virtual gateway. Kind is ethernet, wifi, or other.
type Interface struct {
	Name        string   `json:"name"`
	DisplayName string   `json:"displayName"`
	Kind        string   `json:"kind"`
	MAC         string   `json:"mac"`
	IPv4        []string `json:"ipv4"`
	IPv6        []string `json:"ipv6"`
	// Primary and DNS describe the physical IPv4 service, not the system
	// resolver after a VPN has changed it. No usable DNS is an empty list.
	Primary bool `json:"primary"`
	// PrimaryIPv4 is a host address without its prefix, in service preference
	// order. Never use the first interface alias as a substitute.
	PrimaryIPv4 string   `json:"primaryIPv4"`
	DNS         []string `json:"dns"`
	MTU         int      `json:"mtu"`
	Up          bool     `json:"up"`
	Running     bool     `json:"running"`
}

// Open attaches to exactly ifname. Never fall back to a different active
// interface: that could expose the DHCP server on a different LAN.
func Open(ifname string) (*Bridge, error) {
	if ifname == "" || len(ifname) >= 16 || strings.IndexByte(ifname, 0) >= 0 {
		return nil, ErrInterfaceUnavailable
	}
	interfaces, err := Interfaces()
	if err != nil {
		return nil, err
	}
	iface, err := selectInterface(ifname, interfaces)
	if err != nil {
		return nil, err
	}
	link, info, err := openNative(ifname, interfaceID(iface))
	if err != nil {
		return nil, err
	}
	return newBridge(link, info, iface.MAC)
}

func selectInterface(ifname string, interfaces []Interface) (Interface, error) {
	for _, iface := range interfaces {
		if iface.Name != ifname {
			continue
		}
		if !iface.Up || !iface.Running {
			return Interface{}, ErrInterfaceUnavailable
		}
		return iface, nil
	}
	return Interface{}, ErrInterfaceUnavailable
}

// A persistent virtual NIC identifier helps vmnet recognise the same gateway
// across restarts. Always use the MAC actually returned by vmnet.
func interfaceID(iface Interface) [16]byte {
	sum := sha256.Sum256([]byte("dev.shisheng.homoproxy/vmnet\x00" + iface.Name + "\x00" + iface.MAC))
	id := [16]byte(sum[:16])
	id[6] = id[6]&0x0f | 0x80 // RFC 9562 custom UUID
	id[8] = id[8]&0x3f | 0x80
	return id
}

type linkInfo struct {
	mac                                  string
	mtu, maxFrame, readLimit, writeLimit int
}

// Both buffers are borrowed only for the duration of the call. Each frame
// starts at a multiple of stride. interrupt must wake a blocked read without
// disposing of the link while a reader or writer still holds it.
type linkIO interface {
	read(data []byte, lengths []uint32, stride int) (int, error)
	write(data []byte, lengths []uint32, stride int) (int, error)
	interrupt()
	stop() error
}

// Bridge permits concurrent reads, writes and Close. Do not copy a Bridge.
type Bridge struct {
	link linkIO
	mac  [6]byte
	mtu  int
	size int

	readMu     sync.Mutex
	rx         []byte
	rxLengths  []uint32
	next, used int

	writeMu   sync.Mutex
	tx        []byte
	txLengths []uint32

	closed    atomic.Bool
	closeOnce sync.Once
	closeErr  error
}

func newBridge(link linkIO, info linkInfo, hostMAC string) (*Bridge, error) {
	mac, err := net.ParseMAC(info.mac)
	if err != nil || len(mac) != 6 || mac[0]&1 != 0 || [6]byte(mac) == [6]byte{} ||
		strings.EqualFold(mac.String(), hostMAC) {
		return nil, errors.Join(errors.New("vmnet: missing or invalid virtual MAC address"), link.stop())
	}
	if info.mtu <= 0 || info.maxFrame < ethernetHeader || info.maxFrame > maxBatchBytes ||
		info.mtu > info.maxFrame-ethernetHeader {
		return nil, errors.Join(fmt.Errorf("vmnet: invalid MTU %d or maximum frame %d", info.mtu, info.maxFrame), link.stop())
	}
	// Older vmnet implementations can omit the packet-count keys. A single
	// frame is always safe. Also bound storage when Jumbo Frames are active.
	limit := min(maxBatch, maxBatchBytes/info.maxFrame)
	rx, tx := min(limit, max(1, info.readLimit)), min(limit, max(1, info.writeLimit))
	return &Bridge{
		link: link, mac: [6]byte(mac), mtu: info.mtu, size: info.maxFrame,
		rx: make([]byte, rx*info.maxFrame), rxLengths: make([]uint32, rx),
		tx: make([]byte, tx*info.maxFrame), txLengths: make([]uint32, tx),
	}, nil
}

// MAC returns the independent address assigned by vmnet.
func (b *Bridge) MAC() [6]byte { return b.mac }

// MTU returns the IP MTU, excluding the Ethernet header.
func (b *Bridge) MTU() int { return b.mtu }

// Read waits for one complete Ethernet frame. The caller owns the returned
// slice. Broadcast, multicast and unicast frames follow the same path.
func (b *Bridge) Read() ([]byte, error) {
	b.readMu.Lock()
	defer b.readMu.Unlock()
	for !b.closed.Load() {
		if b.next == b.used {
			n, err := b.link.read(b.rx, b.rxLengths, b.size)
			if b.closed.Load() {
				return nil, net.ErrClosed
			}
			if err != nil {
				return nil, err
			}
			if n < 1 || n > len(b.rxLengths) {
				return nil, fmt.Errorf("vmnet: invalid read count %d", n)
			}
			b.next, b.used = 0, n
		}
		i := b.next
		b.next++
		length := int(b.rxLengths[i])
		if length < ethernetHeader {
			continue // ignore a runt, without losing the rest of the batch
		}
		if length > b.size {
			return nil, fmt.Errorf("vmnet: invalid received frame length %d", length)
		}
		start := i * b.size
		return append([]byte(nil), b.rx[start:start+length]...), nil
	}
	return nil, net.ErrClosed
}

// Write synchronously sends one Ethernet frame without a staging copy.
func (b *Bridge) Write(frame []byte) error {
	_, err := b.WriteBatch([][]byte{frame})
	return err
}

// WriteBatch returns the number of complete frames sent in order. Validate
// the entire batch before sending anything. Never replay an ambiguous write.
func (b *Bridge) WriteBatch(frames [][]byte) (int, error) {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	if b.closed.Load() {
		return 0, net.ErrClosed
	}
	for i, frame := range frames {
		if len(frame) < ethernetHeader || len(frame) > b.size {
			return 0, fmt.Errorf("vmnet: frame %d has invalid length %d (maximum %d)", i, len(frame), b.size)
		}
	}
	sent := 0
	for sent < len(frames) {
		if b.closed.Load() {
			return sent, net.ErrClosed
		}
		count := min(len(b.txLengths), len(frames)-sent)
		data := frames[sent]
		if count > 1 {
			data = b.tx[:count*b.size]
			for i, frame := range frames[sent : sent+count] {
				copy(data[i*b.size:], frame)
			}
		}
		for i := 0; i < count; i++ {
			b.txLengths[i] = uint32(len(frames[sent+i]))
		}
		n, err := b.link.write(data, b.txLengths[:count], b.size)
		if n < 0 || n > count {
			return sent, fmt.Errorf("vmnet: invalid write count %d", n)
		}
		sent += n
		if err != nil {
			return sent, err
		}
		if n != count {
			return sent, io.ErrShortWrite
		}
	}
	return sent, nil
}

// Close interrupts Read, waits for in-flight I/O, then stops the native
// interface. Concurrent callers all receive the same result.
func (b *Bridge) Close() error {
	b.closeOnce.Do(func() {
		b.closed.Store(true)
		b.link.interrupt()
		b.readMu.Lock()
		defer b.readMu.Unlock()
		b.writeMu.Lock()
		defer b.writeMu.Unlock()
		b.closeErr = b.link.stop()
	})
	return b.closeErr
}
