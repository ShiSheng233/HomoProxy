package control

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/worker"
	"google.golang.org/grpc/codes"
	"google.golang.org/protobuf/proto"
)

func (f *rpcFixture) ticket() []byte {
	f.t.Helper()
	layout, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || len(layout.Ticket) != 32 || strings.Contains(layout.Config, rpcSecret) ||
		strings.Contains(layout.Config, "outbounds") || strings.Contains(layout.Config, "route") {
		f.t.Fatalf("invalid or overprivileged layout: %v", err)
	}
	return layout.Ticket
}

// Exercise the real one-time exchange and stream framing over memory only.
func (f *rpcFixture) connectMac(ticket []byte, accepted bool) (net.Conn, func()) {
	f.t.Helper()
	client, daemon := net.Pipe()
	exited := make(chan struct{})
	go func() { defer close(exited); f.service.ServeLocal(daemon) }()
	stop := func() {
		client.Close()
		select {
		case <-exited:
		case <-time.After(3 * time.Second):
			f.t.Error("provider did not stop")
		}
	}
	f.t.Cleanup(stop)
	client.SetDeadline(time.Now().Add(3 * time.Second))
	if n, err := client.Write(ticket); n != len(ticket) || err != nil {
		f.t.Fatal("ticket write failed")
	}
	var reply [1]byte
	_, err := io.ReadFull(client, reply[:])
	if (err == nil && reply[0] == 1) != accepted || !accepted && err != io.EOF {
		f.t.Fatalf("unexpected authentication result: %v", err)
	}
	client.SetDeadline(time.Time{})
	return client, stop
}

func TestMacOneTimeGrants(t *testing.T) {
	f := rpcNewFixture(t)
	f.apply(rpcDraft())
	token := f.ticket()
	f.connectMac(make([]byte, 32), false)
	_, stop := f.connectMac(token, true)
	stop()
	f.connectMac(token, false)
	token = f.ticket()
	f.lab.unix.Add(301)
	f.connectMac(token, false)
	token = f.ticket()
	q := proto.CloneOf(rpcDraft())
	q.Revision = f.inspect().Revision
	q.Config.LeaseHours++
	f.apply(q)
	f.connectMac(token, false)
	token = f.ticket()
	port := *f.lab.port.Load()
	port.IPv6 = []string{"2001:db8:3::1/64"}
	f.lab.port.Store(&port)
	f.connectMac(token, false)
	f.service.DisableLocal()
	_, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	if f.lab.opens.Load() != 0 || f.lab.workers.Load() != 0 {
		t.Fatal("invalid handoffs left resources running")
	}
	if s := f.action(f.inspect().Revision, pb.Action_START, false); !s.Running {
		t.Fatal("unavailable Mac channel disabled household service")
	}
}

