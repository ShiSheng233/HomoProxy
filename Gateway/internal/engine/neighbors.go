package engine

import (
	"errors"
	"net"
	"net/netip"
	"sync/atomic"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
)

// Each worker has one immutable ownership snapshot. A nil table disables
// this path, whereas an empty table admits no packets. Engine.control
// serializes registration, updates and shutdown. Ingress only reads current.
type neighborMonitor struct {
	prefixes []netip.Prefix
	listener adapter.NeighborUpdateListener
	current  atomic.Pointer[neighborTable]
}

type neighborTable map[netip.Addr][6]byte

func needsNeighborDNS(rules []option.DNSRule) bool {
	for _, rule := range rules {
		if len(rule.DefaultOptions.SourceMACAddress) != 0 || len(rule.DefaultOptions.SourceHostname) != 0 ||
			needsNeighborDNS(rule.LogicalOptions.Rules) {
			return true
		}
	}
	return false
}

func (m *neighborMonitor) validate(book *api.RouteBook) (*neighborTable, error) {
	if m.prefixes == nil {
		if len(book.GetNeighbors()) != 0 {
			return nil, errors.New("unexpected gateway device table")
		}
		return nil, nil
	}
	if len(m.prefixes) == 3 || m.macOnly() {
		local := book.GetLocalSources()
		pair := m.prefixes[len(m.prefixes)-2:]
		if len(local) != 2 || local[0] != pair[0].Addr().String() || local[1] != pair[1].Addr().String() ||
			!pair[0].Addr().Is4() || !pair[1].Addr().Is6() || pair[0].Bits() != 30 || pair[1].Bits() != 126 {
			return nil, errors.New("invalid Mac source addresses")
		}
		if m.macOnly() && len(book.GetNeighbors()) != 0 {
			return nil, errors.New("standalone tunnel cannot accept LAN devices")
		}
	}
	// Enough for the LAN neighbor cache plus active DHCP leases.
	if book == nil || len(book.Neighbors) > 16384 {
		return nil, errors.New("missing or oversized gateway device table")
	}
	table := make(neighborTable, len(book.Neighbors))
	for key, value := range book.Neighbors {
		ip, err := netip.ParseAddr(key)
		if err != nil || ip.String() != key || !m.validSource(ip) {
			return nil, errors.New("invalid gateway device IP")
		}
		mac, err := net.ParseMAC(value)
		if err != nil || len(mac) != 6 || mac[0]&1 != 0 || [6]byte(mac) == [6]byte{} || mac.String() != value {
			return nil, errors.New("invalid gateway device MAC")
		}
		// Canonical keys also rule out duplicate textual aliases for one IP.
		table[ip] = [6]byte(mac)
	}
	return &table, nil
}

func (m *neighborMonitor) validSource(ip netip.Addr) bool {
	if !ip.IsGlobalUnicast() || ip.Is4In6() || ip.Zone() != "" {
		return false
	}
	valid := false
	for i, prefix := range m.prefixes {
		if len(m.prefixes) == 3 && i > 0 && prefix.Contains(ip) {
			return false
		}
		if ip == prefix.Addr() {
			return false
		}
		// IPv6 clients can have upstream global and privacy addresses
		// outside the gateway's ULA DNS prefix.
		if ip.Is6() && prefix.Addr().Is6() ||
			ip.Is4() && prefix.Contains(ip) && ip != prefix.Masked().Addr() && prefix.Contains(ip.Next()) {
			valid = true
		}
	}
	return valid
}

func (t *neighborTable) extends(old *neighborTable) bool {
	if old != nil {
		for ip, mac := range *old {
			if t == nil || (*t)[ip] != mac {
				return false
			}
		}
	}
	return true
}

func (m *neighborMonitor) macOnly() bool {
	return len(m.prefixes) == 2 && m.prefixes[0].Bits() == 30 && m.prefixes[1].Bits() == 126
}

func (m *neighborMonitor) known(ip netip.Addr) bool {
	table := m.current.Load()
	if table == nil {
		return false
	}
	// The daemon authenticates the Mac channel separately and rejects
	// these reserved source addresses on the Ethernet path.
	if len(m.prefixes) == 3 || m.macOnly() {
		pair := m.prefixes[len(m.prefixes)-2:]
		if ip == pair[0].Addr() || ip == pair[1].Addr() {
			return true
		}
	}
	_, ok := (*table)[ip]
	return ok
}

func (m *neighborMonitor) publish(table *neighborTable) {
	// The platform resolver replaces its complete table synchronously.
	// Admit new sources only after their MACs are visible to the router.
	if m.listener != nil && table != nil {
		entries := make([]adapter.NeighborEntry, 0, len(*table))
		for ip, mac := range *table {
			entries = append(entries, adapter.NeighborEntry{Address: ip, MACAddress: mac[:]})
		}
		m.listener.UpdateNeighborTable(entries)
	}
	m.current.Store(table)
}

// Always opt out of sing-box's OS neighbor resolver, including during
// configuration checks and on the Mac's independent packet tunnel.
func (*platform) UsePlatformNeighborResolver() bool { return true }

func (p *platform) StartNeighborMonitor(listener adapter.NeighborUpdateListener) error {
	m := &p.neighbors
	table := m.current.Load()
	if listener == nil || m.listener != nil || table == nil {
		return errors.New("gateway device monitor unavailable")
	}
	m.listener = listener
	m.publish(table)
	return nil
}

func (p *platform) CloseNeighborMonitor(adapter.NeighborUpdateListener) error {
	p.neighbors.listener = nil
	return nil
}
