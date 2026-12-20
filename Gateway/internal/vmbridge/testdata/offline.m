// Standalone offline test. Export fake SDK symbols in this executable,
// which is intentionally built without linking vmnet.framework.
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <vmnet/vmnet.h>
#include <assert.h>
#include <stdatomic.h>
#include <sys/uio.h>

#define HP_VMNET_TIMEOUT (500 * NSEC_PER_MSEC)
static bool no_inventory;
#define SCNetworkInterfaceCopyAll() (no_inventory ? NULL : CFArrayCreate(NULL, NULL, 0, NULL))
#include "../native_darwin.m"

static NSDictionary *storeFixture;
static CFDictionaryRef copyMockServices(SCDynamicStoreRef store, CFArrayRef keys, CFArrayRef patterns) {
    assert(!store && keys && patterns);
    assert(![(__bridge NSArray *)keys containsObject:@"State:/Network/Global/DNS"]);
    return storeFixture ? CFBridgingRetain(storeFixture) : NULL;
}
#define SCDynamicStoreCopyMultiple copyMockServices
#include "../services_darwin.m"

static void checkServices(void) {
    hp_ipv4_service *items = NULL;
    assert(hp_copy_ipv4_services(&items) == 0 && !items);
    NSMutableDictionary *fixture = [@{
        @"State:/Network/Global/IPv4": @{@"PrimaryService": @"vpn", @"PrimaryInterface": @"utun7"},
        @"Setup:/Network/Global/IPv4": @{@"ServiceOrder": @[@"unavailable", @"wifi"]},
        @"State:/Network/Global/DNS": @{@"ServerAddresses": @[@"172.19.0.2"]},
        @"State:/Network/Service/vpn/IPv4": @{@"InterfaceName": @"utun7", @"Addresses": @[@"172.19.0.1"]},
        @"State:/Network/Service/vpn/DNS": @{@"ServerAddresses": @[@"172.19.0.2"]},
        @"Setup:/Network/Service/wifi/Interface": @{@"DeviceName": @"en0"},
        @"State:/Network/Service/wifi/IPv4": @{@"InterfaceName": @"en0", @"Addresses": @[@"192.168.2.3"],
                                               @"Router": @"192.168.2.1"},
        @"State:/Network/Service/wifi/DNS": @{@"ServerAddresses": @[@"192.168.2.1", @"192.168.2.1", @"::1",
            @"127.0.0.1", @"169.254.1.2", @"224.0.0.1", @"0.0.0.0", @"bad", @42, @"192.0.2.5"]}
    } mutableCopy];
    storeFixture = fixture;
    size_t n = hp_copy_ipv4_services(&items);
    assert(n == 1 && !items[0].primary && items[0].fallback && items[0].order == 2);
    assert(!strcmp(items[0].name, "en0") && !strcmp(items[0].addresses, "192.168.2.3"));
    assert(!strcmp(items[0].dns, "192.168.2.1,192.0.2.5"));
    hp_free_ipv4_services(items, n);
    fixture[@"State:/Network/Global/IPv4"] = @{@"PrimaryService": @"wifi", @"PrimaryInterface": @"en0"};
    fixture[@"Setup:/Network/Service/wifi/DNS"] = @{@"ServerAddresses": @[@"198.51.100.7"]};
    n = hp_copy_ipv4_services(&items);
    assert(n == 1 && items[0].primary && !items[0].fallback && !strcmp(items[0].dns, "198.51.100.7"));
    hp_free_ipv4_services(items, n);
    for (NSDictionary *dns in @[
        @{@"ServerAddresses": @[@"::1"]},
        @{@"ServerAddresses": @[@"192.0.2.1"], @"SupplementalMatchDomains": @[@"example.invalid"]},
        @{@"ServerAddresses": @[@"172.19.0.2"], @"InterfaceName": @"utun7"}
    ]) {
        fixture[@"Setup:/Network/Service/wifi/DNS"] = dns;
        n = hp_copy_ipv4_services(&items);
        assert(n == 1 && items[0].primary && !items[0].dns);
        hp_free_ipv4_services(items, n);
    }
    fixture[@"Setup:/Network/Service/wifi/Interface"] = @{@"DeviceName": @"en9"};
    n = hp_copy_ipv4_services(&items);
    assert(!n);
    hp_free_ipv4_services(items, n);
    storeFixture = nil;
}

