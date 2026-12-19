// No socket, running process, signing identity or console session is queried.
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <assert.h>
#include <bsm/libbsm.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static enum {
    accepted, no_session, wrong_console, login_window, setup_user, root_user,
    no_credentials, invalid_socket, token_unavailable, token_short, token_ruid,
    token_euid, token_gid, token_pid, changed_token, changed_console,
    daemon_unsigned, daemon_adhoc, team_missing, team_malformed,
    guest_lookup_failed, peer_unsigned, peer_other_team, peer_other_app
} scenario;
static unsigned calls;

static int mock_getpeereid(int fd, uid_t *uid, gid_t *gid) {
    assert(fd == 123);
    *uid = scenario == root_user ? 0 : 508;
    *gid = 20;
    return scenario == no_credentials ? -1 : 0;
}

static int mock_getsockopt(int fd, int level, int option, void *value, socklen_t *size) {
    assert(fd == 123);
    if (level == SOL_SOCKET) {
        assert(option == SO_TYPE && *size == sizeof(int));
        *(int *)value = scenario == invalid_socket ? SOCK_DGRAM : SOCK_STREAM;
        return 0;
    }
    assert(level == SOL_LOCAL && option == LOCAL_PEERTOKEN && *size == sizeof(audit_token_t));
    calls++;
    if (scenario == token_unavailable) return -1;
    audit_token_t t = {{0}};
    t.val[0] = scenario == changed_token ? calls : 1;
    t.val[1] = scenario == root_user ? 0 : 508;
    if (scenario == token_short) (*size)--;
    *(audit_token_t *)value = t;
    return 0;
}

static CFStringRef mock_console(SCDynamicStoreRef store, uid_t *uid, gid_t *gid) {
    assert(!store && !gid);
    if (scenario == no_session) return NULL;
    *uid = scenario == root_user ? 0 : 508;
    if (scenario == wrong_console || (scenario == changed_console && calls > 1)) *uid = 509;
    if (scenario == login_window) return CFRetain(CFSTR("loginwindow"));
    if (scenario == setup_user) return CFRetain(CFSTR("_mbsetupuser"));
    return CFRetain(CFSTR("sample"));
}

static OSStatus mock_self(SecCSFlags flags, SecCodeRef *daemon) {
    assert(flags == 0);
    if (scenario == daemon_unsigned) return errSecCSUnsigned;
    *daemon = (SecCodeRef)CFRetain(CFSTR("daemon"));
    return errSecSuccess;
}

static OSStatus mock_signer(SecStaticCodeRef code, SecCSFlags flags, CFDictionaryRef *signer) {
    assert(CFEqual(code, CFSTR("daemon")) && flags == kSecCSSigningInformation);
    CFStringRef team = scenario == team_malformed ? CFSTR("ABCDE\"1234") : CFSTR("ABC123DE45");
    const void *keys[] = { kSecCodeInfoTeamIdentifier };
    const void *values[] = { team };
    *signer = CFDictionaryCreate(NULL, keys, values, scenario == team_missing ? 0 : 1,
                                  &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    return errSecSuccess;
}

static OSStatus mock_guest(SecCodeRef host, CFDictionaryRef attrs, SecCSFlags flags, SecCodeRef *peer) {
    assert(!host && flags == 0 && CFDictionaryGetCount(attrs) == 1);
    CFDataRef data = CFDictionaryGetValue(attrs, kSecGuestAttributeAudit);
    assert(data && CFDataGetLength(data) == sizeof(audit_token_t));
    audit_token_t token;
    CFDataGetBytes(data, CFRangeMake(0, sizeof(token)), (UInt8 *)&token);
    assert(token.val[0] == 1 && token.val[1] == 508);
    if (scenario == guest_lookup_failed) return errSecCSNoSuchCode;
    *peer = (SecCodeRef)CFRetain(CFSTR("app"));
    return errSecSuccess;
}

static OSStatus mock_check(SecCodeRef code, SecCSFlags flags, SecRequirementRef requirement) {
    CFStringRef source = NULL;
    assert(flags == 0 && SecRequirementCopyString(requirement, 0, &source) == errSecSuccess);
    char text[2048];
    assert(CFStringGetCString(source, text, sizeof(text), kCFStringEncodingUTF8));
    CFRelease(source);
    assert(strstr(text, "anchor apple generic") && strstr(text, "100.6.1.12") && strstr(text, "100.6.1.13"));
    if (CFEqual(code, CFSTR("daemon"))) {
        return scenario == daemon_adhoc ? errSecCSReqFailed : errSecSuccess;
    }
    assert(CFEqual(code, CFSTR("app")));
    assert(strstr(text, "identifier") && strstr(text, "dev.shisheng.homoproxy") &&
           strstr(text, "CFBundleIdentifier") && strstr(text, "subject.OU") && strstr(text, "ABC123DE45"));
    if (scenario == peer_unsigned) return errSecCSUnsigned;
    if (scenario == peer_other_team || scenario == peer_other_app) return errSecCSReqFailed;
    return errSecSuccess;
}

// Use synthetic token fields in this fixture only. The implementation uses
// libbsm's accessors for the opaque audit_token_t.
#define getpeereid mock_getpeereid
#define getsockopt mock_getsockopt
#define audit_token_to_euid(t) (scenario == token_euid ? 503u : (t).val[1])
#define audit_token_to_ruid(t) (scenario == token_ruid ? 503u : (t).val[1])
#define audit_token_to_egid(t) (scenario == token_gid ? 21u : 20u)
#define audit_token_to_pid(t) (scenario == token_pid ? 0 : 77)
#define SCDynamicStoreCopyConsoleUser mock_console
#define SecCodeCopySelf mock_self
#define SecCodeCopyGuestWithAttributes mock_guest
#define SecCodeCopySigningInformation mock_signer
#define SecCodeCheckValidity mock_check
#include "../native_darwin.c"

int main(void) {
    scenario = accepted;
    assert(hp_is_console_user(508) && !hp_is_console_user(509));
    assert(hp_authorize_client(123) == 508);
    for (int i = no_session; i <= peer_other_app; i++) {
        scenario = i;
        calls = 0;
        assert(hp_authorize_client(123) == 0);
    }
    return 0;
}
