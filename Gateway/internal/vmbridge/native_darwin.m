//go:build darwin && cgo

#import "native_darwin.h"
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <vmnet/vmnet.h>
#include <net/if.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <sys/uio.h>

#ifndef HP_VMNET_TIMEOUT
#define HP_VMNET_TIMEOUT (10 * NSEC_PER_SEC)
#endif

// Only vmnet decides which interfaces can be bridged. SystemConfiguration
// supplies human-readable labels, never additional bridge candidates.
int hp_list_bridges(hp_physical **items, size_t *count) {
    @autoreleasepool {
        *items = NULL;
        *count = 0;
        xpc_object_t names = vmnet_copy_shared_interface_list();
        if (!names || xpc_get_type(names) != XPC_TYPE_ARRAY) {
            return HP_ENUMERATION_FAILED;
        }
        size_t n = xpc_array_get_count(names);
        if (n == 0) return VMNET_SUCCESS;
        hp_physical *list = calloc(n, sizeof(*list));
        if (!list) return VMNET_MEM_FAILURE;
        CFArrayRef all = SCNetworkInterfaceCopyAll();
        if (!all) {
            free(list);
            return HP_ENUMERATION_FAILED;
        }
        for (size_t i = 0; i < n; i++) {
            const char *name = xpc_array_get_string(names, i);
            if (!name || !*name || strlen(name) >= sizeof(list[0].name)) continue;
            hp_physical *item = &list[(*count)++];
            strlcpy(item->name, name, sizeof(item->name));
            strlcpy(item->kind, "other", sizeof(item->kind));
            for (CFIndex j = 0; j < CFArrayGetCount(all); j++) {
                SCNetworkInterfaceRef nic = CFArrayGetValueAtIndex(all, j);
                CFStringRef bsd = SCNetworkInterfaceGetBSDName(nic);
                char buf[IFNAMSIZ];
                if (!bsd || !CFStringGetCString(bsd, buf, sizeof(buf), kCFStringEncodingUTF8)
                         || strcmp(buf, name) != 0) continue;
                CFStringRef kind = SCNetworkInterfaceGetInterfaceType(nic);
                if (kind && CFEqual(kind, kSCNetworkInterfaceTypeIEEE80211)) {
                    strlcpy(item->kind, "wifi", sizeof(item->kind));
                } else if (kind && CFEqual(kind, kSCNetworkInterfaceTypeEthernet)) {
                    strlcpy(item->kind, "ethernet", sizeof(item->kind));
                }
                CFStringRef display = SCNetworkInterfaceGetLocalizedDisplayName(nic);
                if (display && !CFStringGetCString(display, item->display_name,
                                                  sizeof(item->display_name), kCFStringEncodingUTF8)) {
                    item->display_name[0] = 0;
                }
                break;
            }
            if (!*item->display_name) strlcpy(item->display_name, name, sizeof(item->display_name));
        }
        CFRelease(all);
        *items = list;
        return VMNET_SUCCESS;
    }
}

// Blocks only capture ARC-owned state, never Go memory or stack pointers.
// A callback queued before cancellation may safely finish after Close.
@interface HPVMBridge : NSObject {
@public
    interface_ref interface;
    dispatch_queue_t queue;
    dispatch_semaphore_t wake;
    atomic_bool pending;
    atomic_bool interrupted;
    os_unfair_lock ioLock;
}
@end
@implementation HPVMBridge
@end

static void discard_bridge(HPVMBridge *link) {
    vmnet_stop_interface(link->interface, link->queue, ^(vmnet_return_t status) { (void)status; });
}

int hp_open_bridge(const char *name, const uint8_t *uuid, hp_link *out) {
    @autoreleasepool {
        HPVMBridge *link = [HPVMBridge new];
        link->queue = dispatch_queue_create("dev.shisheng.homoproxy.vmnet", DISPATCH_QUEUE_SERIAL);
        link->wake = dispatch_semaphore_create(0);
        atomic_init(&link->pending, false);
        atomic_init(&link->interrupted, false);
        link->ioLock = (os_unfair_lock)OS_UNFAIR_LOCK_INIT;

        // macOS 26's network_configuration_create API is for host/shared
        // networks. The physical bridge uses vmnet_start_interface instead.
        // Do not request vmnet DHCP, NAT, MTU overrides, virtio or offloads.
        xpc_object_t desc = xpc_dictionary_create_empty();
        xpc_dictionary_set_uint64(desc, vmnet_operation_mode_key, VMNET_BRIDGED_MODE);
        xpc_dictionary_set_string(desc, vmnet_shared_interface_name_key, name);
        xpc_dictionary_set_uuid(desc, vmnet_interface_id_key, uuid);
        xpc_dictionary_set_bool(desc, vmnet_allocate_mac_address_key, true);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block vmnet_return_t result = VMNET_FAILURE;
        __block xpc_object_t params = nil;
        __block bool abandoned = false, completed = false;
        link->interface = vmnet_start_interface(desc, link->queue, ^(vmnet_return_t status, xpc_object_t values) {
            if (abandoned) {
                if (status == VMNET_SUCCESS) discard_bridge(link);
                return;
            }
            result = status;
            params = values;
            completed = true;
            dispatch_semaphore_signal(done);
        });
        if (!link->interface) return VMNET_FAILURE;
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, HP_VMNET_TIMEOUT))) {
            // Serialize with the start callback, including completion just
            // after the deadline. Exactly one side disposes a late success.
            dispatch_async(link->queue, ^{
                abandoned = true;
                if (completed && result == VMNET_SUCCESS) discard_bridge(link);
            });
            return HP_TIMEOUT;
        }
        if (result != VMNET_SUCCESS) return result;
        const char *mac = params ? xpc_dictionary_get_string(params, vmnet_mac_address_key) : NULL;
        if (!mac || strlcpy(out->mac, mac, sizeof(out->mac)) >= sizeof(out->mac)) {
            discard_bridge(link);
            return HP_MALFORMED;
        }
        out->mtu = xpc_dictionary_get_uint64(params, vmnet_mtu_key);
        out->max_frame = xpc_dictionary_get_uint64(params, vmnet_max_packet_size_key);
        out->read_limit = xpc_dictionary_get_uint64(params, vmnet_read_max_packets_key);
        out->write_limit = xpc_dictionary_get_uint64(params, vmnet_write_max_packets_key);

        // Coalesce notifications. Reading a burst must not leave one stale
        // semaphore token per packet when all queues become idle.
        result = vmnet_interface_set_event_callback(link->interface, VMNET_INTERFACE_PACKETS_AVAILABLE,
            link->queue, ^(interface_event_t events, xpc_object_t event) {
                (void)event;
                if ((events & VMNET_INTERFACE_PACKETS_AVAILABLE) && !atomic_exchange(&link->pending, true)) {
                    dispatch_semaphore_signal(link->wake);
                }
            });
        if (result != VMNET_SUCCESS) {
            discard_bridge(link);
            return result;
        }
        out->owner = (__bridge_retained void *)link;
        return VMNET_SUCCESS;
    }
}

