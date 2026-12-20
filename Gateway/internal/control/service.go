package control

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"sync"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"dev.shisheng.homoproxy/gateway/internal/peerauth"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
)

type Server struct {
	pb.UnimplementedGatewayServer
	mu                sync.Mutex
	platform          platform
	store             Storage
	auth              func(context.Context) (uint32, bool)
	state             serviceState
	change            *pb.Change
	live              *session
	solo              *session // the same worker, while no VM is attached
	client            *macClient
	grant             *macGrant
	localUnavailable  bool
	ports             []vmbridge.Interface
	epoch             string
	lastScan, retryAt time.Time
	scanFault         string
	failure, observed string
	closing           bool
}

func New(store Storage) (*Server, error) { return newServer(store, nativePlatform(), peerauth.User) }

func newServer(store Storage, p platform, auth func(context.Context) (uint32, bool)) (*Server, error) {
	state, change, err := store.loadProfile()
	if err != nil {
		return nil, err
	}
	s := &Server{platform: p, store: store, state: state, change: change, auth: auth}
	if state.Unclean && state.LastAlive > 0 {
		last := time.Unix(state.LastAlive, 0).Local().Format("01-02 15:04")
		s.record("warning", "系统", "上次运行意外中断，最后记录 "+last)
	}
	return s, nil
}

func (s *Server) authorize(ctx context.Context) (uint32, error) {
	if s.closing {
		return 0, status.Error(codes.Unavailable, "服务正在退出")
	}
	uid, ok := s.auth(ctx)
	if !ok || uid == 0 || (s.state.Owner != 0 && uid != s.state.Owner) {
		return 0, status.Error(codes.PermissionDenied, "管理权限不足")
	}
	return uid, nil
}

func (s *Server) record(level, category, message string) {
	item := event{s.platform.now().Unix(), level, category, message}
	s.state.History = append([]event{item}, s.state.History...)
	if len(s.state.History) > 180 {
		s.state.History = s.state.History[:180]
	}
}

func (s *Server) persist() error {
	if s.change.Config != nil {
		encoded, err := proto.Marshal(s.change)
		if err != nil {
			return status.Error(codes.Internal, "配置保存失败")
		}
		s.state.Profile = encoded
	}
	s.state.LastAlive = s.platform.now().Unix()
	s.state.Unclean = !s.closing
	if err := s.store.write("state", s.state); err != nil {
		return status.Error(codes.Internal, "无法写入家庭服务设置")
	}
	return nil
}

func (s *Server) scan(force bool) error {
	now := s.platform.now()
	ttl := 8 * time.Second
	if s.scanFault != "" {
		ttl = time.Second
	}
	if s.platform.ports == nil || !force && !s.lastScan.IsZero() && now.Sub(s.lastScan) < ttl {
		return nil
	}
	ports, err := s.platform.ports()
	s.scanFault = ""
	if err != nil {
		ports = nil
		err = inventoryProblem(err)
		s.scanFault = err.Error()
	}
	previousEpoch := s.epoch
	s.ports = ports
	s.epoch = linkEpoch(ports)
	s.lastScan = now
	if s.client != nil && (err != nil || s.epoch != previousEpoch) {
		s.checkLocalAddresses()
	}
	if s.live != nil {
		if err == nil {
			err = s.live.protect(ports)
		}
		if err != nil {
			s.live.fail(err.Error())
		}
	}
	return err
}

func (s *Server) start() error {
	if s.change.LocalOnly {
		return errors.New("请先设置家庭网关")
	}
	if err := s.scan(true); err != nil {
		return err
	}
	if s.live != nil {
		return nil
	}
	c := s.change.Config
	if _, err := requirePort(c, s.ports); err != nil {
		return err
	}
	key := leaseKey(c)
	leases, err := s.store.loadLeases(key, s.platform.now())
	if err != nil {
		return errors.New("无法读取已保存的租约")
	}
	instance, err := openSession(s.platform, s.change, s.state.DHCP, leases, func(v lan.State) error { return s.store.write(key, v) }, s.solo)
	if err != nil {
		return err
	}
	if s.solo != nil {
		s.solo.stop()
		s.solo = nil
	}
	s.live = instance
	s.failure = ""
	s.record("info", "网关", "已开始检查 VM 地址")
	return nil
}

