#include "chpass/chpass.h"
#include "user.h"

static const char *utf8(CFStringRef string, char *buffer, size_t size) {
    if (!string) {
        return nullptr;
    }
    if (!CFStringGetCString(string, buffer, size, kCFStringEncodingUTF8)) {
        errx(1, "invalid user name");
    }
    return buffer;
}

ODRecordRef odGetUser(CFStringRef location, CFStringRef auth, CFStringRef user, CFDictionaryRef *attrs) {
    DSPath = CFSTR("/Local/Default");
    if (location && !CFEqual(location, DSPath)) {
        errx(1, "only /Local/Default is available");
    }
    char name[NAME_MAX + 1], authority[NAME_MAX + 1];
    ODRecordRef record = load_user(utf8(user, name, sizeof(name)), utf8(auth, authority, sizeof(authority)));
    *attrs = record;
    if (seteuid(getuid()) != 0) {
        err(1, "seteuid");
    }
    return record;
}

void odUpdateUser(ODRecordRef record, CFDictionaryRef original, CFDictionaryRef attrs) {
    bool changed = false;
    for (ENTRY *ep = list; attrs && ep->prompt; ep++) {
        CFStringRef key = *ep->attrName;
        CFStringRef value = CFDictionaryGetValue(attrs, key);
        if (!value || ep->restricted) {
            continue;
        }
        CFArrayRef values = CFDictionaryGetValue(original, key);
        CFStringRef previous = values && CFArrayGetCount(values) ? CFArrayGetValueAtIndex(values, 0) : CFSTR("");
        if (CFEqual(value, previous)) {
            continue;
        }
        if (CFEqual(value, CFSTR(""))) {
            CFDictionaryRemoveValue(record, key);
        } else {
            values = CFArrayCreate(nullptr, (const void **)&value, 1, &kCFTypeArrayCallBacks);
            CFDictionarySetValue(record, key, values);
            CFRelease(values);
        }
        changed = true;
    }
    if (!changed) {
        warnx("no changes made");
        return;
    }
    if (seteuid(0) != 0) {
        err(1, "seteuid");
    }
    save_record(record);
}
