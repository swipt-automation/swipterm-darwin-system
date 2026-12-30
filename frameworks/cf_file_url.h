#pragma once

#include "swipterm.h"
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <string.h>

static inline bool file_url(CFURLRef url) {
    if (url == nullptr) {
        return false;
    }
    CFStringRef scheme = CFURLCopyScheme(url);
    if (scheme == nullptr) {
        return false;
    }
    bool file = CFStringCompare(scheme, CFSTR("file"), kCFCompareCaseInsensitive) == 0;
    CFRelease(scheme);
    return file;
}

static inline CF_RETURNS_RETAINED CFURLRef file_target(CFURLRef url, bool follow, CFErrorRef *error) {
    if (!file_url(url)) {
        return url == nullptr ? nullptr : CFRetain(url);
    }
    char path[PATH_MAX], host[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
        errno = ENAMETOOLONG;
    } else if (swipterm_path_to_host(path, host, follow)) {
        return strcmp(path, host) == 0
                   ? CFRetain(url)
                   : CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8 *)host, (CFIndex)strlen(host),
                                                             CFURLHasDirectoryPath(url));
    }
    if (error != nullptr) {
        *error = CFErrorCreate(nullptr, kCFErrorDomainPOSIX, errno, nullptr);
    }
    return nullptr;
}

static inline void *creation_begin(CFTypeRef file) {
    char path[PATH_MAX];
    bool known = file != nullptr && (CFGetTypeID(file) == CFURLGetTypeID()
                                         ? CFURLGetFileSystemRepresentation(file, true, (UInt8 *)path, sizeof(path))
                                         : CFStringGetFileSystemRepresentation(file, path, sizeof(path)));
    return known ? swipterm_creation_begin(path) : nullptr;
}