func (s *Server) stop() {
	if s.live != nil {
		if !s.closing && s.client != nil {
			s.solo = s.soloSession(s.change)
			s.solo.adopt(s.live)
		}
		s.live.stop()
		s.live = nil
	}
}

// Run restores the operator's last explicit selection only after the original
// interface, host address and subnet have been identified.
func (s *Server) Run(ctx context.Context) {
	s.maintain()
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			s.Close()
			return
		case <-t.C:
			s.maintain()
		}
	}
}

func (s *Server) maintain() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closing {
		return
	}
	now := s.platform.now()
	if s.solo != nil {
		s.maintainLocal()
	}
	if s.live != nil {
		// Refresh the host's physical identities on the service clock,
		// independently of UI polling and the idle inventory cache.
		s.scan(true)
		problem := ""
		if failure := s.live.linkFailure.Load(); failure != nil {
			problem = *failure
		}
		st := s.live.lan.Status(now)
		if st.VMConflict.Valid() {
			_ = s.store.disarm()
			problem = health(st, s.state.DHCP)
			s.state.Enabled = false
			s.state.DHCP = false
			s.change.Revision++
		}
		if problem != "" {
			s.stop()
			s.failure = problem
			s.retryAt = now.Add(12 * time.Second)
		} else if st.OtherDHCP.IsValid() && s.state.DHCP {
			// The packet layer has already stopped. Persist the stop before
			// any subsequent process restart can re-enable the responder.
			s.state.DHCP = false
			s.change.Revision++
			_ = s.store.disarm()
			s.failure = health(st, false)
			_ = s.live.configure(s.change, false)
		}
	}
	if s.live == nil && s.state.Enabled && !now.Before(s.retryAt) {
		if err := s.start(); err != nil {
			s.noteStartError(err)
			s.retryAt = now.Add(15 * time.Second)
		}
	}
	if s.state.Owner == 0 {
		return
	}
	fault := s.currentFailure()
	if s.live != nil {
		if reason := health(s.live.lan.Status(now), s.state.DHCP); reason != "" {
			fault = reason
		}
	}
	if active := s.packetSession(); active != nil && fault == "" && active.coreMu.TryLock() {
		if active.fault != "" {
			fault = active.fault
		} else if active.current != nil {
			fault = proxyIssue(active.current.Snapshot())
		}
		active.coreMu.Unlock()
	}
	if s.observed != fault {
		if fault != "" {
			s.record("warning", "诊断", fault)
		} else if s.observed != "" {
			s.record("info", "诊断", "故障已恢复")
		}
		s.observed = fault
		s.state.LastAlive = 0
	}
	if now.Unix()-s.state.LastAlive >= 60 || s.state.LastAlive == 0 {
		if s.persist() != nil {
			s.stop()
			s.failure = "无法保存服务状态"
			s.state.Enabled = false
			s.state.DHCP = false
		}
	}
}

func (s *Server) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closing {
		return
	}
	s.closing = true
	s.grant = nil
	s.releaseLocal()
	s.stop()
	if s.state.Owner != 0 {
		s.record("info", "系统", "家庭服务进程正常退出")
		_ = s.persist()
	}
}

