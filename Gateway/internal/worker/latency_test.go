package worker

import (
	"context"
	"errors"
	"testing"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
)

func (e *echoEngine) TestLatency(ctx context.Context, req *pb.LatencyRequest) (*pb.LatencyReply, error) {
	if req.Tags[0] == "slow" {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	return &pb.LatencyReply{Results: []*pb.LatencyResult{{Tag: req.Tags[0], Error: secret}}}, nil
}

func TestLatencyIPC(t *testing.T) {
	p := offline(t, "echo", func([]byte) error { return nil })
	if err := p.StartOrReload("valid"); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer cancel()
	if _, err := p.TestLatency(ctx, &pb.LatencyRequest{Tags: []string{"slow"}}); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("missing cancellation")
	}
	r, err := p.TestLatency(t.Context(), &pb.LatencyRequest{Tags: []string{"A"}})
	if err != nil || r.Results[0].Error != "连接失败" || !p.Snapshot().Running {
		t.Fatal("probe leaked private text or interrupted the worker")
	}
}