func TestMacAndVMShareOneWorkerAcrossStartAndStop(t *testing.T) {
	f := rpcNewFixture(t)
	lab := f.lab
	lab.capture = make(chan []byte, 10)
	rev := f.apply(rpcDraft()).Revision
	client, stop := f.connectMac(f.ticket(), true)
	core := lab.current.Load()
	if s := f.inspect(); !s.LocalAttached || s.Running || s.DhcpEnabled || !s.LocalTraffic.GetRunning() ||
		lab.opens.Load() != 0 || lab.workers.Load() != 1 || core == nil {
		t.Fatal("Mac alone opened the VM or DHCP, or has no running core")
	}
	send := worker.NewPacketStream(client).Send
	exchange := func(src, dst string) {
		t.Helper()
		req := sessFrame(t, sessA, sessVM, sessIP(src), sessIP(dst), 33000, 443, true, nil)[14:]
		if err := send(req); err != nil {
			t.Fatal(err)
		}
		select {
		case data := <-lab.capture:
			if !bytes.Equal(data, req) {
				t.Fatal("wrong packet delivered")
			}
		case <-time.After(2 * time.Second):
			t.Fatal("Mac packet missing")
		}
		resp := sessFrame(t, sessVM, sessA, sessIP(dst), sessIP(src), 443, 33000, true, nil)[14:]
		if err := core.write(resp); err != nil {
			t.Fatal(err)
		}
		client.SetReadDeadline(time.Now().Add(2 * time.Second))
		var n [2]byte
		if _, err := io.ReadFull(client, n[:]); err != nil || int(binary.BigEndian.Uint16(n[:])) != len(resp) {
			t.Fatalf("missing response frame: %v", err)
		}
		data := make([]byte, len(resp))
		if _, err := io.ReadFull(client, data); err != nil || !bytes.Equal(data, resp) {
			t.Fatal("bad response or traffic crossed interfaces")
		}
	}
	exchange("172.19.0.1", "203.0.113.4")
	f.action(rev, pb.Action_START, false)
	ready := f.tick(4)
	if !ready.Ready || !ready.LocalAttached || core != lab.current.Load() || lab.workers.Load() != 1 {
		t.Fatal("attaching the VM replaced the worker")
	}
	f.action(ready.Revision, pb.Action_ENABLE_DHCP, true)
	active := f.tick(2)
	if !active.DhcpReady || !active.LocalAttached {
		t.Fatal("DHCP and Mac tunnel could not run together")
	}
	// Neither spoofed Mac input nor LAN-bound replies may use this path.
	ip := sessIP("192.168.70.75")
	if err := send(sessFrame(t, sessA, sessVM, ip, sessIP("203.0.113.4"), 443, 443, true, nil)[14:]); err != nil {
		t.Fatal(err)
	}
	if err := core.write(sessFrame(t, sessVM, sessA, sessIP("203.0.113.4"), ip, 443, 443, true, nil)[14:]); err != nil {
		t.Fatal(err)
	}
	exchange("fdfe:dcba:9876::1", "2001:db8:2::1")
	lab.traffic.Store(&api.Traffic{Running: true, UploadBytes: 70, DownloadBytes: 30, TcpConnections: 2,
		Devices: []*api.Source{{Source: "172.19.0.1", UploadBytes: 20, DownloadBytes: 3, TcpConnections: 1},
			{Source: "fdfe:dcba:9876::1", UploadBytes: 10, DownloadBytes: 2}, {Source: ip.String(), UploadBytes: 40, DownloadBytes: 25, TcpConnections: 1}},
		Connections: []*api.Flow{{Source: "172.19.0.1"}, {Source: ip.String()}},
		Tailscale:   []*api.TailscaleNetwork{{Tag: "mesh", HomeDerp: "hkg"}}})
	paused := f.action(active.Revision, pb.Action_PAUSE_DHCP, false)
	home, local := paused.Traffic, paused.LocalTraffic
	if paused.DhcpEnabled || !paused.LocalAttached || !paused.Running || len(local.Connections) != 1 || len(home.Connections) != 1 ||
		len(local.Devices) != 2 || len(home.Devices) != 1 || home.UploadBytes != 40 || home.DownloadBytes != 25 || local.UploadBytes != 30 ||
		local.DownloadBytes != 5 || home.TcpConnections != 1 || local.TcpConnections != 1 ||
		len(home.Tailscale) != 1 || len(local.Tailscale) != 1 || local.Tailscale[0].HomeDerp != "hkg" {
		t.Fatal("shared status dropped DERP, mixed totals or disabled the Mac on pause")
	}
	alone := f.action(paused.Revision, pb.Action_STOP, false)
	if alone.Running || !alone.LocalAttached || lab.current.Load() != core || lab.workers.Load() != 1 {
		t.Fatal("stopping home stopped the Mac")
	}
	exchange("172.19.0.1", "203.0.113.4")
	stop()
	if f.inspect().LocalAttached || lab.workers.Load() != 0 {
		t.Fatal("orphan worker")
	}
	f.action(alone.Revision, pb.Action_START, false)
	_ = f.tick(4)
	core = lab.current.Load()
	_, stop = f.connectMac(f.ticket(), true)
	stop()
	if s := f.inspect(); s.LocalAttached || !s.Running || !s.Traffic.GetRunning() || lab.workers.Load() != 1 || lab.current.Load() != core {
		t.Fatal("stopping Mac interrupted home")
	}
}

