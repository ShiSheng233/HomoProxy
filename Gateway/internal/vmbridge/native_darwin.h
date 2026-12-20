#ifndef HP_NATIVE_VMNET_H
#define HP_NATIVE_VMNET_H

#include <stddef.h>
#include <stdint.h>

// Keep SDK types and Objective-C objects out of cgo-generated C.
enum {
    HP_IO_LIMIT = 64,
    HP_TIMEOUT = -1,
    HP_INTERRUPTED = -2,
    HP_MALFORMED = -3,
    HP_ENUMERATION_FAILED = -4,
};

typedef struct {
    char name[16];
    char display_name[256];
    char kind[12];
} hp_physical;

// Snapshot of an active SystemConfiguration IPv4 service. Keep this separate
// from bridge enumeration: resolver availability must not affect vmnet.
typedef struct {
    char name[16];
    char *addresses;
    char *dns;
    size_t order;
    int primary;
    int fallback;
} hp_ipv4_service;

size_t hp_copy_ipv4_services(hp_ipv4_service **items);
void hp_free_ipv4_services(hp_ipv4_service *items, size_t count);

typedef struct {
    char mac[18];
    uint64_t mtu, max_frame, read_limit, write_limit;
    void *owner;
} hp_link;

typedef struct {
    int count;
    int status;
} hp_io_result;

int hp_list_bridges(hp_physical **items, size_t *count);
int hp_open_bridge(const char *name, const uint8_t *uuid, hp_link *out);
hp_io_result hp_read_frames(void *owner, uint8_t *data, uint32_t *lengths, int count, size_t stride);
hp_io_result hp_write_frames(void *owner, uint8_t *data, uint32_t *lengths, int count, size_t stride);
void hp_interrupt_bridge(void *owner);
int hp_stop_bridge(void *owner);

#endif
