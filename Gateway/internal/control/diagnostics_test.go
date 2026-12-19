package control

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"syscall"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func diagnosticCause(cause error) error {
	return fmt.Errorf("https://private.invalid/subscribe/%s 203.0.113.77 %w", rpcSecret, cause)
}

func (f *rpcFixture) diagnosticPlatform(p platform) {
	f.service.mu.Lock()
	defer f.service.mu.Unlock()
	f.service.platform = p
}

func (f *rpcFixture) rejectedStart(revision int64, want string) *pb.Status {
	f.t.Helper()
	_, err := f.client.SetState(f.ctx, &pb.Action{Operation: pb.Action_START, Revision: revision})
	rpcRequireCode(f.t, err, codes.FailedPrecondition)
	s := f.inspect()
	if status.Convert(err).Message() != want || s.Fault != want || s.Running || s.DesiredRunning ||
		s.DhcpEnabled || s.Revision != revision || len(s.Events) == 0 || s.Events[0].Message != want {
		f.t.Fatalf("unexpected rejection or gateway state: %v, %s", err, s.Fault)
	}
	for _, secret := range []string{rpcSecret, "private.invalid", "203.0.113.77"} {
		if strings.Contains(s.String(), secret) {
			f.t.Fatal("private diagnostics leaked into status or event history")
		}
	}
	return s
}

func TestRPCBridgeDiagnostics(t *testing.T) {
	for _, tc := range []struct {
		name string
		err  error
		want string
	}{
		{"permission", os.ErrPermission, "虚拟网络权限不足，请检查后台服务授权"},
		{"timeout", os.ErrDeadlineExceeded, "虚拟网络响应超时，请稍后重试"},
		{"sharing", vmbridge.ErrSharingBusy, "网络共享服务冲突，请检查“互联网共享”和其他虚拟网桥"},
		{"busy", syscall.EBUSY, "所选有线网口正被占用，请稍后重试"},
		{"gone", vmbridge.ErrInterfaceUnavailable, "所选有线网口不可用，请检查网卡和网线"},
		{"setup", vmbridge.ErrNotReady, "虚拟网口尚未就绪，请稍后重试"},
		{"unknown", errors.New("permission denied timeout"), "无法创建 VM 网关，请检查网络设置后重试"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := rpcNewFixture(t)
			s := f.apply(rpcDraft())
			p := f.lab.platform()
			p.open = func(string) (link, error) { return nil, diagnosticCause(tc.err) }
			f.diagnosticPlatform(p)
			f.rejectedStart(s.Revision, tc.want)
			f.lab.unix.Add(9)
			if f.inspect().Fault != tc.want {
				t.Fatal("a successful inventory refresh masked a failed bridge open")
			}
			f.diagnosticPlatform(f.lab.platform())
			if started := f.action(s.Revision, pb.Action_START, false); !started.Running || started.Fault != "" {
				t.Fatal("bridge diagnostic did not clear after a successful start")
			}
		})
	}
}

func TestRPCIdleInventoryDiagnostics(t *testing.T) {
	f := rpcNewFixture(t)
	p := f.lab.platform()
	p.ports = func() ([]vmbridge.Interface, error) {
		return []vmbridge.Interface{*f.lab.port.Load()}, diagnosticCause(errors.New("partial list"))
	}
	f.diagnosticPlatform(p)
	bad := f.inspect()
	if bad.Fault != "无法读取有线网口列表，请稍后重试" || len(bad.Ports) != 0 ||
		bad.LinkEpoch != "" || bad.Running || bad.DesiredRunning || f.lab.opens.Load() != 0 {
		t.Fatal("failed idle inventory was silent or exposed a partial list")
	}
	f.diagnosticPlatform(f.lab.platform())
	f.lab.unix.Add(1)
	if good := f.inspect(); good.Fault != "" || len(good.Ports) != 1 || good.Revision != bad.Revision {
		t.Fatal("idle inventory error did not clear on recovery")
	}
	f.lab.port.Store(nil)
	f.lab.unix.Add(9)
	if empty := f.inspect(); empty.Fault != "" || len(empty.Ports) != 0 {
		t.Fatal("valid empty list reported as an inventory failure")
	}
}

func TestRPCInventoryFailureDuringStartup(t *testing.T) {
	for _, stage := range []string{"before", "inside", "after"} {
		t.Run(stage, func(t *testing.T) {
			f := rpcNewFixture(t)
			s := f.apply(rpcDraft())
			p := f.lab.platform()
			ports, calls := p.ports, 0
			p.ports = func() ([]vmbridge.Interface, error) {
				calls++
				if stage == "before" || stage == "after" && calls > 1 {
					return nil, diagnosticCause(os.ErrPermission)
				}
				return ports()
			}
			if stage == "inside" {
				p.open = func(string) (link, error) {
					return nil, diagnosticCause(errors.Join(vmbridge.ErrEnumeration, os.ErrPermission))
				}
			}
			f.diagnosticPlatform(p)
			fail := f.rejectedStart(s.Revision, "虚拟网络权限不足，请检查后台服务授权")
			if len(fail.Ports) != 0 || fail.LinkEpoch != "" {
				t.Fatal("stale inventory published after startup failed")
			}
			if stage == "after" {
				l := f.lab.link.Load()
				if l == nil || l.frames.Load() != 0 {
					t.Fatal("unexpected probe before verifying host inventory")
				}
				select {
				case <-l.closed:
				default:
					t.Fatal("bridge not closed after second scan failed")
				}
			}
			f.diagnosticPlatform(f.lab.platform())
			f.lab.unix.Add(1)
			if good := f.inspect(); good.Fault != "" || len(good.Ports) != 1 || good.Running || good.DesiredRunning {
				t.Fatal("inventory recovery retained a stale fault or silently enabled the VM")
			}
		})
	}
}

type diagnosticProbe struct{ *rpcLink }

func (*diagnosticProbe) WriteBatch([][]byte) (int, error) {
	return 0, diagnosticCause(os.ErrDeadlineExceeded)
}

func TestRPCFirstProbeDiagnostics(t *testing.T) {
	f := rpcNewFixture(t)
	s := f.apply(rpcDraft())
	p := f.lab.platform()
	l := &diagnosticProbe{&rpcLink{closed: make(chan struct{})}}
	p.open = func(string) (link, error) { return l, nil }
	f.diagnosticPlatform(p)
	f.rejectedStart(s.Revision, "虚拟网络响应超时，请稍后重试")
	select {
	case <-l.closed:
	default:
		t.Fatal("failed probe left a bridge running")
	}
}
