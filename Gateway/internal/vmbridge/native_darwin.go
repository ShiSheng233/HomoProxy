//go:build darwin && cgo

package vmbridge

/*
#cgo CFLAGS: -fblocks -fobjc-arc -mmacosx-version-min=26.0
#cgo LDFLAGS: -mmacosx-version-min=26.0 -framework vmnet -framework Foundation -framework SystemConfiguration -framework CoreFoundation
#include <stdlib.h>
#include "native_darwin.h"
*/
import "C"

import (
	"fmt"
	"net"
	"os"
	"sort"
	"unsafe"
)

// Interfaces only lists names returned by vmnet. Enumeration does not
// create, modify or attach an interface.
func Interfaces() ([]Interface, error) {
	var list *C.hp_physical
	var count C.size_t
	if err := statusError("list interfaces", C.hp_list_bridges(&list, &count)); err != nil {
		if err == ErrEnumeration {
			return nil, err
		}
		return nil, fmt.Errorf("%w: %w", ErrEnumeration, err)
	}
	defer C.free(unsafe.Pointer(list))
	interfaces := make([]Interface, 0, int(count))
	if count == 0 {
		return interfaces, nil
	}
	// Read a single OS snapshot. A missing entry can mean the adapter was
	// unplugged. A failed lookup of the whole inventory is never an empty LAN.
	nics, err := net.Interfaces()
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrEnumeration, err)
	}
	byName := make(map[string]net.Interface, len(nics))
	for _, nic := range nics {
		byName[nic.Name] = nic
	}
	for _, item := range unsafe.Slice(list, int(count)) {
		name := C.GoString(&item.name[0])
		nic, exists := byName[name]
		if !exists || len(nic.HardwareAddr) != 6 || nic.Flags&net.FlagLoopback != 0 {
			continue // the adapter may have disappeared since taking the snapshot
		}
		info := Interface{
			Name: name, DisplayName: C.GoString(&item.display_name[0]), Kind: C.GoString(&item.kind[0]),
			MAC: nic.HardwareAddr.String(), MTU: nic.MTU,
			Up: nic.Flags&net.FlagUp != 0, Running: nic.Flags&net.FlagRunning != 0,
			IPv4: []string{}, IPv6: []string{},
		}
		addresses, err := nic.Addrs()
		if err != nil {
			return nil, fmt.Errorf("%w: %w", ErrEnumeration, err)
		}
		for _, addr := range addresses {
			if ip, ok := addr.(*net.IPNet); ok {
				if ip.IP.To4() != nil {
					info.IPv4 = append(info.IPv4, ip.String())
				} else {
					info.IPv6 = append(info.IPv6, ip.String())
				}
			}
		}
		interfaces = append(interfaces, info)
	}
	sort.Slice(interfaces, func(i, j int) bool { return interfaces[i].Name < interfaces[j].Name })
	var rows *C.hp_ipv4_service
	n := C.hp_copy_ipv4_services(&rows)
	defer C.hp_free_ipv4_services(rows, n)
	services := make([]ipv4Service, 0, int(n))
	for _, row := range unsafe.Slice(rows, int(n)) {
		services = append(services, ipv4Service{
			name: C.GoString(&row.name[0]), addresses: C.GoString(row.addresses), dns: C.GoString(row.dns),
			order: int(row.order), primary: row.primary != 0, fallback: row.fallback != 0,
		})
	}
	applyServices(interfaces, services)
	return interfaces, nil
}

type nativeLink struct{ owner unsafe.Pointer }

func openNative(name string, id [16]byte) (linkIO, linkInfo, error) {
	device := C.CString(name)
	defer C.free(unsafe.Pointer(device))
	var c C.hp_link
	status := C.hp_open_bridge(device, (*C.uint8_t)(&id[0]), &c)
	if err := statusError("open bridge", status); err != nil {
		return nil, linkInfo{}, err
	}
	return &nativeLink{owner: c.owner}, linkInfo{
		mac: C.GoString(&c.mac[0]), mtu: int(c.mtu), maxFrame: int(c.max_frame),
		readLimit: int(c.read_limit), writeLimit: int(c.write_limit),
	}, nil
}

func (l *nativeLink) read(data []byte, lengths []uint32, stride int) (int, error) {
	r := C.hp_read_frames(l.owner, (*C.uint8_t)(&data[0]), (*C.uint32_t)(&lengths[0]), C.int(len(lengths)), C.size_t(stride))
	return int(r.count), statusError("receive", r.status)
}

func (l *nativeLink) write(data []byte, lengths []uint32, stride int) (int, error) {
	r := C.hp_write_frames(l.owner, (*C.uint8_t)(&data[0]), (*C.uint32_t)(&lengths[0]), C.int(len(lengths)), C.size_t(stride))
	return int(r.count), statusError("send", r.status)
}

func (l *nativeLink) interrupt() { C.hp_interrupt_bridge(l.owner) }

func (l *nativeLink) stop() error {
	status := C.hp_stop_bridge(l.owner)
	l.owner = nil
	return statusError("stop", status)
}

// vmnet's return codes are not errno values. Keep caller-visible categories
// independent from the textual SDK diagnostics and numeric return codes.
func statusError(action string, status C.int) error {
	switch status {
	case 1000: // VMNET_SUCCESS
		return nil
	case C.HP_INTERRUPTED:
		return net.ErrClosed
	case C.HP_TIMEOUT:
		return fmt.Errorf("vmnet: %s: %w", action, os.ErrDeadlineExceeded)
	case C.HP_ENUMERATION_FAILED:
		return ErrEnumeration
	case 1004: // VMNET_SETUP_INCOMPLETE
		return ErrNotReady
	case 1005, 1010: // VMNET_INVALID_ACCESS, VMNET_NOT_AUTHORIZED
		return fmt.Errorf("vmnet: %s (%d): %w, check the approved gateway service or VM networking entitlement", action, status, os.ErrPermission)
	case 1009: // VMNET_SHARING_SERVICE_BUSY
		return ErrSharingBusy
	}
	message := map[C.int]string{
		C.HP_MALFORMED: "invalid response from vmnet",
		1001:           "operation failed",
		1002:           "out of memory",
		1003:           "invalid bridge or frame parameters",
		1006:           "frame exceeds interface limit",
		1007:           "kernel packet buffers exhausted",
		1008:           "packet batch exceeds interface limit",
	}[status]
	if message == "" {
		message = "unknown error"
	}
	return fmt.Errorf("vmnet: %s: %s (%d)", action, message, status)
}
