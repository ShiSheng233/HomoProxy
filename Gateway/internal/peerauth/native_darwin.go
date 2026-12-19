//go:build darwin && cgo

package peerauth

/*
#cgo LDFLAGS: -framework CoreFoundation -framework Security -framework SystemConfiguration -lbsm
#include <stdint.h>
uint32_t hp_authorize_client(int fd);
int hp_is_console_user(uint32_t uid);
*/
import "C"

func verify(fd uintptr) uint32 {
	return uint32(C.hp_authorize_client(C.int(fd)))
}

func isConsole(uid uint32) bool {
	return C.hp_is_console_user(C.uint32_t(uid)) != 0
}
