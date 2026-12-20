package control

import (
	"context"
	"errors"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"dev.shisheng.homoproxy/gateway/internal/worker"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func (s *Server) TestLatency(ctx context.Context, in *pb.LatencyRequest) (*pb.LatencyReply, error) {
	s.mu.Lock()
	if _, err := s.authorize(ctx); err != nil {
		s.mu.Unlock()
		return nil, err
	}
	var core *uplink
	if session := s.packetSession(); session != nil && (s.live != nil || s.client != nil) {
		session.coreMu.Lock()
		core = session.current
		session.coreMu.Unlock()
	}
	raw := s.change.SingBox
	s.mu.Unlock()
	if core == nil || !core.active.Load() {
		return nil, bad("请先启动家庭网关或本机代理")
	}
	req, ok := profile.LatencyRequest(raw, in)
	if !ok {
		return nil, status.Error(codes.InvalidArgument, "请检查节点名称、测速网址和超时时间（最多 60 秒）")
	}
	if len(req.Tags) == 0 {
		return &pb.LatencyReply{}, nil
	}
	reply, err := core.TestLatency(ctx, req)
	if ctx.Err() != nil {
		return nil, status.FromContextError(ctx.Err()).Err()
	}
	if errors.Is(err, worker.ErrTesting) {
		return nil, bad("已有测速任务正在进行")
	}
	if err != nil || !core.active.Load() {
		return nil, bad("代理已停止或配置已变化，请重试")
	}
	return reply, nil
}
