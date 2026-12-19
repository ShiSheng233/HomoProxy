//go:build !darwin

package engine

import (
	"errors"

	tun "github.com/sagernet/sing-tun"
)

// Go-side LAN tests can run without Apple's Network Extension framework.
type tunnelSocket struct{}

func duplicateTunnel(int) (*tunnelSocket, error)         { return nil, errors.ErrUnsupported }
func (*tunnelSocket) open(*tun.Options) (tun.Tun, error) { return nil, errors.ErrUnsupported }
func (*tunnelSocket) close() error                       { return nil }