// The Go slices are borrowed only during this synchronous call. In particular,
// the callback above never reads packets and never references these buffers.
static hp_io_result transfer(HPVMBridge *link, uint8_t *data, uint32_t *lengths,
                             int count, size_t stride, bool writing) {
    if (count <= 0 || count > HP_IO_LIMIT || stride < ETHER_HDR_LEN ||
        stride > (256 * 1024) / (size_t)count) {
        return (hp_io_result){0, VMNET_INVALID_ARGUMENT};
    }
    struct vmpktdesc packets[HP_IO_LIMIT];
    struct iovec vectors[HP_IO_LIMIT];
    for (;;) {
        if (atomic_load(&link->interrupted)) return (hp_io_result){0, HP_INTERRUPTED};
        for (int i = 0; i < count; i++) {
            size_t size = writing ? lengths[i] : stride;
            if (size > stride || size < ETHER_HDR_LEN) return (hp_io_result){0, VMNET_INVALID_ARGUMENT};
            vectors[i] = (struct iovec){.iov_base = data + i * stride, .iov_len = size};
            packets[i] = (struct vmpktdesc){.vm_pkt_size = size, .vm_pkt_iov = &vectors[i], .vm_pkt_iovcnt = 1};
        }
        // Only the nonblocking SDK call is serialized, never the wait.
        int n = count;
        os_unfair_lock_lock(&link->ioLock);
        vmnet_return_t status = writing ? vmnet_write(link->interface, packets, &n)
                                        : vmnet_read(link->interface, packets, &n);
        os_unfair_lock_unlock(&link->ioLock);
        if (status != VMNET_SUCCESS) return (hp_io_result){0, status};
        if (n < 0 || n > count) return (hp_io_result){0, HP_MALFORMED};
        if (writing) return (hp_io_result){n, status};
        if (n) {
            for (int i = 0; i < n; i++) {
                if (packets[i].vm_pkt_size > stride) return (hp_io_result){0, HP_MALFORMED};
                lengths[i] = (uint32_t)packets[i].vm_pkt_size;
            }
            return (hp_io_result){n, status};
        }
        dispatch_semaphore_wait(link->wake, DISPATCH_TIME_FOREVER);
        atomic_store(&link->pending, false);
    }
}

hp_io_result hp_read_frames(void *owner, uint8_t *data, uint32_t *lengths, int count, size_t stride) {
    return transfer((__bridge HPVMBridge *)owner, data, lengths, count, stride, false);
}

hp_io_result hp_write_frames(void *owner, uint8_t *data, uint32_t *lengths, int count, size_t stride) {
    return transfer((__bridge HPVMBridge *)owner, data, lengths, count, stride, true);
}

void hp_interrupt_bridge(void *owner) {
    HPVMBridge *link = (__bridge HPVMBridge *)owner;
    atomic_store(&link->interrupted, true);
    dispatch_semaphore_signal(link->wake);
}

int hp_stop_bridge(void *owner) {
    @autoreleasepool {
        HPVMBridge *link = (__bridge_transfer HPVMBridge *)owner;
        vmnet_return_t detached = vmnet_interface_set_event_callback(link->interface,
            VMNET_INTERFACE_PACKETS_AVAILABLE, NULL, NULL);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block vmnet_return_t result = VMNET_FAILURE;
        vmnet_return_t request = vmnet_stop_interface(link->interface, link->queue, ^(vmnet_return_t status) {
            result = status;
            dispatch_semaphore_signal(done);
        });
        if (request != VMNET_SUCCESS) return request;
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, HP_VMNET_TIMEOUT))) {
            return HP_TIMEOUT;
        }
        return result == VMNET_SUCCESS ? detached : result;
    }
}
