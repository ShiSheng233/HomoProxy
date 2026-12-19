//go:build darwin && cgo

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <bsm/libbsm.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

// Apple Development and Apple Distribution (WWDR), or Developer ID
// Application. Require both the issuing CA marker and the macOS app marker.
// Installer certificates, unsigned code and ad-hoc signatures do not qualify.
#define HP_APPLE_SIGNER \
    "anchor apple generic and (" \
    " (certificate 1[field.1.2.840.113635.100.6.2.1] exists and" \
    "  (certificate leaf[field.1.2.840.113635.100.6.1.12] exists or" \
    "   certificate leaf[field.1.2.840.113635.100.6.1.7] exists)) or" \
    " (certificate 1[field.1.2.840.113635.100.6.2.6] exists and" \
    "  certificate leaf[field.1.2.840.113635.100.6.1.13] exists))"

#define HP_CLIENT \
    " and identifier \"dev.shisheng.homoproxy\"" \
    " and info[CFBundleIdentifier] = \"dev.shisheng.homoproxy\"" \
    " and certificate leaf[subject.OU] = \"%@\""

static bool current_console(uid_t expected) {
    uid_t uid = (uid_t)-1;
    CFStringRef name = SCDynamicStoreCopyConsoleUser(NULL, &uid, NULL);
    if (!name) return false;
    bool match = uid == expected && uid != 0 && uid != (uid_t)-1 && uid != (uid_t)-2 &&
                 CFStringGetLength(name) > 0 && !CFEqual(name, CFSTR("loginwindow")) &&
                 !CFEqual(name, CFSTR("_mbsetupuser")) && !CFEqual(name, CFSTR("root"));
    CFRelease(name);
    return match;
}

int hp_is_console_user(uint32_t uid) {
    return current_console(uid);
}

static bool peer_token(int fd, audit_token_t *token) {
    uid_t uid;
    gid_t gid;
    socklen_t n = sizeof(*token);
    return getpeereid(fd, &uid, &gid) == 0 &&
           getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, token, &n) == 0 && n == sizeof(*token) &&
           audit_token_to_pid(*token) > 1 &&
           audit_token_to_euid(*token) == uid && audit_token_to_ruid(*token) == uid &&
           audit_token_to_egid(*token) == gid && current_console(uid);
}

static bool satisfies(SecCodeRef code, CFStringRef expression) {
    SecRequirementRef requirement = NULL;
    if (!code || !expression ||
        SecRequirementCreateWithString(expression, kSecCSDefaultFlags, &requirement) != errSecSuccess ||
        !requirement) return false;
    // Check running code, not a path supplied by the peer or a reusable PID.
    OSStatus result = SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement);
    CFRelease(requirement);
    return result == errSecSuccess;
}

static bool valid_team(CFStringRef team) {
    if (!team || CFGetTypeID(team) != CFStringGetTypeID() || CFStringGetLength(team) != 10) return false;
    for (CFIndex i = 0; i < 10; i++) {
        UniChar c = CFStringGetCharacterAtIndex(team, i);
        if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) return false;
    }
    return true;
}

static bool signed_client(audit_token_t token) {
    bool allowed = false;
    SecCodeRef daemon = NULL, client = NULL;
    CFDictionaryRef signer = NULL, attributes = NULL;
    CFDataRef audit = NULL;
    CFStringRef policy = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &daemon) != errSecSuccess ||
        !satisfies(daemon, CFSTR(HP_APPLE_SIGNER))) goto done;
    if (SecCodeCopySigningInformation((SecStaticCodeRef)daemon, kSecCSSigningInformation,
                                      &signer) != errSecSuccess || !signer) goto done;
    CFStringRef team = CFDictionaryGetValue(signer, kSecCodeInfoTeamIdentifier);
    if (!valid_team(team)) goto done;
    policy = CFStringCreateWithFormat(NULL, NULL, CFSTR(HP_APPLE_SIGNER HP_CLIENT), team);
    audit = CFDataCreate(NULL, (const UInt8 *)&token, sizeof(token));
    if (!policy || !audit) goto done;
    const void *keys[] = { kSecGuestAttributeAudit };
    const void *values[] = { audit };
    attributes = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                    &kCFTypeDictionaryValueCallBacks);
    if (!attributes ||
        SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &client) != errSecSuccess) goto done;
    allowed = satisfies(client, policy);
done:
    if (client) CFRelease(client);
    if (attributes) CFRelease(attributes);
    if (audit) CFRelease(audit);
    if (policy) CFRelease(policy);
    if (signer) CFRelease(signer);
    if (daemon) CFRelease(daemon);
    return allowed;
}

uint32_t hp_authorize_client(int fd) {
    int kind = 0;
    socklen_t size = sizeof(kind);
    audit_token_t before, after;
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &size) != 0 ||
        size != sizeof(kind) || kind != SOCK_STREAM) return 0;
    // Recheck after signature verification to reject a disconnect, process
    // change or console switch while the Security framework was working.
    if (!peer_token(fd, &before) || !signed_client(before) || !peer_token(fd, &after) ||
        memcmp(&before, &after, sizeof(before)) != 0) return 0;
    return audit_token_to_euid(before);
}
