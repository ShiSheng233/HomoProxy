package engine

import (
	"errors"
	"fmt"
	"strings"

	tun "github.com/sagernet/sing-tun"
	"golang.org/x/sys/unix"
)

type tunnelSocket struct {
	fd   int
	name string
}

func duplicateTunnel(fd int) (*tunnelSocket, error) {
	if fd < 0 {
		return nil, errors.New("missing utun file descriptor")
	}
	// FDs 0..2 may be unused in a service. sing-tun interprets 0 as a
	// request to create a new interface, so never let a duplicate use it.
	copyFD, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 3)
	if err != nil {
		return nil, fmt.Errorf("duplicate utun: %w", err)
	}
	// Darwin's SYSPROTO_CONTROL and UTUN_OPT_IFNAME are both 2.
	name, err := unix.GetsockoptString(copyFD, 2, 2)
	if err != nil || !strings.HasPrefix(name, "utun") {
		_ = unix.Close(copyFD)
		return nil, errors.New("descriptor does not refer to a Network Extension utun")
	}
	return &tunnelSocket{fd: copyFD, name: name}, nil
}

func (s *tunnelSocket) open(opts *tun.Options) (tun.Tun, error) {
	fd, err := unix.FcntlInt(uintptr(s.fd), unix.F_DUPFD_CLOEXEC, 3)
	if err != nil {
		return nil, fmt.Errorf("duplicate active utun: %w", err)
	}
	opts.FileDescriptor = fd
	opts.Name = s.name
	opts.EXP_ExternalConfiguration = true
	if opts.InterfaceMonitor != nil {
		opts.InterfaceMonitor.RegisterMyInterface(s.name)
	}
	dev, err := tun.New(*opts)
	if err != nil {
		_ = unix.Close(fd)
		return nil, fmt.Errorf("attach to %s: %w", s.name, err)
	}
	return dev, nil
}

func (s *tunnelSocket) close() error { return unix.Close(s.fd) }
