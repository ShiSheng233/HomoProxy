package engine

import (
	"cmp"
	"context"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/protocol/group"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
	"google.golang.org/protobuf/proto"
)

// Snapshot counts routed payload, excluding Ethernet headers, DNS handled by
// the core and retransmits. Failure counts cover the most recent 60 seconds.
type Snapshot struct {
	Running           bool                    `json:"running"`
	UploadBytes       int64                   `json:"uploadBytes"`
	DownloadBytes     int64                   `json:"downloadBytes"`
	TCPConnections    int64                   `json:"tcpConnections"`
	UDPConnections    int64                   `json:"udpConnections"`
	Devices           []Device                `json:"devices"`
	Connections       []Connection            `json:"connections"`
	CurrentNode       string                  `json:"currentNode"`
	Groups            []Group                 `json:"groups"`
	LastError         string                  `json:"lastError"`
	DNSFailures       int64                   `json:"dnsFailures"`
	ProxyFailures     int64                   `json:"proxyFailures"`
	TailscaleLoginURL string                  `json:"-"`
	Tailscale         []*api.TailscaleNetwork `json:"-"`
}

type Device struct {
	Source         string `json:"source"`
	UploadBytes    int64  `json:"uploadBytes"`
	DownloadBytes  int64  `json:"downloadBytes"`
	TCPConnections int64  `json:"tcpConnections"`
	UDPConnections int64  `json:"udpConnections"`
}

type Connection struct {
	ID            int64           `json:"id"`
	Source        string          `json:"source"`
	Destination   string          `json:"destination"`
	Domain        string          `json:"domain"`
	Network       string          `json:"network"`
	Outbound      string          `json:"outbound"`
	StartedAt     int64           `json:"startedAt"`
	Active        bool            `json:"active"`
	UploadBytes   int64           `json:"uploadBytes"`
	DownloadBytes int64           `json:"downloadBytes"`
	Trace         *api.RouteTrace `json:"trace,omitempty"`
}

type Group struct {
	Tag         string   `json:"tag"`
	Type        string   `json:"type"`
	Candidates  []string `json:"candidates"`
	Selected    string   `json:"selected"`
	SelectedUDP string   `json:"selectedUDP"`
}

func (e *Engine) Snapshot() Snapshot {
	e.control.Lock()
	defer e.control.Unlock()
	s := e.traffic.snapshot()
	if fault := e.fault.Load(); fault != nil {
		s.LastError = *fault
	}
	current := e.active.Load()
	if current == nil {
		return s
	}
	s.Running = true
	s.Tailscale, s.TailscaleLoginURL = current.tailnets.snapshot(time.Now())
	s.DNSFailures, s.ProxyFailures = current.diagnostics.counts(time.Now())
	manager := current.core.Outbound()
	s.CurrentNode = group.RealTag(manager.Default(), N.NetworkTCP)
	for _, ob := range manager.Outbounds() {
		g, ok := ob.(adapter.OutboundGroup)
		if !ok {
			continue
		}
		entry := Group{Tag: g.Tag(), Type: g.Type(), Candidates: slices.Clone(g.All())}
		if selected := g.Selected(N.NetworkTCP); selected != nil {
			entry.Selected = selected.Tag()
		}
		if selected := g.Selected(N.NetworkUDP); selected != nil {
			entry.SelectedUDP = selected.Tag()
		}
		s.Groups = append(s.Groups, entry)
	}
	return s
}

const (
	recentLimit = 128
	deviceLimit = 4096
)

// Only metadata and counters survive closing a connection. The ring never
// retains a socket, packet, DNS answer, configuration or HTTP content.
type accounting struct {
	mu      sync.Mutex
	meter   counters
	devices map[netip.Addr]*counters
	recent  [recentLimit]*record
	lastID  int64
}

type counters struct {
	upload, download atomic.Int64
	tcp, udp         atomic.Int64
}

type record struct {
	info    Connection
	running atomic.Bool
	bytes   counters
	device  *counters
	total   *counters
}

func (a *accounting) snapshot() Snapshot {
	a.mu.Lock()
	defer a.mu.Unlock()
	s := Snapshot{
		UploadBytes: a.meter.upload.Load(), DownloadBytes: a.meter.download.Load(),
		TCPConnections: a.meter.tcp.Load(), UDPConnections: a.meter.udp.Load(),
		Devices: make([]Device, 0, len(a.devices)), Groups: []Group{},
		Connections: make([]Connection, 0, min(a.lastID, recentLimit)),
	}
	for address, meter := range a.devices {
		s.Devices = append(s.Devices, Device{
			Source:      address.String(),
			UploadBytes: meter.upload.Load(), DownloadBytes: meter.download.Load(),
			TCPConnections: meter.tcp.Load(), UDPConnections: meter.udp.Load(),
		})
	}
	slices.SortFunc(s.Devices, func(a, b Device) int { return cmp.Compare(a.Source, b.Source) })
	for n := int64(0); n < min(a.lastID, recentLimit); n++ {
		r := a.recent[(a.lastID-1-n)%recentLimit]
		c := r.info
		if c.Trace != nil {
			c.Trace = proto.CloneOf(c.Trace)
		}
		c.Active = r.running.Load()
		c.UploadBytes, c.DownloadBytes = r.bytes.upload.Load(), r.bytes.download.Load()
		s.Connections = append(s.Connections, c)
	}
	return s
}

