//go:build darwin && cgo

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <xpc/xpc.h>
#include <unistd.h>

extern int hp_packet_pair(uintptr_t token);

// Use the running daemon's signing team, never a name sent by the client.
int hp_packet_team(char *team) {
    SecCodeRef code = NULL;
    CFDictionaryRef info = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &code) != errSecSuccess || !code) return 0;
    OSStatus status = SecCodeCopySigningInformation((SecStaticCodeRef)code,
        kSecCSSigningInformation, &info);
    CFRelease(code);
    if (status != errSecSuccess || !info) return 0;
    CFStringRef value = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
    bool valid = value && CFGetTypeID(value) == CFStringGetTypeID() &&
        CFStringGetLength(value) == 10 &&
        CFStringGetCString(value, team, 11, kCFStringEncodingASCII);
    CFRelease(info);
    return valid;
}

void *hp_packet_listen(const char *service, uintptr_t handle) {
    dispatch_queue_t queue = dispatch_queue_create("dev.shisheng.homoproxy.packet-handoff", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t listener = xpc_connection_create_mach_service(service, queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (!listener) return NULL;
    // XPC checks the Apple-issued signing identity, team and exact identifier
    // on incoming requests. No authorization by PID, path or supplied fields.
    if (xpc_connection_set_peer_team_identity_requirement(listener, "dev.shisheng.homoproxy.tunnel") != 0) {
        xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {});
        xpc_connection_cancel(listener);
        xpc_connection_activate(listener);
        return NULL;
    }
    __block uintptr_t token = handle;
    // A live XPC connection is the extension's liveness signal. Do not let
    // peers continue to hold a stream after their listener is torn down.
    NSMutableDictionary<NSNumber *, id> *peers = [NSMutableDictionary dictionary];
    __block uint64_t nextPeer = 0;
    dispatch_block_t disconnect = ^{
        token = 0;
        for (xpc_connection_t peer in peers.allValues) xpc_connection_cancel(peer);
        [peers removeAllObjects];
    };
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) == XPC_TYPE_ERROR) {
            disconnect();
            return;
        }
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        if (!token) {
            xpc_connection_cancel(peer);
            return;
        }
        xpc_connection_set_target_queue(peer, queue);
        NSNumber *key = @(++nextPeer);
        peers[key] = peer;
        __block bool served = false;
        xpc_connection_set_event_handler(peer, ^(xpc_object_t request) {
            if (xpc_get_type(request) == XPC_TYPE_ERROR) {
                [peers removeObjectForKey:key];
                return;
            }
            if (!token || served || xpc_get_type(request) != XPC_TYPE_DICTIONARY) return;
            served = true;
            xpc_connection_t remote = xpc_dictionary_get_remote_connection(request);
            xpc_object_t reply = xpc_dictionary_create_reply(request);
            if (!remote || !reply) return;
            if (xpc_dictionary_get_uint64(request, "version") == 1) {
                int fd = hp_packet_pair(token);
                if (fd >= 0) {
                    xpc_dictionary_set_fd(reply, "stream", fd);
                    close(fd);
                }
            }
            xpc_connection_send_message(remote, reply);
        });
        xpc_connection_activate(peer);
    });
    xpc_connection_activate(listener);
    // Peers can outlive the listener. Every handler targets this serial queue,
    // so clearing the shared token also drains calls into Go before deletion.
    dispatch_block_t stop = ^{
        dispatch_sync(queue, ^{
            disconnect();
            xpc_connection_cancel(listener);
        });
    };
    return (__bridge_retained void *)[stop copy];
}

void hp_packet_stop(void *opaque) {
    dispatch_block_t stop = (__bridge_transfer dispatch_block_t)opaque;
    stop();
}