func (s *Server) Apply(ctx context.Context, in *pb.Change) (*pb.Status, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	uid, err := s.authorize(ctx)
	if err != nil {
		return nil, err
	}
	if in == nil || in.Config == nil || in.Revision != s.change.Revision {
		return nil, stale()
	}
	change := proto.CloneOf(in)
	cfg := change.Config
	if change.LocalOnly && (!validLocalOnly(cfg) || s.state.Enabled || s.state.DHCP) {
		return nil, bad("请先停止家庭服务并检查家庭网关设置")
	}
	if s.live != nil && !sameLink(s.change.Config, cfg) {
		return nil, bad("请先停止家庭服务，再更换网段或网关地址")
	}
	// Revalidate even identical drafts: physical addresses can move without
	// a profile revision. Offline drafts are still allowed when a port is absent.
	if err := s.scan(true); err != nil {
		return nil, bad(err.Error())
	}
	if err := rejectHostClient(cfg, physicalHost(s.ports)); err != nil {
		return nil, bad(err.Error())
	}
	if proto.Equal(s.change, change) {
		return s.snapshot(), nil
	}
	mac := placeholderMAC(cfg)
	if s.live != nil {
		mac = s.live.link.MAC()
	}
	effective := change
	if change.LocalOnly {
		effective, _, err = resolveLocal(change, s.ports)
		if err != nil {
			return nil, bad(err.Error())
		}
	} else if _, err := parseSettings(cfg, mac, false); err != nil {
		return nil, bad("网络地址或设备保留设置有误")
	}
	input := managedInput(effective, s.localInput(effective.Config))
	// Offline gateway validation needs a temporary ULA. A real session
	// always compiles again using the address of the actual VM interface.
	if effective.Config.Ipv6 && s.live == nil {
		input.DNS6 = lan.DNS6(mac)
	}
	if s.live != nil {
		input.MTU = s.live.link.MTU()
	}
	gateway, err := profile.Build(effective.Config, change.SingBox, input)
	if err != nil {
		return nil, bad(sanitized(err.Error()))
	}
	if active := s.packetSession(); active != nil {
		active.coreMu.Lock()
		if active.current != nil {
			err = active.current.Check(gateway)
		} else {
			err = s.checkConfig(gateway)
		}
		active.coreMu.Unlock()
	} else {
		err = s.checkConfig(gateway)
	}
	if err != nil {
		return nil, bad("sing-box 未通过配置检查")
	}
	if ctx.Err() != nil {
		return nil, status.FromContextError(ctx.Err()).Err()
	}
	if s.live == nil {
		if err := s.scan(true); err != nil {
			return nil, bad(err.Error())
		}
		if err := rejectHostClient(cfg, physicalHost(s.ports)); err != nil {
			return nil, bad(err.Error())
		}
		if change.LocalOnly || s.solo != nil {
			latest, _, err := resolveLocal(change, s.ports)
			if err != nil {
				return nil, bad(err.Error())
			}
			if !proto.Equal(latest, effective) {
				return nil, stale()
			}
		}
	}
	old, oldChange := s.state, s.change
	if !sameLink(oldChange.Config, cfg) {
		s.state.DHCP = false
		s.state.Enabled = false
	}
	change.Revision++
	effective.Revision = change.Revision
	var previousRuntime *pb.Change
	if active := s.packetSession(); active != nil {
		previousRuntime = active.change
		if err := active.configure(effective, s.state.DHCP); err != nil {
			s.state = old
			return nil, bad(sanitized(err.Error()))
		}
	}
	s.state.Owner = uid
	s.change = change
	s.record("info", "配置", "已应用代理和设备设置")
	if err = s.persist(); err != nil {
		s.state = old
		s.change = oldChange
		if active := s.packetSession(); active != nil && active.configure(previousRuntime, old.DHCP) != nil {
			s.releaseLocal()
			s.stop()
			s.failure = "设置恢复失败，家庭服务已停止"
		}
		return nil, err
	}
	return s.snapshot(), nil
}

func (s *Server) checkConfig(config string) error {
	v, err := s.platform.worker(func([]byte) error { return nil })
	if err != nil {
		return err
	}
	defer v.Close()
	return v.Check(config)
}