func (a *accounting) begin(m adapter.InboundContext, out adapter.Outbound, trace *api.RouteTrace) *record {
	if len(m.OutboundChain) > 0 {
		out = m.OutboundChain[len(m.OutboundChain)-1]
	}
	domain := m.Domain
	if domain == "" {
		domain = m.Destination.Fqdn
	}
	addr := m.Source.Addr.Unmap()
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.devices == nil {
		a.devices = make(map[netip.Addr]*counters)
	}
	dev := a.devices[addr]
	if dev == nil {
		dev = &counters{}
		// IPv6 privacy addresses rotate. Cap history even on long-lived
		// gateways. Removing an idle entry never changes overall totals.
		if len(a.devices) >= deviceLimit {
			for ip, old := range a.devices {
				if old.tcp.Load() == 0 && old.udp.Load() == 0 {
					delete(a.devices, ip)
					break
				}
			}
		}
		if len(a.devices) < deviceLimit {
			a.devices[addr] = dev
		}
	}
	a.lastID++
	r := &record{
		info: Connection{
			ID: a.lastID, StartedAt: time.Now().Unix(), Network: m.Network,
			Source: addr.String(), Destination: m.Destination.String(),
			Domain: domain, Outbound: out.Tag(), Trace: trace,
		},
		device: dev, total: &a.meter,
	}
	r.running.Store(true)
	r.changeActive(1)
	a.recent[(a.lastID-1)%recentLimit] = r
	return r
}

func (r *record) changeActive(delta int64) {
	switch r.info.Network {
	case N.NetworkTCP:
		r.device.tcp.Add(delta)
		r.total.tcp.Add(delta)
	case N.NetworkUDP:
		r.device.udp.Add(delta)
		r.total.udp.Add(delta)
	}
}

func (r *record) finish() {
	if r.running.Swap(false) {
		r.changeActive(-1)
	}
}

func (r *record) upload(n int64) {
	r.bytes.upload.Add(n)
	r.device.upload.Add(n)
	r.total.upload.Add(n)
}

func (r *record) download(n int64) {
	r.bytes.download.Add(n)
	r.device.download.Add(n)
	r.total.download.Add(n)
}

// Use sing's counters to retain vectorized IO and handshake reporting through
// the underlying connection. No payload is copied into the statistics layer.
func (t *routeTracker) RoutedConnection(_ context.Context, conn net.Conn, m adapter.InboundContext, rule adapter.Rule, out adapter.Outbound) net.Conn {
	r := t.traffic.begin(m, out, t.trace(rule, m.OutboundChain))
	return &tcpMeter{
		CounterConn: bufio.NewCounterConn(conn, []N.CountFunc{r.upload}, []N.CountFunc{r.download}),
		record:      r,
	}
}

type tcpMeter struct {
	*bufio.CounterConn
	record *record
}

func (s *tcpMeter) Close() error {
	s.record.finish()
	return s.CounterConn.Close()
}

func (t *routeTracker) RoutedPacketConnection(_ context.Context, conn N.PacketConn, m adapter.InboundContext, rule adapter.Rule, out adapter.Outbound) N.PacketConn {
	r := t.traffic.begin(m, out, t.trace(rule, m.OutboundChain))
	return &udpMeter{
		CounterPacketConn: bufio.NewCounterPacketConn(conn, []N.CountFunc{r.upload}, []N.CountFunc{r.download}),
		record:            r,
	}
}

type udpMeter struct {
	*bufio.CounterPacketConn
	record *record
}

func (s *udpMeter) Close() error {
	s.record.finish()
	return s.CounterPacketConn.Close()
}

func (t *routeTracker) RoutedFlow(_ context.Context, m adapter.InboundContext, rule adapter.Rule, out adapter.Outbound) tun.FlowTracker {
	return t.traffic.begin(m, out, t.trace(rule, m.OutboundChain))
}

func (r *record) AttachFlow(tun.FlowHandle)     {}
func (r *record) FlowEstablished()              {}
func (r *record) CountForward(n int)            { r.upload(int64(n)) }
func (r *record) CountReverse(n int)            { r.download(int64(n)) }
func (r *record) CloseFlow(tun.FlowCloseReason) { r.finish() }
