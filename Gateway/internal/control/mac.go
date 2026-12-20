package control

import (
	"crypto/rand"
	"crypto/subtle"
	"errors"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"dev.shisheng.homoproxy/gateway/internal/worker"
	"google.golang.org/protobuf/proto"
)

// Only the exact two addresses assigned by the daemon may enter over the
// extension stream. Neither address can be learned from the Ethernet side.
type localIPs struct{ v4, v6 netip.Addr }

func parseLocalIPs(list []string) (localIPs, error) {
	if len(list) == 2 {
		v4, e4 := netip.ParseAddr(list[0])
		v6, e6 := netip.ParseAddr(list[1])
		if e4 == nil && e6 == nil && v4.Is4() && v4.IsPrivate() && v6.Is6() && v6.IsPrivate() && !v6.Is4In6() && v6.Zone() == "" {
			return localIPs{v4, v6}, nil
		}
	}
	return localIPs{}, errors.New("本机代理地址无效")
}

func (a localIPs) owns(ip netip.Addr) bool {
	return ip.IsValid() && (ip == a.v4 || ip == a.v6)
}

func (a localIPs) reserved(ip netip.Addr) bool {
	return netip.PrefixFrom(a.v4, 30).Contains(ip) || netip.PrefixFrom(a.v6, 126).Contains(ip)
}

type macGrant struct {
	token    [32]byte
	until    time.Time
	ips      localIPs
	revision int64
	epoch    string
}

type macClient struct {
	ips     localIPs
	conn    net.Conn
	target  atomic.Pointer[session]
	replies chan []byte
	done    chan struct{}
	once    sync.Once
}

func (c *macClient) close() {
	c.once.Do(func() { close(c.done); _ = c.conn.Close() })
}

// A slow or disappearing extension must never block LAN replies.
func (c *macClient) queue(packet []byte) bool {
	select {
	case <-c.done:
		return false
	case c.replies <- append([]byte(nil), packet...):
		return true
	default:
		return false
	}
}

func (u *uplink) deliver(packet []byte) error {
	s := u.owner.Load()
	if s == nil || !u.active.Load() {
		return nil
	}
	ip := endpoint(packet, true)
	if u.local.reserved(ip) {
		if client := s.macClient.Load(); client != nil && client.ips.owns(ip) && client.target.Load() == s && !client.queue(packet) {
			s.drops.Add(1)
		}
		return nil
	}
	if s.lan == nil || s.linkFailure.Load() != nil {
		return nil
	}
	m := (*u.routes.Load())[ip]
	if !m.Valid() {
		return nil
	}
	frame := s.lan.ReturnTo(packet, m, s.plat.now())
	if len(frame) == 0 || !u.active.Load() || u.owner.Load() != s {
		return nil
	}
	return s.link.Write(frame)
}

// The server lock serializes handoffs. A session with no LAN owns only
// the core, never a VM interface, DHCP clock or Ethernet receiver.
func (s *Server) soloSession(change *pb.Change) *session {
	only := &session{plat: s.platform, change: change, quitting: make(chan struct{})}
	for _, port := range s.ports {
		if port.Name == change.Config.Port {
			only.portMAC = port.MAC
			break
		}
	}
	physical := physicalInput(change.Config.Port, s.ports)
	only.physical.Store(&physical)
	return only
}

// The source must not recreate the worker on its next maintenance tick.
// No packet callback acquires a core lock while returning a reply.
func (to *session) adopt(from *session) {
	from.coreMu.Lock()
	defer from.coreMu.Unlock()
	to.coreMu.Lock()
	defer to.coreMu.Unlock()
	from.transferred = true
	to.transferred = false
	to.current, from.current = from.current, nil
	client := from.macClient.Swap(nil)
	to.macClient.Store(client)
	if to.current != nil {
		to.current.owner.Store(to)
	}
	if client != nil {
		client.target.Store(to)
	}
}

