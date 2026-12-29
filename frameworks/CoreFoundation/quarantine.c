#include "corefoundation.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/xattr.h>
#include <unistd.h>

EXPORT const CFStringRef kCFURLQuarantinePropertiesKey = CFSTR("NSURLQuarantinePropertiesKey");
EXPORT const CFStringRef NSURLQuarantinePropertiesKey = CFSTR("NSURLQuarantinePropertiesKey");

static const char quarantine_attribute[] = "com.apple.quarantine";

static Boolean quarantine_fail(CFErrorRef *error, int code) {
    if (error != nullptr) {
        *error = CFErrorCreate(nullptr, kCFErrorDomainPOSIX, code, nullptr);
    }
    return false;
}

static bool quarantine_guest_path(CFURLRef url, char guest[PATH_MAX]) {
    char host[PATH_MAX];
    if (url == nullptr || !HOST(CFURLGetFileSystemRepresentation)(url, true, (UInt8 *)host, sizeof(host))) {
        return false;
    }
    return swipterm_path_to_guest(host, guest) || host[0] == '/';
}

EXPORT Boolean CFURLSetResourcePropertyForKey(CFURLRef url, CFStringRef key, CFTypeRef value, CFErrorRef *error) {
    if (key == nullptr || !CFEqual(key, kCFURLQuarantinePropertiesKey)) {
        return HOST(CFURLSetResourcePropertyForKey)(url, key, value, error);
    }
    char path[PATH_MAX];
    if (!quarantine_guest_path(url, path)) {
        return quarantine_fail(error, EINVAL);
    }
    if (value == nullptr || value == kCFNull) {
        return removexattr(path, quarantine_attribute, 0) == 0 || errno == ENOATTR || quarantine_fail(error, errno);
    }
    if (CFGetTypeID(value) != CFDictionaryGetTypeID()) {
        return quarantine_fail(error, EINVAL);
    }
    CFDictionaryRef properties = value;
    CFAbsoluteTime timestamp = CFAbsoluteTimeGetCurrent();
    CFTypeRef date = CFDictionaryGetValue(properties, CFSTR("LSQuarantineTimeStamp"));
    if (date != nullptr && CFGetTypeID(date) == CFDateGetTypeID()) {
        timestamp = CFDateGetAbsoluteTime(date);
    }
    char agent_buffer[256];
    const char *name = getprogname();
    CFTypeRef agent = CFDictionaryGetValue(properties, CFSTR("LSQuarantineAgentName"));
    if (agent != nullptr && CFGetTypeID(agent) == CFStringGetTypeID() &&
        CFStringGetCString(agent, agent_buffer, sizeof(agent_buffer), kCFStringEncodingUTF8)) {
        name = agent_buffer;
    }
    CFUUIDRef uuid = CFUUIDCreate(nullptr);
    CFStringRef event_string = CFUUIDCreateString(nullptr, uuid);
    CFRelease(uuid);
    char event[64] = "";
    CFStringGetCString(event_string, event, sizeof(event), kCFStringEncodingUTF8);
    CFRelease(event_string);
    unsigned long seconds = (unsigned long)(timestamp + kCFAbsoluteTimeIntervalSince1970);
    char data[1024];
    int length = snprintf(data, sizeof(data), "0081;%lx;%.*s;%s", seconds, (int)strcspn(name, ";"), name, event);
    if (length < 0 || length >= (int)sizeof(data)) {
        return quarantine_fail(error, EINVAL);
    }
    return setxattr(path, quarantine_attribute, data, (size_t)length, 0, 0) == 0 || quarantine_fail(error, errno);
}