func TestMacOnlyBeforeGatewaySetup(t *testing.T) {
	f := rpcNewFixture(t)
	q := &pb.Change{Config: &pb.Settings{Prefix: 24, LeaseHours: 12, Ipv6: true}, SingBox: rpcPolicy, LocalOnly: true}
	_, err := f.client.Apply(f.ctx, q)
	rpcRequireCode(t, err, codes.FailedPrecondition)
	port := *f.lab.port.Load()
	port.Primary, port.Kind, port.DNS = true, "wifi", []string{"127.0.0.1", "192.168.70.10", "192.168.70.1"}
	port.PrimaryIPv4 = "192.168.70.10"
	port.IPv4 = []string{"10.8.0.2/24", "192.168.70.10/23"}
	f.lab.port.Store(&port)
	ok := f.apply(q)
	if ok.Config.Host != "" || ok.Config.Port != "" || ok.Config.Vm != "" || !strings.Contains(*f.lab.lastCheck.Load(), "192.168.70.1") {
		t.Fatal("auto mode saved a physical address, failed to use physical DNS, or invented a VM")
	}
	for _, op := range []pb.Action_Operation{pb.Action_START, pb.Action_ENABLE_DHCP} {
		_, err = f.client.SetState(f.ctx, &pb.Action{Revision: ok.Revision, Operation: op, Confirmed: true})
		rpcRequireCode(t, err, codes.FailedPrecondition)
	}
	_, stop := f.connectMac(f.ticket(), true)
	swapped := port
	swapped.IPv4 = []string{"192.168.70.10/23", "10.8.0.2/24"}
	f.lab.port.Store(&swapped)
	layout, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || layout.Lan != "192.168.70.0/23" || f.inspect().LinkEpoch != ok.LinkEpoch {
		t.Fatal("address reordering selected the wrong physical service")
	}
	if !f.tick(2).LocalAttached || f.lab.opens.Load() != 0 {
		t.Fatal("Mac needs gateway setup")
	}
	port.DNS = []string{"192.168.70.2"}
	f.lab.port.Store(&port)
	if !f.tick(1).LocalAttached {
		t.Fatal("upstream DNS change disconnected Mac")
	}
	port.Primary = false
	f.lab.port.Store(&port)
	if f.tick(1).LocalAttached {
		t.Fatal("kept an unverified physical port")
	}
	stop()
	saved, effective, err := f.service.store.loadProfile()
	if err != nil || !effective.LocalOnly || saved.Enabled || saved.DHCP || effective.Config.Port != "" || effective.Config.Dns != "" {
		t.Fatal("standalone settings enabled a gateway across restart")
	}
}

func TestChangedTunnelAddressDetachesOnlyMac(t *testing.T) {
	f := rpcNewFixture(t)
	f.dhcp()
	_, stop := f.connectMac(f.ticket(), true)
	port := *f.lab.port.Load()
	port.IPv4 = []string{"192.168.70.10/23", "172.19.0.10/24"}
	f.lab.port.Store(&port)
	state := f.tick(1)
	if state.LocalAttached || !state.DhcpReady || !state.Traffic.GetRunning() || f.lab.workers.Load() != 1 {
		t.Fatal("a new physical alias interrupted the household worker")
	}
	stop()
	updated, err := f.client.LocalProfile(f.ctx, &pb.Empty{})
	if err != nil || !strings.Contains(updated.Config, "10.253.255.1/30") {
		t.Fatal("Mac did not get a disjoint address on reconnect")
	}
	f.connectMac(updated.Ticket, true)
	if !f.inspect().LocalAttached || f.lab.workers.Load() != 1 {
		t.Fatal("reconnect could not attach to the existing household worker")
	}
}

func TestNewAdapterDoesNotCarryOverLocalWorker(t *testing.T) {
	f := rpcNewFixture(t)
	port := *f.lab.port.Load()
	port.MAC = "02:00:00:00:bb:01"
	f.lab.port.Store(&port)
	f.ready()
	_, stop := f.connectMac(f.ticket(), true)
	old := f.lab.current.Load()
	replacement := port
	replacement.MAC = "02:00:00:00:bb:02"
	replacement.IPv4 = []string{"192.168.70.10/23", "192.0.2.5/24"}
	f.lab.port.Store(&replacement)
	if s := f.tick(1); s.LocalAttached || old.running.Load() {
		t.Fatal("reused the old worker on a replacement physical adapter")
	}
	stop()
}
