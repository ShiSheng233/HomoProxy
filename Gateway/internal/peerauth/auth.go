// Package peerauth authenticates an accepted local management connection
// before it can reach the privileged daemon's RPC server.
package peerauth

import (
	"net"
	"os"
)

// Authorize returns the current console user's uid only for the signed
// HomoProxy app from the daemon's own Apple developer team. This check is
// scoped to the time of the call. It never trusts caller-supplied metadata.
func Authorize(conn *net.UnixConn) (uint32, error) {
	if conn == nil {
		return 0, os.ErrPermission
	}
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var uid uint32
	// Keep this descriptor pinned to the connection for the whole check,
	// even if another goroutine begins closing the connection.
	err = raw.Control(func(fd uintptr) {
		uid = verify(fd)
	})
	if err != nil {
		return 0, err
	}
	if uid == 0 {
		return 0, os.ErrPermission
	}
	return uid, nil
}

// ConsoleUser revalidates a previously authenticated uid against the current
// foreground session. Use it before each RPC and each live status delivery.
func ConsoleUser(uid uint32) bool {
	return uid != 0 && uid < ^uint32(1) && isConsole(uid)
}
