//go:build with_gvisor

package engine

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/route"
	"github.com/sagernet/sing/common/bufio"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
)

func TestFailureClassification(t *testing.T) {
	for _, tc := range []struct {
		message string
		want    failureKind
	}{
		{"dns: exchange failed for one.test. IN A: i/o timeout", dnsFailure},
		{"dns: lookup failed for one.test: SERVFAIL", dnsFailure},
		{"dns: exchange failed for one.test. IN AAAA: connection refused", dnsFailure},
		{"connection: open connection to [2001:db8::1]:443 using outbound/vless[blue]: connection refused", proxyFailure},
		{"connection: open packet connection to 192.0.2.3:443 using outbound/hysteria2[blue]: context deadline exceeded", proxyFailure},
		{"connection: listen packet connection using outbound/socks[blue]: handshake failed", proxyFailure},
		{"router: process DNS packet: i/o timeout", ignoredFailure},
		{"dns: exchange failed for one.test. IN A: response rejected", ignoredFailure},
		{"dns: lookup failed for one.test: NXDOMAIN", ignoredFailure},
		{"dns: lookup failed for one.test: no such host", ignoredFailure},
		{"dns: lookup failed for one.test: empty result", ignoredFailure},
		{"dns: lookup failed for one.test: context canceled", ignoredFailure},
		{"dns: lookup failed for one.test: packet dropped", ignoredFailure},
		{"dns: exchange failed for <empty query>: EOF", ignoredFailure},
		{"connection: open connection to 192.0.2.3:443 using outbound/direct[blue]: timeout", ignoredFailure},
		{"connection: open connection to 192.0.2.3:443 using outbound/block[blue]: timeout", ignoredFailure},
		{"connection: open connection to 192.0.2.3:443 using outbound/socks[blue]: lookup proxy.test: timeout", ignoredFailure},
		{"connection: open connection to 192.0.2.3:443 using outbound/vmess[blue]: context canceled", ignoredFailure},
		{"connection: open connection to 192.0.2.3:443 using outbound/ssh[blue]: use of closed network connection", ignoredFailure},
		{"connection: connection upload closed: unexpected EOF", ignoredFailure},
		{"outbound/socks[tag]: dns: lookup failed for one.test: timeout", ignoredFailure},
		{"other: failed\nERROR[0000] dns: lookup failed for one.test: timeout", ignoredFailure},
	} {
		if got := classifyFailure(tc.message); got != tc.want {
			t.Errorf("%s: got %d want %d", tc.message, got, tc.want)
		}
	}
}

func TestFailureWindowExpiryAndConcurrentWriters(t *testing.T) {
	var window failureWindow
	start := time.Unix(1800000000, 0)
	check := func(offset time.Duration, dns, proxy int64) {
		t.Helper()
		if d, p := window.counts(start.Add(offset)); d != dns || p != proxy {
			t.Fatalf("at %s got (%d,%d), want (%d,%d)", offset, d, p, dns, proxy)
		}
	}
	check(0, 0, 0)
	window.add(dnsFailure, start)
	window.add(proxyFailure, start.Add(12*time.Second))
	check(60*time.Second-time.Nanosecond, 1, 1)
	check(60*time.Second, 0, 1)
	window.add(proxyFailure, start.Add(time.Minute))
	check(61*time.Second, 0, 2)
	check(72*time.Second, 0, 1)
	check(120*time.Second, 0, 0)
	var workers sync.WaitGroup
	for range 8 {
		workers.Go(func() {
			for range 100 {
				window.add(proxyFailure, start.Add(121*time.Second))
				window.add(dnsFailure, start.Add(122*time.Second))
				window.counts(start.Add(122 * time.Second))
			}
		})
	}
	workers.Wait()
	check(122*time.Second, 800, 800)
	check(181*time.Second, 800, 0)
	check(182*time.Second, 0, 0)
}

// Exercise sing-box's own failure formatting with no actual dial or socket.
type failedDialer struct {
	outbound.Adapter
	err error
}

func (d failedDialer) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, d.err
}

func (d failedDialer) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, d.err
}

func TestDiagnosticsInMemoryOnly(t *testing.T) {
	e := New(func([]byte) error { return errors.New("unexpected packet") })
	e.host = isolatedHost()
	hostContext := e.host.context
	var ctx context.Context
	e.host.context = func(p *platform) context.Context {
		ctx = hostContext(p)
		return ctx
	}
	// A non-existent parent directory makes an accidental file sink fail
	// to open. No real query or user credential is supplied.
	path := filepath.Join(t.TempDir(), "absent", "private.log")
	config := strings.Replace(fixtureConfig, `"disabled":true`, fmt.Sprintf(`"output":%q,"level":"trace"`, path), 1)
	next, err := prepare(config, e)
	if err != nil {
		t.Fatal(err)
	}
	e.active.Store(next)
	defer e.Close()
	if service.FromContext[adapter.CacheFile](ctx) != nil {
		t.Fatal("diagnostic observer enabled disk caching")
	}
	factory := next.core.LogFactory()
	if factory.Level() != log.LevelError {
		t.Fatal("unexpected log level")
	}
	if err := factory.Start(); err != nil {
		t.Fatal(err)
	}
	defer factory.Close()
	ctx = log.ContextWithNewID(ctx)
	const sensitive = "private-fixture-token"
	dns := factory.NewLogger("dns")
	dns.ErrorContext(ctx, "exchange failed for one.test. IN A: i/o timeout ", sensitive)
	dns.WarnContext(ctx, "lookup failed for two.test: timeout")
	dns.Debug("lookup failed for three.test: timeout")
	dns.ErrorContext(ctx, "lookup failed for host.test: NXDOMAIN")
	router := factory.NewLogger("router")
	router.ErrorContext(ctx, "process DNS packet: i/o timeout")
	manager := route.NewConnectionManager(ctx, factory.NewLogger("connection"))
	dest := M.SocksaddrFrom(netip.MustParseAddr("203.0.113.12"), 443)
	m := adapter.InboundContext{Destination: dest}
	for _, tc := range []struct {
		kind string
		err  error
	}{
		{"socks", errors.New("connection refused: " + sensitive)},
		{"socks", context.Canceled},
		{"direct", errors.New("i/o timeout")},
	} {
		dialer := &failedDialer{outbound.NewAdapter(tc.kind, "fixture", []string{"tcp", "udp"}, nil), tc.err}
		left, right := net.Pipe()
		manager.NewConnection(ctx, dialer, left, m, nil)
		right.Close()
		left, right = net.Pipe()
		packets := bufio.NewPacketConn(&echoPacketConn{Conn: left, peer: dest.UDPAddr()})
		manager.NewPacketConnection(ctx, dialer, packets, m, nil)
		right.Close()
	}
	s := e.Snapshot()
	if s.DNSFailures != 1 || s.ProxyFailures != 2 || s.LastError != "" || len(s.Connections) != 0 {
		t.Fatalf("unexpected diagnostic counts: DNS %d, proxy %d", s.DNSFailures, s.ProxyFailures)
	}
	if strings.Contains(fmt.Sprint(s, &next.diagnostics), sensitive) {
		t.Fatal("sensitive diagnostic text escaped")
	}
	if err := e.Close(); err != nil {
		t.Fatal(err)
	}
	if s := e.Snapshot(); s.DNSFailures != 0 || s.ProxyFailures != 0 {
		t.Fatal("inactive profile still reports an outage")
	}
}
