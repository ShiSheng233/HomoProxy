package control

import (
	"context"
	"errors"
	"maps"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
	"dev.shisheng.homoproxy/gateway/internal/worker"
	"google.golang.org/protobuf/proto"
)

type link interface {
	MAC() [6]byte
	MTU() int
	Read() ([]byte, error)
	Write([]byte) error
	WriteBatch([][]byte) (int, error)
	Close() error
}
type process interface {
	Check(string) error
	StartTraced(string, *api.RouteBook) error
	Input([]byte) error
	Snapshot() *api.Traffic
	TestLatency(context.Context, *pb.LatencyRequest) (*pb.LatencyReply, error)
	Close() error
	Done() <-chan struct{}
}
type platform struct {
	open   func(string) (link, error)
	ports  func() ([]vmbridge.Interface, error)
	worker func(func([]byte) error) (process, error)
	now    func() time.Time
}

func nativePlatform() platform {
	return platform{
		open:  func(n string) (link, error) { return vmbridge.Open(n) },
		ports: vmbridge.Interfaces, now: time.Now,
		worker: func(f func([]byte) error) (process, error) { return worker.New(f) },
	}
}

type datagram struct {
	packet  []byte
	mac     lan.MAC
	version uint64
}

// The link and the DHCP clock stay independent of the worker's IPC queue.
// Reloading a profile or resolving a remote rule set must not block renewals.
type session struct {
	plat        platform
	link        link
	portMAC     string
	physical    atomic.Pointer[profile.Input]
	lan         *lan.Server
	persist     func(lan.State) error
	ioMu        sync.Mutex
	quitting    chan struct{}
	once        sync.Once
	tasks       sync.WaitGroup
	incoming    chan datagram
	version     atomic.Uint64
	linkFailure atomic.Pointer[string]
	drops       atomic.Int64
	coreMu      sync.Mutex
	current     *uplink
	macClient   atomic.Pointer[macClient]
	transferred bool
	change      *pb.Change
	fault       string
	retryAt     time.Time
	remapAt     time.Time
}

type uplink struct {
	book *api.RouteBook
	process
	active  atomic.Bool
	owner   atomic.Pointer[session]
	local   localIPs
	routes  atomic.Pointer[map[netip.Addr]lan.MAC]
	profile string
}

var errNeighborUpdate = errors.New("设备地址更新失败，已阻止新地址的流量")

func openSession(p platform, c *pb.Change, enable bool, leases lan.State, save func(lan.State) error, previous ...*session) (*session, error) {
	l, err := p.open(c.Config.Port)
	if err != nil {
		if errors.Is(err, vmbridge.ErrEnumeration) {
			return nil, inventoryProblem(err)
		}
		return nil, errors.New(bridgeMessage(err, "无法创建 VM 网关，请检查网络设置后重试"))
	}
	cfg, err := parseSettings(c.Config, l.MAC(), enable)
	if err != nil {
		l.Close()
		return nil, errors.New("网关或设备设置与虚拟网卡冲突，请检查配置")
	}
	server, err := lan.New(cfg, leases)
	if err != nil {
		l.Close()
		return nil, errors.New("原租约与新网络设置冲突")
	}
	s := &session{plat: p, link: l, lan: server, persist: save, change: c, quitting: make(chan struct{}), incoming: make(chan datagram, 1024)}
	if p.ports != nil {
		// Recheck after opening vmnet, before any probe or restored lease
		// can produce a frame. A USB adapter may have changed during open.
		ports, scanErr := p.ports()
		if scanErr != nil {
			l.Close()
			return nil, inventoryProblem(scanErr)
		}
		port, err := requirePort(c.Config, ports)
		if err != nil {
			l.Close()
			return nil, err
		}
		s.portMAC = port.MAC
		if err := s.protect(ports); err != nil {
			l.Close()
			return nil, err
		}
	}
	// Probe the fixed VM address immediately, even before there are any clients.
	if !s.handle(nil) {
		s.stop()
		if issue := s.linkFailure.Load(); issue != nil {
			return nil, errors.New(*issue)
		}
		return nil, errors.New("无法检查 VM 地址")
	}
	if len(previous) > 0 && previous[0] != nil {
		s.adopt(previous[0])
		s.coreMu.Lock()
		err := s.update(c, s.owners(), false)
		s.coreMu.Unlock()
		if err != nil {
			previous[0].adopt(s)
			s.stop()
			return nil, err
		}
	}
	s.tasks.Add(3)
	go s.reader()
	go s.clock()
	go s.forward()
	return s, nil
}

