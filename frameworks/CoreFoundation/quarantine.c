#include "corefoundation.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/xattr.h>

EXPORT const CFStringRef kCFURLQuarantinePropertiesKey = CFSTR("NSURLQuarantinePropertiesKey");
EXPORT const CFStringRef NSURLQuarantinePropertiesKey = CFSTR("NSURLQuarantinePropertiesKey");

static const char quarantine_attribute[] = "com.apple.quarantine";

static Boolean quarantine_fail(CFErrorRef *error, int code) {
    if (error != nullptr) {
        *error = CFErrorCreate(nullptr, kCFErrorDomainPOSIX, code, nullptr);
    }
    return false;
}

Boolean set_quarantine(CFURLRef url, CFTypeRef value, CFErrorRef *error) {
    char path[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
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

Boolean copy_quarantine(CFURLRef url, CFTypeRef *value, CFErrorRef *error) {
    char path[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
        return quarantine_fail(error, EINVAL);
    }
    char data[1024];
    ssize_t size = getxattr(path, quarantine_attribute, data, sizeof(data) - 1, 0, 0);
    if (size < 0 && errno != ENOATTR) {
        return quarantine_fail(error, errno);
    }
    if (size <= 0) {
        if (value != nullptr) {
            *value = nullptr;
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
        *value = properties;
    } else {
        CFRelease(properties);
    }
    return true;
}