#define KEY(name) const char *const name = #name
KEY(vmnet_operation_mode_key);
KEY(vmnet_shared_interface_name_key);
KEY(vmnet_interface_id_key);
KEY(vmnet_allocate_mac_address_key);
KEY(vmnet_mac_address_key);
KEY(vmnet_mtu_key);
KEY(vmnet_max_packet_size_key);
KEY(vmnet_read_max_packets_key);
KEY(vmnet_write_max_packets_key);

static enum { working, denied, late, bad_mac, no_events, busy, conflict, bad_list, empty_list } mode;
static dispatch_semaphore_t reading, stopped;
static vmnet_interface_event_callback_t notify;
static dispatch_block_t delayed;
static atomic_bool available;
static atomic_int stops;
static uint8_t identity[16] = {1, 2, 3};
static uint8_t object;

xpc_object_t vmnet_copy_shared_interface_list(void) {
    if (mode == bad_list) return xpc_dictionary_create_empty();
    xpc_object_t list = xpc_array_create_empty();
    if (mode == empty_list) return list;
    xpc_array_set_string(list, XPC_ARRAY_APPEND, "offline");
    xpc_array_set_string(list, XPC_ARRAY_APPEND, "name-too-long-for-ifnamesiz");
    return list;
}

interface_ref vmnet_start_interface(xpc_object_t d, dispatch_queue_t q,
                                    vmnet_start_interface_completion_handler_t done) {
    assert(xpc_dictionary_get_count(d) == 4);
    assert(xpc_dictionary_get_uint64(d, vmnet_operation_mode_key) == VMNET_BRIDGED_MODE);
    assert(!strcmp(xpc_dictionary_get_string(d, vmnet_shared_interface_name_key), "offline"));
    assert(!memcmp(xpc_dictionary_get_uuid(d, vmnet_interface_id_key), identity, 16));
    assert(xpc_dictionary_get_bool(d, vmnet_allocate_mac_address_key));
    xpc_object_t p = xpc_dictionary_create_empty();
    if (mode != bad_mac) xpc_dictionary_set_string(p, vmnet_mac_address_key, "02:11:22:33:44:55");
    xpc_dictionary_set_uint64(p, vmnet_mtu_key, 1500);
    xpc_dictionary_set_uint64(p, vmnet_max_packet_size_key, 1518);
    xpc_dictionary_set_uint64(p, vmnet_read_max_packets_key, 2);
    xpc_dictionary_set_uint64(p, vmnet_write_max_packets_key, 3);
    vmnet_return_t status = mode == denied ? VMNET_NOT_AUTHORIZED : VMNET_SUCCESS;
    if (mode == conflict) status = VMNET_SHARING_SERVICE_BUSY;
    dispatch_block_t complete = ^{ dispatch_async(q, ^{ done(status, p); }); };
    if (mode == late) delayed = complete;
    else complete();
    return (interface_ref)&object;
}

vmnet_return_t vmnet_interface_set_event_callback(interface_ref ref, interface_event_t mask,
    dispatch_queue_t queue, vmnet_interface_event_callback_t callback) {
    assert(ref && mask == VMNET_INTERFACE_PACKETS_AVAILABLE && (!!queue == !!callback));
    if (mode == no_events) return VMNET_SETUP_INCOMPLETE;
    notify = callback;
    return VMNET_SUCCESS;
}

vmnet_return_t vmnet_stop_interface(interface_ref ref, dispatch_queue_t queue,
                                    vmnet_interface_completion_handler_t done) {
    assert(ref);
    atomic_fetch_add(&stops, 1);
    dispatch_semaphore_signal(stopped);
    dispatch_async(queue, ^{ done(VMNET_SUCCESS); });
    return VMNET_SUCCESS;
}

vmnet_return_t vmnet_read(interface_ref ref, struct vmpktdesc *p, int *n) {
    assert(ref && *n == 2);
    if (!atomic_exchange(&available, false)) {
        *n = 0;
        dispatch_semaphore_signal(reading);
        return VMNET_SUCCESS;
    }
    for (int i = 0; i < 2; i++) {
        assert(p[i].vm_pkt_iovcnt == 1 && !p[i].vm_flags);
        assert(p[i].vm_pkt_size == 1518 && p[i].vm_pkt_iov->iov_len == 1518);
        p[i].vm_pkt_size = 342 + i;
        memset(p[i].vm_pkt_iov->iov_base, i ? 0x33 : 0xff, p[i].vm_pkt_size);
    }
    return VMNET_SUCCESS;
}