func (s *session) fail(message string) { s.linkFailure.CompareAndSwap(nil, &message) }
func (s *session) reader() {
	defer s.tasks.Done()
	for {
		frame, err := s.link.Read()
		if err != nil {
			select {
			case <-s.quitting:
			default:
				s.fail(bridgeMessage(err, "有线网口已断开"))
			}
			return
		}
		if !s.handle(frame) {
			return
		}
	}
}
func (s *session) clock() {
	defer s.tasks.Done()
	t := time.NewTicker(150 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-s.quitting:
			return
		case <-t.C:
			if !s.handle(nil) {
				return
			}
		}
	}
}
func (s *session) handle(frame []byte) bool {
	s.ioMu.Lock()
	defer s.ioMu.Unlock()
	if s.linkFailure.Load() != nil {
		return false
	}
	select {
	case <-s.quitting:
		return false
	default:
	}
	var result lan.Result
	if frame == nil {
		result = s.lan.Tick(s.plat.now())
	} else {
		result = s.lan.Handle(frame, s.plat.now())
	}
	if !s.emit(result) {
		return false
	}
	if len(result.IP) > 0 {
		// Bridge.Read passes an owned frame, never pooled back into vmnet.
		select {
		case s.incoming <- datagram{result.IP, result.Source, s.version.Load()}:
		default:
			s.drops.Add(1)
		}
	}
	return true
}

func (s *session) emit(r lan.Result) bool {
	if r.Dirty {
		if err := s.persist(s.lan.State()); err != nil {
			s.fail("无法保存租约，已停止地址分配")
			return false
		}
	}
	if len(r.Frames) > 0 {
		n, err := s.link.WriteBatch(r.Frames)
		if err != nil || n != len(r.Frames) {
			s.fail(bridgeMessage(err, "网关发送失败"))
			return false
		}
	}
	return true
}

func (s *session) stop() {
	s.once.Do(func() {
		close(s.quitting)
		if s.link != nil {
			s.ioMu.Lock()
			_ = s.emit(s.lan.Shutdown(s.plat.now()))
			s.ioMu.Unlock()
			_ = s.link.Close()
		}
		s.tasks.Wait()
		s.coreMu.Lock()
		if s.current != nil {
			s.current.active.Store(false)
			_ = s.current.Close()
			s.current = nil
		}
		s.coreMu.Unlock()
	})
}

func endpoint(packet []byte, dest bool) netip.Addr {
	if len(packet) < 20 {
		return netip.Addr{}
	}
	switch packet[0] >> 4 {
	case 4:
		i := 12
		if dest {
			i = 16
		}
		return netip.AddrFrom4([4]byte(packet[i:]))
	case 6:
		if len(packet) >= 40 {
			i := 8
			if dest {
				i = 24
			}
			return netip.AddrFrom16([16]byte(packet[i:]))
		}
	}
	return netip.Addr{}
}

func (s *session) forward() {
	defer s.tasks.Done()
	t := time.NewTicker(time.Second)
	defer t.Stop()
	s.ensure()
	for {
		select {
		case <-s.quitting:
			return
		case <-t.C:
			s.ensure()
		case d := <-s.incoming:
			select {
			case <-s.quitting:
				return
			default:
			}
			s.send(d)
		}
	}
}

func (s *session) ensure() {
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	if s.transferred {
		return
	}
	if s.current != nil {
		select {
		case <-s.current.Done():
			s.current.active.Store(false)
			s.current = nil
			s.fault = "代理进程已停止"
		default:
			return
		}
	}
	if s.plat.now().Before(s.retryAt) {
		return
	}
	if err := s.update(s.change, s.owners(), false); err != nil {
		s.fault = "代理启动失败，请检查节点和配置"
		s.retryAt = s.plat.now().Add(10 * time.Second)
	}
}

