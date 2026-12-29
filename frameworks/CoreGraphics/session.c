#include <CoreFoundation/CoreFoundation.h>
#include <bsm/audit_session.h>
#include <notify.h>
#include <os/lock.h>
#include <pwd.h>
#include <unistd.h>

#include "swipterm.h"

SWIPTERM_EXPORT const CFStringRef kCGSSessionAuditIDKey = CFSTR("kCGSSessionAuditIDKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionConsoleSetKey = CFSTR("kCGSSessionConsoleSetKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionGroupIDKey = CFSTR("kCGSSessionGroupIDKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionIDKey = CFSTR("kCGSSessionIDKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionLongUserNameKey = CFSTR("kCGSessionLongUserNameKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionOnConsoleKey = CFSTR("kCGSSessionOnConsoleKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionOrderingKey = CFSTR("kCGSSessionOrderingKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionSecureInputPID = CFSTR("kCGSSessionSecureInputPID");
SWIPTERM_EXPORT const CFStringRef kCGSSessionUserIDKey = CFSTR("kCGSSessionUserIDKey");
SWIPTERM_EXPORT const CFStringRef kCGSSessionUserNameKey = CFSTR("kCGSSessionUserNameKey");

static void set_number(CFMutableDictionaryRef dictionary, CFStringRef key, int64_t value) {
    CFNumberRef number = CFNumberCreate(nullptr, kCFNumberSInt64Type, &value);
    CFDictionarySetValue(dictionary, key, number);
    CFRelease(number);
}

static void set_string(CFMutableDictionaryRef dictionary, CFStringRef key, const char *value) {
    CFStringRef string = CFStringCreateWithFileSystemRepresentation(nullptr, value);
    if (string != nullptr) {
        CFDictionarySetValue(dictionary, key, string);
        CFRelease(string);
    }
}

// The time at which the device was seen to be locked, or 0 while it is not.
static time_t screen_locked_since(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static int token = NOTIFY_TOKEN_INVALID;
    static time_t since;
    os_unfair_lock_lock(&lock);
    // SpringBoard keeps 1 as the state of this notification while the device is locked.
    if (token == NOTIFY_TOKEN_INVALID) {
        swipterm_notify_register_host_check("com.apple.springboard.lockstate", &token);
    }
    uint64_t state = 0;
    notify_get_state(token, &state);
    if (state == 0) {
        since = 0;
    } else if (since == 0) {
        since = time(nullptr);
    }
    time_t result = since;
    os_unfair_lock_unlock(&lock);
    return result;
}

SWIPTERM_EXPORT CFDictionaryRef CGSessionCopyCurrentDictionary(void) {
    CFMutableDictionaryRef session =
        CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    uid_t uid = getuid();
    auditinfo_addr_t audit;
    if (getaudit_addr(&audit, sizeof(audit)) == 0) {
        if (audit.ai_auid != AU_DEFAUDITID) {
            uid = audit.ai_auid;
        }
        set_number(session, kCGSSessionAuditIDKey, audit.ai_asid);
        set_number(session, CFSTR("kSCSecuritySessionID"), audit.ai_asid);
    }
    set_number(session, kCGSSessionUserIDKey, uid);
    struct passwd entry;
    struct passwd *user;
    char buffer[4096];
    if (getpwuid_r(uid, &entry, buffer, sizeof(buffer), &user) == 0 && user != nullptr) {
        set_number(session, kCGSSessionGroupIDKey, user->pw_gid);
        set_string(session, kCGSSessionUserNameKey, user->pw_name);
        set_string(session, kCGSSessionLongUserNameKey, user->pw_gecos);
    }
    CFDictionarySetValue(session, kCGSSessionOnConsoleKey, kCFBooleanTrue);
    CFDictionarySetValue(session, CFSTR("kCGSessionLoginDoneKey"), kCFBooleanTrue);
    CFDictionarySetValue(session, CFSTR("kCGSSessionLoginwindowSafeLogin"), kCFBooleanFalse);
    CFDictionarySetValue(session, CFSTR("kCGSSessionSystemSafeBoot"), kCFBooleanFalse);
    time_t locked = screen_locked_since();
    if (locked != 0) {
        CFDictionarySetValue(session, CFSTR("CGSSessionScreenIsLocked"), kCFBooleanTrue);
        set_number(session, CFSTR("CGSSessionScreenLockedTime"), locked);
    }
    return session;
}

SWIPTERM_EXPORT CFDictionaryRef CGSCopyCurrentSessionDictionary(void) {
    return CGSessionCopyCurrentDictionary();
}

SWIPTERM_EXPORT CFDictionaryRef CGSSessionCopyCurrentSessionProperties(void) {
    return CGSessionCopyCurrentDictionary();
}

SWIPTERM_EXPORT CFArrayRef CGSSessionCopyAllSessionProperties(void) {
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    CFArrayRef sessions = CFArrayCreate(nullptr, (const void **)&session, 1, &kCFTypeArrayCallBacks);
    CFRelease(session);
    return sessions;
}
