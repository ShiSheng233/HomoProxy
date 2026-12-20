//go:build darwin && cgo

package localpipe

/*
#cgo CFLAGS: -fblocks -fobjc-arc -mmacosx-version-min=26.0
#cgo LDFLAGS: -mmacosx-version-min=26.0 -framework Foundation -framework Security
#include <stdlib.h>
#include <stdint.h>
int hp_packet_team(char *team);
void *hp_packet_listen(const char *service, uintptr_t token);
void hp_packet_stop(void *opaque);
*/
import "C"

import (
	"net"
	"os"
	"runtime/cgo"
	"syscall"
	"unsafe"
)

func start(accept func(net.Conn)) (func(), error) {
	var team [11]C.char
	if C.hp_packet_team(&team[0]) == 0 {
		return nil, errUnavailable
	}
	name, err := serviceName(C.GoString(&team[0]))
	if err != nil {
		return nil, err
	}
	service := C.CString(name)
	defer C.free(unsafe.Pointer(service))
	token := cgo.NewHandle(accept)
	owner := C.hp_packet_listen(service, C.uintptr_t(token))
	if owner == nil {
		token.Delete()
		return nil, errUnavailable
	}
	return func() {
		// Synchronizes with all callbacks, including those of old peers.
		C.hp_packet_stop(owner)
		token.Delete()
	}, nil
}

//export hp_packet_pair
func hp_packet_pair(token C.uintptr_t) C.int {
	// Protect the close-on-exec gap from concurrent worker launches. The
	// remote fd is copied into the XPC reply and closed by the native caller.
	syscall.ForkLock.RLock()
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err == nil {
		syscall.CloseOnExec(pair[0])
		syscall.CloseOnExec(pair[1])
	}
	syscall.ForkLock.RUnlock()
	if err != nil {
		return -1
	}
	f := os.NewFile(uintptr(pair[0]), "local-packet-stream")
	conn, err := net.FileConn(f) // duplicates as non-blocking and close-on-exec
	_ = f.Close()
	if err != nil {
		_ = syscall.Close(pair[1])
		return -1
	}
	accept := cgo.Handle(token).Value().(func(net.Conn))
	accept(conn)
	return C.int(pair[1])
}