func (s *session) send(d datagram) {
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	if d.version != s.version.Load() || s.current == nil || s.linkFailure.Load() != nil {
		return
	}
	ip := endpoint(d.packet, false)
	if s.current.local.reserved(ip) || !s.lan.Owns(ip, d.mac, s.plat.now()) {
		return
	}
	routes := *s.current.routes.Load()
	if routes[ip] != d.mac {
		if s.plat.now().Before(s.remapAt) {
			return
		}
		owners := s.owners()
		if owners[ip] != d.mac {
			return
		}
		if err := s.update(s.change, owners, routes[ip].Valid()); err != nil {
			s.remapAt = s.plat.now().Add(3 * time.Second)
			s.fault = "设备规则未生效，已阻止错误分流"
			if errors.Is(err, errNeighborUpdate) {
				s.fault = errNeighborUpdate.Error()
			}
			return
		}
		if !s.lan.Owns(ip, d.mac, s.plat.now()) {
			return
		}
	}
	if s.linkFailure.Load() != nil {
		return
	}
	select {
	case <-s.quitting:
		return
	default:
	}
	if err := s.current.Input(d.packet); err != nil {
		s.drops.Add(1)
	}
}

func (s *session) owners() map[netip.Addr]lan.MAC {
	found := map[netip.Addr]lan.MAC{}
	if s.lan == nil {
		return found
	}
	for _, device := range s.lan.Status(s.plat.now()).Devices {
		if device.IPv4.IsValid() {
			found[device.IPv4] = device.MAC
		}
		for _, ip := range device.IPv6 {
			if ip.IsGlobalUnicast() {
				found[ip] = device.MAC
			}
		}
	}
	return found
}

// All calls hold coreMu. A generation keeps its own reverse map. Once an IP
// changes hands, delayed replies from the old worker can never reach its new owner.
func (s *session) update(c *pb.Change, owners map[netip.Addr]lan.MAC, rotate bool) error {
	sources := map[string][]netip.Addr{}
	for ip, m := range owners {
		if !c.Config.Devices[m.String()].GetManaged() {
			delete(owners, ip)
			continue
		}
		sources[m.String()] = append(sources[m.String()], ip)
	}
	for _, ips := range sources {
		slices.SortFunc(ips, netip.Addr.Compare)
	}
	var input profile.Input
	if physical := s.physical.Load(); physical != nil {
		input = *physical
	}
	input.MTU, input.Sources = 1500, sources
	input = managedInput(c, input)
	if s.link != nil {
		input.MTU = s.link.MTU()
	}
	if s.link != nil && c.Config.Ipv6 {
		input.DNS6 = lan.DNS6(s.link.MAC())
	}
	conf, book, err := profile.BuildTraced(c.Config, c.SingBox, input)
	if err != nil {
		return err
	}
	local, err := parseLocalIPs(book.LocalSources)
	if err != nil {
		return err
	}
	if client := s.macClient.Load(); client != nil && client.ips != local {
		return errors.New("本机代理地址已改变，请先停止本机代理")
	}
	for address := range owners {
		if local.reserved(address) {
			delete(owners, address)
		}
	}
	old := s.current
	if old != nil && !old.active.Load() {
		select {
		case <-old.Done():
			s.current, old = nil, nil
		default:
			return errors.New("代理进程仍在退出")
		}
	}
	if old != nil {
		prior := *old.routes.Load()
		for ip, m := range prior {
			if m != owners[ip] {
				rotate = true
				break
			}
		}
		// Additive address changes can update the active neighbor table
		// without replacing existing TCP/UDP sessions. Never extend the
		// reverse map until the worker accepts that exact table. Recycled
		// or removed addresses still require a new generation above.
		sameProfile, sameOwners := conf == old.profile, maps.Equal(owners, prior)
		if !rotate && old.local == local {
			if !sameProfile || !proto.Equal(old.book, book) {
				if err := old.StartTraced(conf, book); err != nil {
					if !sameProfile {
						return errors.New("代理配置切换失败，已保留原设置")
					}
					if !maps.Equal(old.book.GetNeighbors(), book.GetNeighbors()) {
						return errNeighborUpdate
					}
					return errors.New("分流规则说明更新失败，已保留原记录")
				}
				old.profile = conf
				old.book = book
			}
			if !sameOwners {
				old.routes.Store(&owners)
			}
			s.fault = ""
			s.remapAt = time.Time{}
			return nil
		}
	}
	// Reassignments require a fresh stream and a fresh reverse map. Retire
	// the old one before starting its replacement, including its endpoints.
	if old != nil {
		old.active.Store(false)
		_ = old.Close()
		select {
		case <-old.Done():
		default:
			return errors.New("原代理尚未退出，请稍后再试")
		}
		s.current = nil
	}
	if err := s.startCore(conf, book, local, owners); err != nil {
		// A policy change can revoke a source and require a new packet
		// stream. Restore the old policy with a fresh stream only after
		// the failed one has exited. Never revive a retired callback.
		if old != nil && s.current == nil && c != s.change {
			if restoreErr := s.startCore(old.profile, old.book, old.local, *old.routes.Load()); restoreErr != nil {
				s.fault = "原代理配置恢复失败，正在重试"
				return errors.New(s.fault)
			}
		}
		return err
	}
	s.fault = ""
	s.remapAt = time.Time{}
	return nil
}