func (s *Server) SetState(ctx context.Context, a *pb.Action) (*pb.Status, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.authorize(ctx); err != nil {
		return nil, err
	}
	if a == nil || a.Revision != s.change.Revision {
		return nil, stale()
	}
	if s.change.Config == nil || s.change.LocalOnly {
		return nil, bad("请先应用家庭设置")
	}
	if s.live != nil && a.Operation != pb.Action_START {
		// A stop or pause must remain possible even if the port disappeared.
		if err := s.scan(true); err != nil {
			if a.Operation == pb.Action_ENABLE_DHCP {
				return nil, bad(err.Error())
			}
			if a.Operation == pb.Action_PAUSE_DHCP {
				// The port went away between the last snapshot and this
				// request. Retire it, keeping only gateway retry intent.
				s.stop()
				s.failure = err.Error()
				s.retryAt = s.platform.now().Add(12 * time.Second)
			}
		}
	}
	old := s.state
	oldFailure := s.failure
	switch a.Operation {
	case pb.Action_START:
		if err := s.start(); err != nil {
			s.noteStartError(err)
			s.record("warning", "网关", err.Error())
			_ = s.persist()
			return nil, bad(err.Error())
		}
		s.state.Enabled = true
	case pb.Action_STOP:
		s.state.Enabled = false
		s.state.DHCP = false
		s.failure = ""
		s.record("info", "网关", "已停止家庭服务")
	case pb.Action_ENABLE_DHCP, pb.Action_PAUSE_DHCP:
		enable := a.Operation == pb.Action_ENABLE_DHCP
		if enable && s.live == nil {
			return nil, bad("请先启动 VM 网关")
		}
		if enable && (!a.Confirmed || !s.live.lan.Status(s.platform.now()).VMReady) {
			return nil, bad("请确认 VM 地址就绪，原路由器已关闭 DHCP")
		}
		if enable && s.live.lan.Status(s.platform.now()).OtherDHCP.IsValid() {
			return nil, bad("发现其他 DHCP，请暂停后重试")
		}
		s.state.DHCP = enable
		if enable {
			s.failure = ""
			s.record("info", "DHCP", "正在检查是否存在其他地址分配服务")
		} else {
			s.record("info", "DHCP", "已暂停地址分配")
		}
	default:
		return nil, bad("未知操作")
	}
	s.change.Revision++
	if a.Operation == pb.Action_STOP || a.Operation == pb.Action_PAUSE_DHCP {
		if err := s.store.disarm(); err != nil {
			s.stop()
			s.state.DHCP = false
			s.state.Enabled = false
			s.failure = "停用标记写入失败，请检查存储状态"
			_ = s.persist()
			return nil, status.Error(codes.Internal, "无法保存停用标记")
		}
	}
	// Store intent before enabling DHCP. A failed durable pause also stops
	// replies for the current session and surfaces a fault to the operator.
	if err := s.persist(); err != nil {
		s.state = old
		s.change.Revision--
		s.failure = oldFailure
		if a.Operation != pb.Action_ENABLE_DHCP {
			s.stop()
			s.state.Enabled = false
			s.state.DHCP = false
			s.failure = "持久化失败，请检查后台服务"
		}
		return nil, err
	}
	if a.Operation == pb.Action_ENABLE_DHCP {
		if err := s.store.write("dhcp-armed", permitKey(s.change, s.state.Owner)); err != nil {
			s.state.DHCP = false
			_ = s.store.disarm()
			_ = s.persist()
			_ = s.live.configure(s.change, false)
			return nil, status.Error(codes.Internal, "无法保存 DHCP 启用状态")
		}
	}
	if a.Operation == pb.Action_STOP {
		s.stop()
	}
	if s.live != nil && (a.Operation == pb.Action_ENABLE_DHCP || a.Operation == pb.Action_PAUSE_DHCP) {
		if err := s.live.configure(s.change, s.state.DHCP); err != nil {
			s.state.DHCP = false
			_ = s.store.disarm()
			s.failure = "地址分配设置未能应用"
			if s.live.configure(s.change, false) != nil {
				s.stop()
				s.state.Enabled = false
			}
			_ = s.persist()
			return nil, bad(s.failure)
		}
	}
	return s.snapshot(), nil
}

func stale() error             { return status.Error(codes.Aborted, "设置已经变化，请刷新后重试") }
func bad(message string) error { return status.Error(codes.FailedPrecondition, message) }

func (s *Server) LocalProfile(ctx context.Context, _ *pb.Empty) (*pb.LocalSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.authorize(ctx); err != nil {
		return nil, err
	}
	if s.localUnavailable {
		return nil, bad("本机代理通信不可用，请检查后台服务和扩展签名")
	}
	if err := s.scan(true); err != nil {
		return nil, bad(err.Error())
	}
	effective, port, err := resolveLocal(s.change, s.ports)
	if err != nil {
		return nil, bad(err.Error())
	}
	c := effective.Config
	input := s.localInput(c)
	// A newly acquired LAN address could now be a proxy or DNS server.
	// Revalidate before issuing even a short-lived handoff ticket.
	if _, err := profile.Build(c, s.change.SingBox, managedInput(effective, input)); err != nil {
		return nil, bad(sanitized(err.Error()))
	}
	// The Mac tunnel is dual stack even when client IPv6 takeover is off.
	excluded, err := localIPv6(port, input.DNS6)
	if err != nil {
		return nil, bad(err.Error())
	}
	raw, addresses, err := profile.LocalLayout(c, input)
	if err != nil {
		return nil, bad("无法生成本机配置")
	}
	ips, err := parseLocalIPs(addresses)
	if err != nil {
		return nil, bad(err.Error())
	}
	if s.client != nil && s.client.ips != ips {
		return nil, bad("本机地址已变化，请重新连接本机代理")
	}
	ip, err := netip.ParseAddr(c.Host)
	if err != nil {
		return nil, bad("请检查本机地址")
	}
	return &pb.LocalSettings{Config: raw, Ticket: s.grantLocal(ips), Lan: netip.PrefixFrom(ip, int(c.Prefix)).Masked().String(),
		LanIpv6: excluded, Revision: s.change.Revision}, nil
}