func (c *macClient) forward(packet []byte) {
	s := c.target.Load()
	if s == nil {
		return
	}
	if !c.ips.owns(endpoint(packet, false)) {
		s.drops.Add(1)
		return
	}
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	if s.transferred || s.current == nil || s.macClient.Load() != c || c.target.Load() != s {
		return
	}
	if err := s.current.Input(packet); err != nil {
		s.drops.Add(1)
	}
}

func (s *Server) packetSession() *session {
	if s.live != nil {
		return s.live
	}
	return s.solo
}

// DisableLocal is used when launchd cannot vend the signed packet channel.
func (s *Server) DisableLocal() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.localUnavailable = true
	s.grant = nil
	s.releaseLocal()
}

func (s *Server) grantLocal(ips localIPs) []byte {
	g := &macGrant{ips: ips, until: s.platform.now().Add(5 * time.Minute), revision: s.change.Revision, epoch: s.epoch}
	rand.Read(g.token[:])
	s.grant = g
	return append([]byte(nil), g.token[:]...)
}

func (s *Server) attachLocal(conn net.Conn, token [32]byte) *macClient {
	s.mu.Lock()
	defer s.mu.Unlock()
	grant := s.grant
	if s.closing || grant == nil || subtle.ConstantTimeCompare(grant.token[:], token[:]) != 1 {
		return nil
	}
	s.grant = nil
	if s.client != nil || !s.platform.now().Before(grant.until) || s.change.Revision != grant.revision ||
		s.scan(true) != nil || s.epoch != grant.epoch {
		return nil
	}
	change, _, err := resolveLocal(s.change, s.ports)
	if err != nil {
		return nil
	}
	sess := s.live
	if sess == nil {
		sess = s.soloSession(change)
	}
	sess.ensure()
	sess.coreMu.Lock()
	ok := sess.current != nil && sess.current.local == grant.ips && sess.current.active.Load()
	sess.coreMu.Unlock()
	if !ok {
		if s.live == nil {
			sess.stop()
		}
		return nil
	}
	c := &macClient{ips: grant.ips, conn: conn, replies: make(chan []byte, 256), done: make(chan struct{})}
	if s.live == nil {
		s.solo = sess
	}
	s.client = c
	sess.macClient.Store(c)
	c.target.Store(sess)
	return c
}

func (s *Server) detachLocal(c *macClient) {
	c.close()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.client != c {
		return
	}
	s.releaseLocal()
}

func (s *Server) releaseLocal() {
	if c := s.client; c != nil {
		s.client = nil
		if target := c.target.Swap(nil); target != nil {
			target.macClient.CompareAndSwap(c, nil)
		}
		c.close()
	}
	if s.solo != nil {
		s.solo.stop()
		s.solo = nil
	}
}

// Called under the server lock, before publishing new physical addresses
// to the shared stack. The provider cannot silently switch to a different
// source on an already authenticated stream.
func (s *Server) checkLocalAddresses() {
	change, port, err := resolveLocal(s.change, s.ports)
	session := s.packetSession()
	if err == nil && session != nil && (session.portMAC == "" || strings.EqualFold(port.MAC, session.portMAC)) &&
		(s.solo == nil || sameLink(s.solo.change.Config, change.Config)) {
		_, raw, layoutErr := profile.LocalLayout(change.Config, s.localInput(change.Config))
		ips, parseErr := parseLocalIPs(raw)
		if layoutErr == nil && parseErr == nil && ips == s.client.ips {
			return
		}
	}
	s.releaseLocal()
	s.record("warning", "本机", "网口或本机代理地址已变化，请重新连接本机代理")
}

