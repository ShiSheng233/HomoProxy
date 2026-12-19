// Package lan is an in-memory, socket-free Ethernet gateway. The caller owns
// the link, durable storage, and scheduling. All Server methods are serialized
// internally. Use time.Now for normal operation, or a fake clock in tests.
package lan

import (
	"crypto/sha256"
	"errors"
	"net"
	"net/netip"
	"time"
)

// MAC is a unicast Ethernet address.
type MAC [6]byte

func ParseMAC(s string) (MAC, error) {
	b, err := net.ParseMAC(s)
	if err != nil || len(b) != 6 || !MAC(b).Valid() {
		return MAC{}, errors.New("invalid unicast MAC address")
	}
	return MAC(b), nil
}

func (m MAC) Valid() bool                  { return m != (MAC{}) && m[0]&1 == 0 }
func (m MAC) Private() bool                { return m[0]&2 != 0 }
func (m MAC) String() string               { return net.HardwareAddr(m[:]).String() }
func (m MAC) MarshalText() ([]byte, error) { return []byte(m.String()), nil }
func (m *MAC) UnmarshalText(p []byte) error {
	if string(p) == "00:00:00:00:00:00" {
		*m = MAC{}
		return nil
	}
	addr, err := ParseMAC(string(p))
	if err == nil {
		*m = addr
	}
	return err
}

// LinkLocal returns the gateway's IPv6 router address.
func LinkLocal(m MAC) netip.Addr {
	return netip.AddrFrom16([16]byte{0xfe, 0x80, 0, 0, 0, 0, 0, 0,
		m[0] ^ 2, m[1], m[2], 0xff, 0xfe, m[3], m[4], m[5]})
}

// DNS6 maps the virtual NIC to a stable, locally scoped DNS endpoint. Use
// a distinct ULA because the tunnel does not carry link-local traffic.
func DNS6(m MAC) netip.Addr {
	digest := sha256.Sum256(append([]byte("HomoProxy DNS"), m[:]...))
	return netip.AddrFrom16([16]byte{0xfd, digest[0], digest[1], digest[2], digest[3], digest[4], 0, 1, 15: 0x53})
}

type Config struct {
	MAC         MAC          // vmnet's virtual Ethernet address
	VM          netip.Addr   // fixed IPv4 of the virtual gateway
	Prefix      netip.Prefix // IPv4 subnet
	Host        netip.Addr   // Mac's physical IPv4 address
	Router      netip.Addr   // upstream IPv4 gateway
	DNS         netip.Addr   // independent IPv4 DNS for unmanaged devices
	First, Last netip.Addr   // inclusive dynamic DHCP pool
	Excluded    []netip.Addr // protected addresses, e.g. old leases
	Policies    map[MAC]Policy
	DHCP        bool          // true only after operator confirms old DHCP off
	IPv6        bool          // enable targeted IPv6 services
	Lease       time.Duration // zero defaults to 12 hours
}

type Policy struct {
	Managed bool
	Fixed   netip.Addr // optional IPv4 reservation, inside or outside the pool
}

// State persists through encoding/json. Do not restore this on a different LAN.
type State struct {
	LinkHints map[MAC]netip.Addr       `json:"linkHints,omitempty"` // unverified IPv6 addresses; never a routing authority
	Leases    []Lease                  `json:"leases,omitempty"`
	Declined  map[netip.Addr]time.Time `json:"declined,omitempty"`
}

type Lease struct {
	MAC      MAC        `json:"mac"`
	IP       netip.Addr `json:"ip"`
	ClientID []byte     `json:"clientID,omitempty"`
	Hostname string     `json:"hostname,omitempty"`
	Expires  time.Time  `json:"expires"`
	LastSeen time.Time  `json:"lastSeen"`
	Managed  bool       `json:"managed"` // value at last ACK
}

type Device struct {
	MAC          MAC
	Hostname     string
	LastSeen     time.Time
	IPv4         netip.Addr
	IPv6         []netip.Addr // currently observed addresses including link-local
	LinkLocal    netip.Addr
	LeaseUntil   time.Time
	Managed      bool // requested setting
	Granted      bool // DHCP most recently supplied the VM gateway
	Seen4, Seen6 bool // client traffic actually received since policy change
	Advertised   bool // targeted RA sent
}

type Status struct {
	VMReady, DHCPReady, IPv6Ready bool
	VMConflict                    MAC        // address conflict, requires explicit restart
	OtherDHCP                     netip.Addr // other DHCP server, latched until pause/resume
	IPv6Conflict                  MAC
	RouterSeen, HighPriorityRA    bool
	RouterDNS                     []netip.Addr
	PoolExhausted                 bool
	Devices                       []Device
}

// Frames go only to vmnet. IP, when nonempty, is one datagram for the proxy,
// with the actual client Source. IP borrows the Handle input until it is reused.
// If Dirty is set, persist State() before emitting DHCP replies in Frames.
type Result struct {
	Frames [][]byte
	IP     []byte
	Source MAC
	Dirty  bool
}