func (s *Server) Inspect(ctx context.Context, _ *pb.Empty) (*pb.Status, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.authorize(ctx); err != nil {
		return nil, err
	}
	return s.snapshot(), nil
}

func (s *Server) Watch(_ *pb.Empty, stream grpc.ServerStreamingServer[pb.Status]) error {
	t := time.NewTicker(time.Second)
	defer t.Stop()
	for {
		response, err := s.Inspect(stream.Context(), nil)
		if err != nil {
			return err
		}
		if err = stream.Send(response); err != nil {
			return err
		}
		select {
		case <-stream.Context().Done():
			return stream.Context().Err()
		case <-t.C:
		}
	}
}

func (s *Server) snapshot() *pb.Status {
	s.scan(false)
	r := &pb.Status{Revision: s.change.Revision, Running: s.live != nil, DesiredRunning: s.state.Enabled, DhcpEnabled: s.state.DHCP,
		Fault: s.currentFailure(), LinkEpoch: s.epoch, FileRouting: s.change.FileRouting, LocalAttached: s.client != nil}
	if s.change.Config != nil {
		r.Config = proto.CloneOf(s.change.Config)
	}
	for _, p := range s.ports {
		r.Ports = append(r.Ports, &pb.Port{Name: p.Name, DisplayName: p.DisplayName, Kind: p.Kind, Ipv4: slices.Clone(p.IPv4), Up: p.Up && p.Running})
	}
	for _, e := range s.state.History {
		r.Events = append(r.Events, &pb.Event{Time: e.Time, Level: e.Level, Category: e.Category, Message: e.Message})
	}
	if s.live == nil {
		if s.solo != nil && s.client != nil {
			_, local, issue := s.solo.splitTraffic()
			r.LocalTraffic = local
			if r.Fault == "" {
				r.Fault = issue
			}
			if r.Fault == "" {
				r.Fault = proxyIssue(local)
			}
		}
		return r
	}
	st := s.live.lan.Status(s.platform.now())
	r.Ready = st.VMReady
	r.DhcpReady = st.DHCPReady
	r.Ipv6Ready = st.IPv6Ready
	r.RouterSeen = st.RouterSeen
	r.DroppedPackets = s.live.drops.Load()
	r.VmMac = lan.MAC(s.live.link.MAC()).String()
	if r.Config.Ipv6 {
		r.Dns6 = lan.DNS6(s.live.link.MAC()).String()
	}
	if warning := health(st, s.state.DHCP); warning != "" {
		r.Fault = warning
	}
	for _, d := range st.Devices {
		device := &pb.Device{Mac: d.MAC.String(), Hostname: d.Hostname, Ipv4: visible(d.IPv4), LastSeen: stamp(d.LastSeen), Expires: stamp(d.LeaseUntil), Granted: d.Granted, Seen4: d.Seen4, Seen6: d.Seen6, Advertised: d.Advertised}
		for _, ip := range d.IPv6 {
			device.Ipv6 = append(device.Ipv6, ip.String())
		}
		r.Devices = append(r.Devices, device)
	}
	traffic, local, problem := s.live.splitTraffic()
	r.Traffic = traffic
	if s.client != nil {
		r.LocalTraffic = local
	}
	if r.Fault == "" {
		r.Fault = problem
	}
	if r.Fault == "" {
		r.Fault = proxyIssue(traffic)
	}
	return r
}

// Errors are classified inside the worker. Never reflect raw node or DNS
// errors into user notifications, saved history or admin RPC replies.
func proxyIssue(t *api.Traffic) string {
	switch {
	case t.GetLastError() != "":
		return "代理处理异常，请检查节点"
	case t.GetDnsFailures() >= 3:
		return "最近一分钟 DNS 多次解析失败"
	case t.GetProxyFailures() >= 3:
		return "最近一分钟代理多次连接失败"
	default:
		return ""
	}
}