func (s *session) startCore(conf string, book *api.RouteBook, local localIPs, owners map[netip.Addr]lan.MAC) error {
	next := &uplink{profile: conf, book: book, local: local}
	next.owner.Store(s)
	next.routes.Store(&owners)
	var err error
	next.process, err = s.plat.worker(next.deliver)
	if err != nil {
		return errors.New("无法创建代理进程")
	}
	if err = next.StartTraced(conf, book); err != nil {
		next.Close()
		select {
		case <-next.Done():
		default:
			s.current = next
		}
		return errors.New("代理配置启动失败")
	}
	next.active.Store(true)
	s.current = next
	return nil
}

func (s *session) configure(c *pb.Change, dhcp bool) error {
	if s.link == nil {
		ports, err := s.plat.ports()
		if err != nil {
			return inventoryProblem(err)
		}
		physical := physicalInput(c.Config.Port, ports)
		s.coreMu.Lock()
		defer s.coreMu.Unlock()
		previous := s.physical.Swap(&physical)
		if err := s.update(c, nil, false); err != nil {
			s.physical.Store(previous)
			return err
		}
		for _, port := range ports {
			if port.Name == c.Config.Port {
				s.portMAC = port.MAC
				break
			}
		}
		s.change = c
		return nil
	}
	if s.plat.ports != nil {
		ports, err := s.plat.ports()
		if err != nil {
			issue := inventoryProblem(err)
			s.fail(issue.Error())
			return issue
		}
		if err := s.protect(ports); err != nil {
			s.fail(err.Error())
			return err
		}
		if err := rejectHostClient(c.Config, physicalHost(ports)); err != nil {
			return err
		}
	}
	network, err := parseSettings(c.Config, s.link.MAC(), dhcp)
	if err != nil {
		return err
	}
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	// A DHCP-only operation must succeed even when the proxy node is down.
	next := c != s.change
	if next {
		if err := s.update(c, s.owners(), false); err != nil {
			return err
		}
	}
	s.ioMu.Lock()
	out, err := s.lan.Configure(network, s.plat.now())
	if err == nil {
		if !s.emit(out) {
			err = errors.New("网关状态保存失败")
			if previous, e := parseSettings(s.change.Config, s.link.MAC(), false); e == nil {
				_, _ = s.lan.Configure(previous, s.plat.now())
			}
		} else if next {
			s.version.Add(1)
			s.change = c
		}
	}
	s.ioMu.Unlock()
	if err != nil && next {
		if s.update(s.change, s.owners(), false) != nil {
			s.fail("原网关规则恢复失败")
		}
	}
	return err
}

func (s *session) traffic() (*api.Traffic, string) {
	s.coreMu.Lock()
	defer s.coreMu.Unlock()
	if s.current == nil {
		return &api.Traffic{}, s.fault
	}
	return s.current.Snapshot(), s.fault
}
