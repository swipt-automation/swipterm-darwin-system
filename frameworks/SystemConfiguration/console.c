#include "swipterm.h"

#include <SystemConfiguration/SystemConfiguration.h>

extern void _SCErrorSet(int status);

// The console state is published by the graphical login session, independently of terminal logins.
// Follow configd's SCDConsoleUser.c contract: missing or malformed values leave the caller's IDs untouched.
SWIPTERM_EXPORT CFStringRef SCDynamicStoreKeyCreateConsoleUser(CFAllocatorRef allocator) {
    return SCDynamicStoreKeyCreate(allocator, CFSTR("%@/%@/%@"), kSCDynamicStoreDomainState, CFSTR("Users"),
                                   CFSTR("ConsoleUser"));
}

static CFDictionaryRef console_state(SCDynamicStoreRef store) {
    CFStringRef key = SCDynamicStoreKeyCreateConsoleUser(nullptr);
    CFPropertyListRef state = SCDynamicStoreCopyValue(store, key);
    CFRelease(key);
    if (state && CFGetTypeID(state) == CFDictionaryGetTypeID()) {
        return state;
    }
    if (state) {
        CFRelease(state);
    }
    _SCErrorSet(kSCStatusNoKey);
    return nullptr;
}

static void copy_id(CFDictionaryRef state, CFStringRef key, uint32_t *out) {
    CFNumberRef number = CFDictionaryGetValue(state, key);
    int32_t value;
    if (out && number && CFGetTypeID(number) == CFNumberGetTypeID() &&
        CFNumberGetValue(number, kCFNumberSInt32Type, &value)) {
        *out = (uint32_t)value;
    }
}

SWIPTERM_EXPORT CFStringRef SCDynamicStoreCopyConsoleUser(SCDynamicStoreRef store, uid_t *uid, gid_t *gid) {
    CFDictionaryRef state = console_state(store);
    if (!state) {
        return nullptr;
    }
    CFStringRef name = CFDictionaryGetValue(state, CFSTR("Name"));
    if (name && CFGetTypeID(name) == CFStringGetTypeID()) {
        CFRetain(name);
        copy_id(state, CFSTR("UID"), uid);
        copy_id(state, CFSTR("GID"), gid);
    } else {
        name = nullptr;
        _SCErrorSet(kSCStatusNoKey);
    }
    CFRelease(state);
    return name;
}

SWIPTERM_EXPORT CFArrayRef SCDynamicStoreCopyConsoleInformation(SCDynamicStoreRef store) {
    CFDictionaryRef state = console_state(store);
    if (!state) {
        return nullptr;
    }
    CFArrayRef sessions = CFDictionaryGetValue(state, CFSTR("SessionInfo"));
    if (sessions && CFGetTypeID(sessions) == CFArrayGetTypeID()) {
        CFRetain(sessions);
    } else {
        sessions = nullptr;
        _SCErrorSet(kSCStatusNoKey);
    }
    CFRelease(state);
    return sessions;
}
