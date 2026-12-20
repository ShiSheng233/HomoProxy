//go:build !darwin || !cgo

package localpipe

import "net"

func start(func(net.Conn)) (func(), error) { return nil, errUnavailable }
