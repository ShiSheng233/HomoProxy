package engine

import (
	"context"
	"errors"
	"sync"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/urltest"
	N "github.com/sagernet/sing/common/network"
)

// Keep the running instance alive for the probes, without holding the
// control lock during network I/O. Closing the instance cancels all dials.
func (e *Engine) TestLatency(ctx context.Context, req *pb.LatencyRequest) (*pb.LatencyReply, error) {
	e.control.Lock()
	current := e.active.Load()
	if current == nil {
		e.control.Unlock()
		return nil, ErrNotRunning
	}
	current.probes.Add(1)
	e.control.Unlock()
	defer current.probes.Done()
	probeCtx, cancel := context.WithCancel(current.ctx)
	defer cancel()
	stop := context.AfterFunc(ctx, cancel)
	defer stop()

	manager := current.core.Outbound()
	tags := req.Tags
	if len(tags) == 0 {
		for _, ob := range manager.Outbounds() {
			tags = append(tags, ob.Tag())
		}
		for _, endpoint := range current.core.Endpoint().Endpoints() {
			tags = append(tags, endpoint.Tag())
		}
	}
	timeout := time.Duration(req.TimeoutMs) * time.Millisecond
	if timeout == 0 {
		timeout = 5 * time.Second
	}
	results := make([]*pb.LatencyResult, len(tags))
	jobs := make(chan int)
	var workers sync.WaitGroup
	for range min(8, len(tags)) {
		workers.Go(func() {
			for i := range jobs {
				ob, _ := manager.Outbound(tags[i])
				results[i] = testOutbound(probeCtx, ob, tags[i], req.Url, timeout)
			}
		})
	}
loop:
	for i := range tags {
		select {
		case jobs <- i:
		case <-probeCtx.Done():
			break loop
		}
	}
	close(jobs)
	workers.Wait()
	if err := probeCtx.Err(); err != nil {
		return nil, err
	}
	return &pb.LatencyReply{Results: results}, nil
}

func testOutbound(ctx context.Context, ob adapter.Outbound, tag, url string, timeout time.Duration) *pb.LatencyResult {
	result := &pb.LatencyResult{Tag: tag}
	// Resolve nested selectors without triggering a group-wide background test.
	for {
		group, ok := ob.(adapter.OutboundGroup)
		if !ok {
			break
		}
		ob = group.Selected(N.NetworkTCP)
	}
	if ob == nil {
		result.Error = "节点不可用"
	} else {
		ctx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		// URLTest uses the gstatic generate_204 endpoint for an empty URL.
		delay, err := urltest.URLTest(ctx, url, ob)
		switch {
		case errors.Is(ctx.Err(), context.DeadlineExceeded), errors.Is(err, context.DeadlineExceeded):
			result.Error = "超时"
		case err != nil:
			result.Error = "连接失败"
		default:
			result.DelayMs = max(1, uint32(delay))
		}
	}
	result.TestedAt = time.Now().Unix()
	return result
}
