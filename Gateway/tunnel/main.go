//go:build darwin && cgo

// This package is built as a C archive and linked into the packet tunnel
// provider. Free each non-NULL string or serialized snapshot exactly once.
package main

/*
#include <stdlib.h>
#include <stdint.h>
*/
import "C"

import (
	"errors"
	"sync"
	"sync/atomic"
	"unsafe"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"google.golang.org/protobuf/proto"
)

var provider struct {
	sync.Mutex
	core *engine.Engine
	flow atomic.Pointer[packetFlow]
}

func result(err error) *C.char {
	if err == nil {
		return nil
	}
	return C.CString(err.Error())
}

//export HPTunnelStartFlow
func HPTunnelStartFlow(message *C.uint8_t, length C.int, token C.uint64_t) *C.char {
	cfg, err := decodeControl(message, length)
	if err != nil {
		return result(err)
	}
	provider.Lock()
	defer provider.Unlock()
	if provider.core != nil || token == 0 {
		return result(errors.New("packet tunnel session is not available"))
	}
	flow := newPacketFlow(uint64(token))
	if err := flow.core.StartTraced(cfg.Config, cfg.Book); err != nil {
		flow.stop()
		return result(errors.Join(err, flow.core.Close()))
	}
	provider.core = flow.core
	provider.flow.Store(flow)
	return nil
}

// HPTunnelInput and HPTunnelRead borrow Swift's memory only for the duration
// of the call. A generation token prevents a stale callback reaching a new
// tunnel, even when the operating system reuses the provider instance.
//
//export HPTunnelInput
func HPTunnelInput(token C.uint64_t, data *C.uint8_t, length C.int) C.int {
	flow := provider.flow.Load()
	if flow == nil || flow.token != uint64(token) || data == nil || length <= 0 || length > maxBatch {
		return -1
	}
	return C.int(flow.input(unsafe.Slice((*byte)(unsafe.Pointer(data)), int(length))))
}

//export HPTunnelRead
func HPTunnelRead(token C.uint64_t, data *C.uint8_t, capacity C.int) C.int {
	flow := provider.flow.Load()
	if flow == nil || flow.token != uint64(token) || data == nil || capacity < maxFrame || capacity > maxBatch {
		return -1
	}
	return C.int(flow.read(unsafe.Slice((*byte)(unsafe.Pointer(data)), int(capacity))))
}

//export HPTunnelStart
func HPTunnelStart(config *C.char, fd C.int) *C.char {
	provider.Lock()
	defer provider.Unlock()
	if provider.core != nil {
		return result(errors.New("packet tunnel is already running"))
	}
	core, err := engine.NewTunnel(int(fd))
	if err != nil {
		return result(err)
	}
	if err := core.StartOrReload(C.GoString(config)); err != nil {
		return result(errors.Join(err, core.Close()))
	}
	provider.core = core
	return nil
}

//export HPTunnelReload
func HPTunnelReload(message *C.uint8_t, length C.int) *C.char {
	cfg, err := decodeControl(message, length)
	if err != nil {
		return result(err)
	}
	provider.Lock()
	defer provider.Unlock()
	if provider.core == nil {
		return result(engine.ErrNotRunning)
	}
	return result(provider.core.StartTraced(cfg.Config, cfg.Book))
}

//export HPTunnelSnapshot
func HPTunnelSnapshot(length *C.int) *C.char {
	provider.Lock()
	defer provider.Unlock()
	if length == nil {
		return nil
	}
	*length = 0
	if provider.core == nil {
		return nil
	}
	payload, err := encodeSnapshot(provider.core.Snapshot())
	if err != nil {
		return nil
	}
	*length = C.int(len(payload))
	// Swift reads by length, including embedded zero bytes. CString supplies
	// a non-NULL, releasable pointer even for the empty protobuf message.
	return C.CString(string(payload))
}

//export HPTunnelStop
func HPTunnelStop() *C.char {
	provider.Lock()
	defer provider.Unlock()
	if provider.core == nil {
		return nil
	}
	if flow := provider.flow.Swap(nil); flow != nil {
		flow.stop()
	}
	err := provider.core.Close()
	provider.core = nil
	return result(err)
}

//export HPTunnelFree
func HPTunnelFree(value *C.char) { C.free(unsafe.Pointer(value)) }

func main() {}

func decodeControl(ptr *C.uint8_t, length C.int) (*api.TracedConfig, error) {
	if ptr == nil || length <= 0 || length > (12<<20)+1024 {
		return nil, errors.New("invalid message size")
	}
	return decodeProfile(unsafe.Slice((*byte)(unsafe.Pointer(ptr)), int(length)))
}
func decodeProfile(data []byte) (*api.TracedConfig, error) {
	v := new(api.TracedConfig)
	opts := proto.UnmarshalOptions{DiscardUnknown: true, RecursionLimit: 10}
	if opts.Unmarshal(data, v) != nil || v.Config == "" || len(v.Config) > 8<<20 || v.Book == nil || proto.Size(v.Book) > 4<<20 {
		return nil, errors.New("invalid profile or rule index")
	}
	return v, nil
}
