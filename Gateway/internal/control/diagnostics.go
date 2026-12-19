package control

import (
	"context"
	"errors"
	"os"
	"syscall"

	"dev.shisheng.homoproxy/gateway/internal/vmbridge"
)

// Only the categories below may cross the management boundary. An error from
// the OS can include addresses, interface names and other private context.
func bridgeMessage(err error, fallback string) string {
	switch {
	case errors.Is(err, os.ErrPermission):
		return "虚拟网络权限不足，请检查后台服务授权"
	case errors.Is(err, vmbridge.ErrSharingBusy):
		return "网络共享服务冲突，请检查“互联网共享”和其他虚拟网桥"
	case errors.Is(err, syscall.EBUSY):
		return "所选有线网口正被占用，请稍后重试"
	case errors.Is(err, vmbridge.ErrInterfaceUnavailable), errors.Is(err, syscall.ENXIO),
		errors.Is(err, syscall.ENODEV), errors.Is(err, syscall.ENETDOWN):
		return "所选有线网口不可用，请检查网卡和网线"
	case errors.Is(err, vmbridge.ErrNotReady):
		return "虚拟网口尚未就绪，请稍后重试"
	case errors.Is(err, os.ErrDeadlineExceeded), errors.Is(err, context.DeadlineExceeded), errors.Is(err, syscall.ETIMEDOUT):
		return "虚拟网络响应超时，请稍后重试"
	default:
		return fallback
	}
}

// Inventory errors expire on the next successful scan. Opening a bridge and
// reading its physical interface list are distinct operations: a successful
// scan alone does not prove that an earlier bridge failure has recovered.
type inventoryError string

func (e inventoryError) Error() string { return string(e) }

func inventoryProblem(err error) inventoryError {
	return inventoryError(bridgeMessage(err, "无法读取有线网口列表，请稍后重试"))
}

func (s *Server) noteStartError(err error) {
	var inventory inventoryError
	if errors.As(err, &inventory) {
		// A second enumeration may fail inside openSession, after the first
		// one succeeded. Do not publish that stale list.
		s.scanFault = inventory.Error()
		s.ports = nil
		s.epoch = linkEpoch(nil)
		return
	}
	s.failure = err.Error()
}

func (s *Server) currentFailure() string {
	if s.scanFault != "" {
		return s.scanFault
	}
	return s.failure
}