// The host answers for the volume that holds the files, whatever they are mounted as.
static CFTypeRef guest_volume_property(CFURLRef url, CFStringRef key, CFTypeRef host) {
    char path[PATH_MAX];
    if (host == nullptr || !CFEqual(key, kCFURLVolumeIsReadOnlyKey) || !quarantine_guest_path(url, path)) {
        return host;
    }
    int fd = open(path, O_EVTONLY | O_SYMLINK | O_CLOEXEC);
    struct statfs info;
    bool found = fd >= 0 && fstatfs(fd, &info) == 0;
    if (fd >= 0) {
        close(fd);
    }
    return !found ? host : (info.f_flags & MNT_RDONLY) != 0 ? kCFBooleanTrue : kCFBooleanFalse;
}

EXPORT CFDictionaryRef CFURLCopyResourcePropertiesForKeys(CFURLRef url, CFArrayRef keys, CFErrorRef *error) {
    CFDictionaryRef properties = HOST(CFURLCopyResourcePropertiesForKeys)(url, keys, error);
    CFTypeRef host = properties ? CFDictionaryGetValue(properties, kCFURLVolumeIsReadOnlyKey) : nullptr;
    CFTypeRef guest = guest_volume_property(url, kCFURLVolumeIsReadOnlyKey, host);
    if (guest == host) {
        return properties;
    }
    CFMutableDictionaryRef result = CFDictionaryCreateMutableCopy(nullptr, 0, properties);
    CFDictionarySetValue(result, kCFURLVolumeIsReadOnlyKey, guest);
    CFRelease(properties);
    return result;
}

EXPORT Boolean CFURLCopyResourcePropertyForKey(CFURLRef url, CFStringRef key, void *value, CFErrorRef *error) {
    if (key == nullptr || !CFEqual(key, kCFURLQuarantinePropertiesKey)) {
        Boolean found = HOST(CFURLCopyResourcePropertyForKey)(url, key, value, error);
        if (found && value != nullptr) {
            // Both values of a Boolean live forever.
            *(CFTypeRef *)value = guest_volume_property(url, key, *(CFTypeRef *)value);
        }
        return found;
    }
    char path[PATH_MAX];
    if (!quarantine_guest_path(url, path)) {
        return quarantine_fail(error, EINVAL);
    }
    char data[1024];
    ssize_t size = getxattr(path, quarantine_attribute, data, sizeof(data) - 1, 0, 0);
    if (size < 0 && errno != ENOATTR) {
        return quarantine_fail(error, errno);
    }
    if (size <= 0) {
        if (value != nullptr) {
            *(CFTypeRef *)value = nullptr;
        }
        return true;
    }
    data[size] = '\0';
    char *cursor = data;
    strsep(&cursor, ";");
    const char *stamp = strsep(&cursor, ";");
    const char *agent = strsep(&cursor, ";");
    const char *event = strsep(&cursor, ";");
    CFMutableDictionaryRef properties =
        CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (stamp != nullptr && *stamp != '\0') {
        CFAbsoluteTime absolute = (CFAbsoluteTime)strtoul(stamp, nullptr, 16) - kCFAbsoluteTimeIntervalSince1970;
        CFDateRef date = CFDateCreate(nullptr, absolute);
        CFDictionarySetValue(properties, CFSTR("LSQuarantineTimeStamp"), date);
        CFRelease(date);
    }
    if (agent != nullptr && *agent != '\0') {
        CFStringRef string = CFStringCreateWithCString(nullptr, agent, kCFStringEncodingUTF8);
        if (string != nullptr) {
            CFDictionarySetValue(properties, CFSTR("LSQuarantineAgentName"), string);
            CFRelease(string);
        }
    }
    if (event != nullptr && *event != '\0') {
        CFStringRef string = CFStringCreateWithCString(nullptr, event, kCFStringEncodingUTF8);
        if (string != nullptr) {
            CFDictionarySetValue(properties, CFSTR("LSQuarantineEventIdentifier"), string);
            CFRelease(string);
        }
    }
    if (value != nullptr) {
        *(CFTypeRef *)value = properties;
    } else {
        CFRelease(properties);
    }
    return true;
}
