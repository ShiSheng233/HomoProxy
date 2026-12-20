package control

import (
	"context"
	"errors"
	"strings"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"google.golang.org/grpc/codes"
)

func (w *rpcWorker) TestLatency(_ context.Context, req *pb.LatencyRequest) (*pb.LatencyReply, error) {
	if !w.running.Load() || req.TimeoutMs == 1 {
		return nil, errors.New(rpcSecret)
	}
	reply := new(pb.LatencyReply)
	for _, tag := range req.Tags {
		reply.Results = append(reply.Results, &pb.LatencyResult{Tag: tag, DelayMs: 12, TestedAt: w.lab.now().Unix()})
	}
	return reply, nil
}

func TestLatencyRPC(t *testing.T) {
	f := rpcNewFixture(t)
	rev := f.apply(rpcDraft()).Revision
	_, err := f.client.TestLatency(f.ctx, &pb.LatencyRequest{})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	_, stop := f.connectMac(f.ticket(), true)
	r, err := f.client.TestLatency(f.ctx, &pb.LatencyRequest{})
	if err != nil || len(r.Results) != 2 || r.Results[1].Tag != "alternate" || strings.Contains(r.String(), rpcSecret) {
		t.Fatal("Mac-only test did not return the visible nodes")
	}
	stop()
	f.action(rev, pb.Action_START, false)
	q := &pb.LatencyRequest{Tags: []string{"direct", "direct"}, Url: "https://test.example/204"}
	r, err = f.client.TestLatency(f.ctx, q)
	if err != nil || len(r.Results) != 1 || r.Results[0].Tag != "direct" {
		t.Fatal("gateway probe did not deduplicate tags")
	}
	for _, bad := range []*pb.LatencyRequest{{Url: "http://127.0.0.1/"}, {Url: "https://user:pass@example.org/"}, {TimeoutMs: 60001}, {Tags: []string{rpcSecret}}} {
		_, err := f.client.TestLatency(f.ctx, bad)
		rpcRequireCode(t, err, codes.InvalidArgument)
	}
	_, err = f.client.TestLatency(f.ctx, &pb.LatencyRequest{TimeoutMs: 1})
	rpcRequireCode(t, err, codes.FailedPrecondition)
	f.lab.denied.Store(true)
	_, err = f.client.TestLatency(f.ctx, q)
	rpcRequireCode(t, err, codes.PermissionDenied)
}
