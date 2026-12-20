//go:build with_gvisor

package engine

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	M "github.com/sagernet/sing/common/metadata"
)

func TestLatencyUsesSelectedOutbound(t *testing.T) {
	f := newFixture(t)
	manager := f.active.Load().core.Outbound()
	a, _ := manager.Outbound("alpha")
	b, _ := manager.Outbound("beta")
	a.(*echoOutbound).dial = func(ctx context.Context, addr M.Socksaddr) (net.Conn, error) {
		if addr.String() != "test.example:80" {
			return nil, errors.New("wrong destination")
		}
		client, server := net.Pipe()
		go func() {
			defer server.Close()
			req, err := http.ReadRequest(bufio.NewReader(server))
			if err == nil && req.Method == http.MethodHead && req.URL.Path == "/generate_204" {
				_, _ = io.WriteString(server, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
			}
		}()
		return client, nil
	}
	b.(*echoOutbound).dial = func(context.Context, M.Socksaddr) (net.Conn, error) {
		return nil, errors.New("private-token@192.0.2.1")
	}
	req := &pb.LatencyRequest{Url: "http://test.example/generate_204"}
	r, err := f.TestLatency(t.Context(), req)
	if err != nil || len(r.Results) != 3 || strings.Contains(r.String(), "private-token") {
		t.Fatal("all-node probe failed or leaked a dial error")
	}
	for _, result := range r.Results {
		if result.TestedAt == 0 || (result.Tag == "beta") != (result.DelayMs == 0 && result.Error == "连接失败") {
			t.Fatal(result)
		}
		if result.Tag != "beta" && (result.DelayMs == 0 || result.Error != "") {
			t.Fatal("HEAD did not reach the selected outbound")
		}
	}
	if err := f.Select("proxy", "beta"); err != nil {
		t.Fatal(err)
	}
	req.Tags = []string{"proxy", "missing"}
	r, err = f.TestLatency(t.Context(), req)
	if err != nil || r.Results[0].Error != "连接失败" || r.Results[1].Error != "节点不可用" {
		t.Fatal("wrong selection or unavailable tag")
	}
}

func TestLatencyTimeoutAndCancellation(t *testing.T) {
	f := newFixture(t)
	ob, _ := f.active.Load().core.Outbound().Outbound("alpha")
	started := make(chan time.Duration, 20)
	ob.(*echoOutbound).dial = func(ctx context.Context, addr M.Socksaddr) (net.Conn, error) {
		if addr.String() != "www.gstatic.com:443" {
			return nil, errors.New("unexpected default")
		}
		deadline, _ := ctx.Deadline()
		started <- time.Until(deadline)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	req := &pb.LatencyRequest{Tags: []string{"alpha"}, TimeoutMs: 15}
	r, err := f.TestLatency(t.Context(), req)
	if err != nil || r.Results[0].DelayMs != 0 || r.Results[0].Error != "超时" || <-started > 15*time.Millisecond {
		t.Fatal("timeout not honored")
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	req.TimeoutMs = 0
	req.Tags = make([]string, 20)
	for i := range req.Tags {
		req.Tags[i] = "alpha"
	}
	done := make(chan error, 1)
	go func() { _, err := f.TestLatency(ctx, req); done <- err }()
	for range 8 {
		select {
		case d := <-started:
			if d < 4*time.Second || d > 5*time.Second {
				t.Fatal("unexpected default deadline")
			}
		case <-time.After(time.Second):
			t.Fatal("probe stalled")
		}
	}
	if !f.Snapshot().Running || len(started) > 0 {
		t.Fatal("probe blocked snapshots or exceeded concurrency limit")
	}
	cancel()
	if !errors.Is(<-done, context.Canceled) {
		t.Fatal("batch ignored cancellation")
	}
	if _, err := new(Engine).TestLatency(t.Context(), req); !errors.Is(err, ErrNotRunning) {
		t.Fatal("stopped engine accepted probes")
	}
}