// Keep the Mac bound to its verified physical service, including while
// the management window is closed. scan can itself detach a stale client.
func (s *Server) maintainLocal() {
	err := s.scan(true)
	if s.solo == nil {
		return
	}
	next, _, portErr := resolveLocal(s.change, s.ports)
	if err != nil || portErr != nil || !sameLink(s.solo.change.Config, next.Config) {
		s.releaseLocal()
		s.record("warning", "本机", "网口已变化，本机代理已断开")
		return
	}
	s.solo.refreshInput(physicalInput(next.Config.Port, s.ports))
	if s.change.LocalOnly && next.Config.Dns != s.solo.change.Config.Dns {
		if err := s.solo.configure(next, false); err != nil {
			s.releaseLocal()
			s.record("warning", "本机", "DNS 变更未能应用，本机代理已断开")
			return
		}
	}
	s.solo.ensure()
}

// ServeLocal accepts only the signed provider's anonymous socket. The user
// must also have requested a fresh one-time ticket over the management RPC.
func (s *Server) ServeLocal(conn net.Conn) {
	defer conn.Close()
	if conn.SetReadDeadline(time.Now().Add(5*time.Second)) != nil {
		return
	}
	var token [32]byte
	if _, err := io.ReadFull(conn, token[:]); err != nil {
		return
	}
	c := s.attachLocal(conn, token)
	clear(token[:])
	if c == nil {
		return
	}
	defer s.detachLocal(c)
	if conn.SetWriteDeadline(time.Now().Add(3*time.Second)) != nil {
		return
	}
	if n, err := conn.Write([]byte{1}); err != nil || n != 1 {
		return
	}
	if conn.SetDeadline(time.Time{}) != nil {
		return
	}
	pipe := worker.NewPacketStream(conn)
	go func() {
		defer c.close()
		for {
			select {
			case <-c.done:
				return
			case packet := <-c.replies:
				if pipe.Send(packet) != nil {
					return
				}
			}
		}
	}()
	_ = pipe.Receive(c.forward)
}

// A snapshot belongs to one worker. Split source counters and histories at
// the management boundary only. Selector choices and DNS health are shared.
func (s *session) splitTraffic() (*api.Traffic, *api.Traffic, string) {
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	if s.current == nil {
		return &api.Traffic{}, nil, s.fault
	}
	all := s.current.Snapshot()
	if all == nil {
		return &api.Traffic{}, nil, s.fault
	}
	home := proto.CloneOf(all)
	home.Devices = nil
	home.Connections = nil
	local := &api.Traffic{Running: all.Running, CurrentNode: all.CurrentNode, Groups: all.Groups, LastError: all.LastError,
		DnsFailures: all.DnsFailures, ProxyFailures: all.ProxyFailures, TailscaleLoginUrl: all.TailscaleLoginUrl,
		Tailscale: all.Tailscale}
	pair := s.current.local
	isMac := func(raw string) bool { addr, err := netip.ParseAddr(raw); return err == nil && pair.owns(addr) }
	for _, d := range all.Devices {
		if !isMac(d.Source) {
			home.Devices = append(home.Devices, d)
			continue
		}
		local.Devices = append(local.Devices, d)
		local.UploadBytes += d.UploadBytes
		local.DownloadBytes += d.DownloadBytes
		local.TcpConnections += d.TcpConnections
		local.UdpConnections += d.UdpConnections
	}
	home.UploadBytes = max(0, all.UploadBytes-local.UploadBytes)
	home.DownloadBytes = max(0, all.DownloadBytes-local.DownloadBytes)
	home.TcpConnections = max(0, all.TcpConnections-local.TcpConnections)
	home.UdpConnections = max(0, all.UdpConnections-local.UdpConnections)
	for _, flow := range all.Connections {
		if isMac(flow.Source) {
			local.Connections = append(local.Connections, flow)
		} else {
			home.Connections = append(home.Connections, flow)
		}
	}
	return home, local, s.fault
}

// Bind every route compilation (including background retries) to the
// explicit choices recorded with this exact profile.
func managedInput(change *pb.Change, input profile.Input) profile.Input {
	input.Shared = !change.LocalOnly
	input.Local = change.LocalOnly
	input.DynamicNeighbors = !change.LocalOnly
	input.FileRouting = change.FileRouting
	input.AllowEndpointAccess = change.AllowEndpointAccess
	return input
}
