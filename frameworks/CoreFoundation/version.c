#include "corefoundation.h"

#include <dispatch/dispatch.h>
#include <stdio.h>
#include <sys/sysctl.h>

EXPORT CFStringRef _CFCopySystemVersionDictionaryValue(CFStringRef key);

// Follow CoreFoundation's CFUtilities.c, taking only the localized labels from the host.
static CFDictionaryRef copy_version(void) {
    CFURLRef url = host_url("/System/Library/CoreServices/SystemVersion.plist", false);
    if (url == nullptr) {
        return nullptr;
    }
    CFReadStreamRef stream = HOST(CFReadStreamCreateWithFile)(nullptr, url);
    CFRelease(url);
    if (stream == nullptr) {
        return nullptr;
    }
    CFMutableDictionaryRef plist = nullptr;
    if (CFReadStreamOpen(stream)) {
        plist = (CFMutableDictionaryRef)CFPropertyListCreateWithStream(
            nullptr, stream, 0, kCFPropertyListMutableContainers, nullptr, nullptr);
        CFReadStreamClose(stream);
    }
    CFRelease(stream);
    if (plist == nullptr) {
        return nullptr;
    }
    CFStringRef version = CFDictionaryGetValue(plist, CFSTR("ProductVersion"));
    CFStringRef build = CFDictionaryGetValue(plist, CFSTR("ProductBuildVersion"));
    CFStringRef versionLabel = HOST(_CFCopySystemVersionDictionaryValue)(CFSTR("Version"));
    CFStringRef buildLabel = HOST(_CFCopySystemVersionDictionaryValue)(CFSTR("Build"));
    CFStringRef full =
        CFStringCreateWithFormat(nullptr, nullptr, CFSTR("%@ %@ (%@ %@)"), versionLabel, version, buildLabel, build);
    CFDictionarySetValue(plist, CFSTR("Version"), versionLabel);
    CFDictionarySetValue(plist, CFSTR("Build"), buildLabel);
    CFDictionarySetValue(plist, CFSTR("ShortVersionString"), version);
    CFDictionarySetValue(plist, CFSTR("FullVersionString"), full);
    CFRelease(full);
    CFRelease(buildLabel);
    CFRelease(versionLabel);
    CFDictionaryRef result = CFDictionaryCreateCopy(nullptr, plist);
    CFRelease(plist);
    return result;
}

EXPORT CFDictionaryRef _CFCopySystemVersionDictionary(void) {
    static dispatch_once_t once;
    static CFDictionaryRef dictionary;
    dispatch_once(&once, ^{ dictionary = copy_version(); });
    return dictionary == nullptr ? nullptr : CFRetain(dictionary);
}

// The guest system has a single platform and no separate supplemental release.
EXPORT CFDictionaryRef _CFCopySystemVersionPlatformDictionary(void) {
    return _CFCopySystemVersionDictionary();
}

EXPORT CFDictionaryRef _CFCopySupplementalVersionDictionary(void) {
    return _CFCopySystemVersionDictionary();
}

EXPORT CFStringRef _CFCopySystemVersionDictionaryValue(CFStringRef key) {
    CFDictionaryRef dictionary = _CFCopySystemVersionDictionary();
    if (dictionary == nullptr) {
        return nullptr;
    }
    CFStringRef value = CFDictionaryGetValue(dictionary, key);
    if (value != nullptr) {
        CFRetain(value);
    }
    CFRelease(dictionary);
    return value;
}

EXPORT CFStringRef CFCopySystemVersionString(void) {
    return _CFCopySystemVersionDictionaryValue(CFSTR("FullVersionString"));
}

typedef struct {
    CFIndex major, minor, patch;
} CFOperatingSystemVersion;

EXPORT CFOperatingSystemVersion _CFOperatingSystemVersionGetCurrent(void) {
    static dispatch_once_t once;
    static CFOperatingSystemVersion version = {-1, 0, 0};
    dispatch_once(&once, ^{
        char text[64];
        size_t size = sizeof(text);
        if (sysctlbyname("kern.osproductversion", text, &size, nullptr, 0) == 0) {
            sscanf(text, "%ld.%ld.%ld", &version.major, &version.minor, &version.patch);
        }
    });
    return version;
}

EXPORT Boolean _CFOperatingSystemVersionIsAtLeastVersion(CFOperatingSystemVersion requested) {
    CFOperatingSystemVersion current = _CFOperatingSystemVersionGetCurrent();
    if (current.major != requested.major) {
        return current.major > requested.major;
    }
    if (current.minor != requested.minor) {
        return current.minor > requested.minor;
    }
    return current.patch >= requested.patch;
}
