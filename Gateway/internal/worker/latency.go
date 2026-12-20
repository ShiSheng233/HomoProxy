package worker

import (
	"context"
	"errors"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"google.golang.org/protobuf/proto"
)

var ErrTesting = errors.New("latency test in progress")

// One batch per worker. Short IPC exchanges leave the management stream
// available for snapshots and reloads between polls, even on dead routes.
func (p *Process) TestLatency(ctx context.Context, req *pb.LatencyRequest) (*pb.LatencyReply, error) {
	if !p.latencyMu.TryLock() {
		return nil, ErrTesting
	}
	defer p.latencyMu.Unlock()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if proto.Size(req) > maxSnapshot {
		return nil, ErrTooLarge
	}
	body, err := proto.Marshal(req)
	if err != nil {
		return nil, ErrProtocol
	}
	if _, err = p.exchange(startLatency, body, queryTimeout); err != nil {
		return nil, err
	}
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			_, _ = p.exchange(cancelLatency, nil, queryTimeout)
			return nil, ctx.Err()
		case <-p.stopping:
			return nil, p.terminal()
		case <-ticker.C:
			data, err := p.exchange(readLatency, nil, queryTimeout)
			if err != nil {
				return nil, err
			}
			if len(data) == 0 {
				continue
			}
			var reply pb.LatencyReply
			opts := proto.UnmarshalOptions{DiscardUnknown: true, RecursionLimit: 4}
			if opts.Unmarshal(data, &reply) != nil || len(reply.Results) != len(req.Tags) {
				return nil, ErrProtocol
			}
			for i, result := range reply.Results {
				// Only return tags from the authenticated request and fixed reasons.
				if result.Tag != req.Tags[i] {
					return nil, ErrProtocol
				}
				switch result.Error {
				case "", "超时", "连接失败", "节点不可用":
				default:
					result.Error = "连接失败"
				}
			}
			return &reply, nil
		}
	}
}

type latencyJob struct {
	cancel context.CancelFunc
	done   chan []byte
}

func (job *latencyJob) start(core packetEngine, body []byte) byte {
	var req pb.LatencyRequest
	if job.done != nil || proto.Unmarshal(body, &req) != nil || len(req.Tags) == 0 {
		return rejected
	}
	ctx, cancel := context.WithCancel(context.Background())
	job.cancel = cancel
	job.done = make(chan []byte, 1)
	go func() {
		reply, err := core.TestLatency(ctx, &req)
		var data []byte
		if err == nil && proto.Size(reply) <= maxSnapshot {
			data, _ = proto.Marshal(reply)
		}
		job.done <- data
	}()
	return success
}

func (job *latencyJob) read() ([]byte, byte) {
	if job.done == nil {
		return nil, rejected
	}
	select {
	case data := <-job.done:
		job.cancel()
		*job = latencyJob{}
		if len(data) == 0 {
			return nil, rejected
		}
		return data, success
	default:
		return nil, success
	}
}

func (job *latencyJob) stop() {
	if job.done != nil {
		job.cancel()
		<-job.done
		*job = latencyJob{}
	}
}