vmnet_return_t vmnet_write(interface_ref ref, struct vmpktdesc *p, int *n) {
    assert(ref && *n == 2);
    for (int i = 0; i < 2; i++) {
        assert(p[i].vm_pkt_size == p[i].vm_pkt_iov->iov_len && p[i].vm_pkt_size == 342u + i);
        assert(*(uint8_t *)p[i].vm_pkt_iov->iov_base == (i ? 0x33 : 0xff));
    }
    return mode == busy ? VMNET_BUFFER_EXHAUSTED : VMNET_SUCCESS;
}

static void wait_for(dispatch_semaphore_t s) {
    assert(!dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)));
}

int main(void) {
    @autoreleasepool {
        checkServices();
        reading = dispatch_semaphore_create(0);
        stopped = dispatch_semaphore_create(0);
        hp_physical *ports;
        size_t n;
        mode = bad_list;
        assert(hp_list_bridges(&ports, &n) == HP_ENUMERATION_FAILED && !ports && n == 0);
        mode = empty_list;
        assert(hp_list_bridges(&ports, &n) == VMNET_SUCCESS && !ports && n == 0);
        mode = working;
        no_inventory = true;
        assert(hp_list_bridges(&ports, &n) == HP_ENUMERATION_FAILED && !ports && n == 0);
        no_inventory = false;
        assert(hp_list_bridges(&ports, &n) == VMNET_SUCCESS && n == 1);
        assert(!strcmp(ports[0].name, "offline") && !strcmp(ports[0].display_name, "offline"));
        free(ports);

        hp_link l = {0};
        mode = conflict;
        assert(hp_open_bridge("offline", identity, &l) == VMNET_SHARING_SERVICE_BUSY && !l.owner);
        mode = denied;
        assert(hp_open_bridge("offline", identity, &l) == VMNET_NOT_AUTHORIZED && !l.owner);
        mode = bad_mac;
        assert(hp_open_bridge("offline", identity, &l) == HP_MALFORMED && !l.owner);
        wait_for(stopped);
        mode = no_events;
        assert(hp_open_bridge("offline", identity, &l) == VMNET_SETUP_INCOMPLETE && !l.owner);
        wait_for(stopped);
        mode = late;
        assert(hp_open_bridge("offline", identity, &l) == HP_TIMEOUT && !l.owner);
        delayed();
        delayed = nil;
        wait_for(stopped);

        mode = working;
        assert(hp_open_bridge("offline", identity, &l) == VMNET_SUCCESS && l.owner);
        assert(l.mtu == 1500 && l.max_frame == 1518 && l.read_limit == 2 && l.write_limit == 3);
        assert(!strcmp(l.mac, "02:11:22:33:44:55"));
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        uint8_t *data = calloc(2, l.max_frame);
        uint32_t *lengths = calloc(2, sizeof(uint32_t));
        __block hp_io_result received;
        dispatch_block_t reader = ^{
            received = hp_read_frames(l.owner, data, lengths, 2, l.max_frame);
            dispatch_semaphore_signal(done);
        };
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), reader);
        wait_for(reading);
        atomic_store(&available, true);
        notify(VMNET_INTERFACE_PACKETS_AVAILABLE, xpc_dictionary_create_empty());
        wait_for(done);
        assert(received.status == VMNET_SUCCESS && received.count == 2);
        assert(lengths[0] == 342 && lengths[1] == 343);
        assert(hp_write_frames(l.owner, data, lengths, 2, l.max_frame).count == 2);
        mode = busy;
        assert(hp_write_frames(l.owner, data, lengths, 2, l.max_frame).status == VMNET_BUFFER_EXHAUSTED);

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), reader);
        wait_for(reading);
        hp_interrupt_bridge(l.owner);
        wait_for(done);
        assert(received.status == HP_INTERRUPTED);
        vmnet_interface_event_callback_t late_event = notify;
        assert(hp_stop_bridge(l.owner) == VMNET_SUCCESS && !notify);
        assert(atomic_load(&stops) == 4);
        late_event(VMNET_INTERFACE_PACKETS_AVAILABLE, xpc_dictionary_create_empty());
        free(data);
        free(lengths);
    }
    return 0;
}
