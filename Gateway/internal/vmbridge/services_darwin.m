//go:build darwin && cgo

#import "native_darwin.h"
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <arpa/inet.h>

static NSDictionary *dictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSString *stringValue(id value) {
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

static bool usable4(id value) {
    NSString *text = stringValue(value);
    struct in_addr address;
    if (!text || !text.UTF8String || strlen(text.UTF8String) != text.length ||
        inet_pton(AF_INET, text.UTF8String, &address) != 1) return false;
    uint32_t ip = ntohl(address.s_addr);
    return (ip >> 24) != 0 && (ip >> 24) != 127 && (ip >> 24) < 224 && (ip >> 16) != 0xa9fe;
}

// Only canonical, unicast IPv4 literals cross the native boundary. In
// particular no domain names, service UUIDs or VPN routing rules are copied.
static char *copyAddresses(id value) {
    if (![value isKindOfClass:NSArray.class]) return NULL;
    NSMutableOrderedSet<NSString *> *ips = [NSMutableOrderedSet orderedSet];
    for (id entry in value) {
        if (usable4(entry)) [ips addObject:entry];
    }
    return ips.count ? strdup([ips.array componentsJoinedByString:@","].UTF8String) : NULL;
}

static NSString *serviceKey(NSString *domain, NSString *service, NSString *entity) {
    return [NSString stringWithFormat:@"%@:/Network/Service/%@/%@", domain, service, entity];
}

static char *copyDNS(NSDictionary *snapshot, NSString *service, NSString *name) {
    // Manual per-service DNS replaces DHCP DNS. Do not fall through to
    // network-provided servers when manual resolution is IPv6-only or local.
    NSDictionary *setup = dictionary(snapshot[serviceKey(@"Setup", service, @"DNS")]);
    NSDictionary *active = dictionary(snapshot[serviceKey(@"State", service, @"DNS")]);
    id manual = setup[@"ServerAddresses"];
    NSDictionary *dns = [manual isKindOfClass:NSArray.class] && [manual count] ? setup : active;
    NSString *bound = stringValue(dns[@"InterfaceName"]);
    if (bound && ![bound isEqualToString:name]) return NULL;
    id domains = dns[@"SupplementalMatchDomains"];
    if ([domains isKindOfClass:NSArray.class] && [domains count] && ![domains containsObject:@""]) return NULL;
    return copyAddresses(dns[@"ServerAddresses"]);
}

size_t hp_copy_ipv4_services(hp_ipv4_service **items) {
    @autoreleasepool {
        *items = NULL;
        // One coherent read. The global DNS entry can point into our own
        // tunnel, so it is deliberately absent even from this query.
        NSArray *keys = @[@"State:/Network/Global/IPv4", @"Setup:/Network/Global/IPv4"];
        NSArray *patterns = @[@"^State:/Network/Service/[^/]+/(IPv4|DNS)$",
                              @"^Setup:/Network/Service/[^/]+/(Interface|DNS)$"];
        NSDictionary *snapshot = CFBridgingRelease(SCDynamicStoreCopyMultiple(NULL,
            (__bridge CFArrayRef)keys, (__bridge CFArrayRef)patterns));
        if (!snapshot.count) return 0;
        NSDictionary *global = dictionary(snapshot[keys[0]]);
        NSString *primary = stringValue(global[@"PrimaryService"]);
        NSString *device = stringValue(global[@"PrimaryInterface"]);
        if (!device && primary) {
            device = stringValue(dictionary(snapshot[serviceKey(@"State", primary, @"IPv4")])[@"InterfaceName"]);
        }
        NSArray *order = dictionary(snapshot[keys[1]])[@"ServiceOrder"];
        if (![order isKindOfClass:NSArray.class]) order = @[];
        hp_ipv4_service *rows = calloc(snapshot.count, sizeof(*rows));
        if (!rows) return 0;
        size_t count = 0;
        for (NSString *key in snapshot) {
            if (![key hasPrefix:@"State:/Network/Service/"] || ![key hasSuffix:@"/IPv4"]) continue;
            NSArray<NSString *> *parts = [key componentsSeparatedByString:@"/"];
            if (parts.count != 5 || !parts[3].length) continue;
            NSString *sid = parts[3];
            NSDictionary *v4 = dictionary(snapshot[key]);
            NSString *name = stringValue(v4[@"InterfaceName"]);
            NSString *setup = stringValue(dictionary(snapshot[serviceKey(@"Setup", sid, @"Interface")])[@"DeviceName"]);
            if (![name hasPrefix:@"en"] || (setup && ![setup isEqualToString:name])) continue;
            hp_ipv4_service *row = &rows[count];
            if (![name getCString:row->name maxLength:sizeof(row->name) encoding:NSASCIIStringEncoding]) continue;
            row->addresses = copyAddresses(v4[@"Addresses"]);
            if (!row->addresses) continue;
            row->dns = copyDNS(snapshot, sid, name);
            NSUInteger index = [order indexOfObject:sid];
            row->order = index == NSNotFound ? 0 : index + 1;
            row->primary = [device isEqualToString:name] && (!primary || [primary isEqualToString:sid]);
            // A VPN replaces the global route. Only consider physical
            // services with an actual router and a configured service order.
            row->fallback = [device hasPrefix:@"utun"] && row->order && usable4(v4[@"Router"]);
            count++;
        }
        *items = rows;
        return count;
    }
}

void hp_free_ipv4_services(hp_ipv4_service *items, size_t count) {
    for (size_t i = 0; i < count; i++) {
        free(items[i].addresses);
        free(items[i].dns);
    }
    free(items);
}
