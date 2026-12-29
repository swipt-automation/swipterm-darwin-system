// File URLs that guests make hold host paths, which the host's CoreFoundation and Foundation read and write files by;
// guests read guest paths back from them.
#include "corefoundation.h"
#include "url_append.h"

#include <stdlib.h>
#include <string.h>

// Paths relative to a base URL stay relative to it; other paths name files of the process.
static CFStringRef host_path_string(CFStringRef path, CFURLPathStyle style, bool based) {
    if (style != kCFURLPOSIXPathStyle || path == nullptr ||
        (based && (CFStringGetLength(path) == 0 || CFStringGetCharacterAtIndex(path, 0) != '/'))) {
        return path == nullptr ? nullptr : CFRetain(path);
    }
    return host_string(path, false);
}

EXPORT CFURLRef CFURLCreateWithFileSystemPath(CFAllocatorRef allocator, CFStringRef path, CFURLPathStyle style,
                                              Boolean directory) {
    CFStringRef host = host_path_string(path, style, false);
    if (host == nullptr) {
        return nullptr;
    }
    CFURLRef url = HOST(CFURLCreateWithFileSystemPath)(allocator, host, style, directory);
    CFRelease(host);
    return url;
}

EXPORT CFURLRef CFURLCreateWithFileSystemPathRelativeToBase(CFAllocatorRef allocator, CFStringRef path,
                                                            CFURLPathStyle style, Boolean directory, CFURLRef base) {
    CFStringRef host = host_path_string(path, style, base != nullptr);
    if (host == nullptr) {
        return nullptr;
    }
    CFURLRef url = HOST(CFURLCreateWithFileSystemPathRelativeToBase)(allocator, host, style, directory, base);
    CFRelease(host);
    return url;
}

static const UInt8 *host_representation(const UInt8 *buffer, CFIndex length, bool based, char host[PATH_MAX],
                                        CFIndex *host_length) {
    *host_length = length;
    if (buffer == nullptr || length <= 0 || (based && buffer[0] != '/')) {
        return buffer;
    }
    if (length >= PATH_MAX) {
        return nullptr;
    }
    char path[PATH_MAX];
    memcpy(path, buffer, (size_t)length);
    path[length] = '\0';
    if (!swipterm_path_to_host(path, host, false)) {
        return nullptr;
    }
    *host_length = (CFIndex)strlen(host);
    return (const UInt8 *)host;
}

EXPORT CFURLRef CFURLCreateFromFileSystemRepresentation(CFAllocatorRef allocator, const UInt8 *buffer, CFIndex length,
                                                        Boolean directory) {
    char host[PATH_MAX];
    CFIndex host_length;
    const UInt8 *translated = host_representation(buffer, length, false, host, &host_length);
    if (translated == nullptr) {
        return nullptr;
    }
    return HOST(CFURLCreateFromFileSystemRepresentation)(allocator, translated, host_length, directory);
}

EXPORT CFURLRef CFURLCreateFromFileSystemRepresentationRelativeToBase(CFAllocatorRef allocator, const UInt8 *buffer,
                                                                      CFIndex length, Boolean directory,
                                                                      CFURLRef base) {
    char host[PATH_MAX];
    CFIndex host_length;
    const UInt8 *translated = host_representation(buffer, length, base != nullptr, host, &host_length);
    if (translated == nullptr) {
        return nullptr;
    }
    return HOST(CFURLCreateFromFileSystemRepresentationRelativeToBase)(allocator, translated, host_length, directory,
                                                                       base);
}

EXPORT CFStringRef CFURLCopyFileSystemPath(CFURLRef url, CFURLPathStyle style) {
    CFStringRef host = HOST(CFURLCopyFileSystemPath)(url, style);
    if (host == nullptr || style != kCFURLPOSIXPathStyle) {
        return host;
    }
    CFStringRef guest = guest_string(host);
    CFRelease(host);
    return guest;
}

EXPORT Boolean CFURLGetFileSystemRepresentation(CFURLRef url, Boolean resolve, UInt8 *buffer, CFIndex length) {
    char host[PATH_MAX], guest[PATH_MAX];
    if (!HOST(CFURLGetFileSystemRepresentation)(url, resolve, (UInt8 *)host, sizeof(host))) {
        return false;
    }
    if (host[0] == '/') {
        swipterm_path_to_guest(host, guest);
    } else {
        strlcpy(guest, host, sizeof(guest));
    }
    return length > 0 && strlcpy((char *)buffer, guest, (size_t)length) < (size_t)length;
}

static bool file_url(CFURLRef url) {
    CFStringRef scheme = CFURLCopyScheme(url);
    bool file = scheme != nullptr && CFStringCompare(scheme, CFSTR("file"), kCFCompareCaseInsensitive) == 0;
    if (scheme != nullptr) {
        CFRelease(scheme);
    }
    return file;
}

static CFURLRef url_with_path(CFAllocatorRef allocator, CFURLRef url, const char *host) {
    // The bytes of the URL with those of the host path's URL in place of its path.
    CFURLRef host_url = HOST(CFURLCreateFromFileSystemRepresentation)(
        nullptr, (const UInt8 *)host, (CFIndex)strlen(host), CFURLHasDirectoryPath(url));
    if (host_url == nullptr) {
        return nullptr;
    }
    CFIndex size = CFURLGetBytes(url, nullptr, 0), host_size = CFURLGetBytes(host_url, nullptr, 0);
    UInt8 *bytes = malloc((size_t)(size + host_size));
    UInt8 *host_bytes = bytes + size;
    CFURLGetBytes(url, bytes, size);
    CFURLGetBytes(host_url, host_bytes, host_size);
    CFRange range = CFURLGetByteRangeForComponent(url, kCFURLComponentPath, nullptr);
    CFRange host_range = CFURLGetByteRangeForComponent(host_url, kCFURLComponentPath, nullptr);
    CFURLRef translated = nullptr;
    if (range.location != kCFNotFound && host_range.location != kCFNotFound) {
        UInt8 *joined = malloc((size_t)(size - range.length + host_range.length));
        memcpy(joined, bytes, (size_t)range.location);
        memcpy(joined + range.location, host_bytes + host_range.location, (size_t)host_range.length);
        memcpy(joined + range.location + host_range.length, bytes + range.location + range.length,
               (size_t)(size - range.location - range.length));
        translated = CFURLCreateWithBytes(allocator, joined, size - range.length + host_range.length,
                                          kCFStringEncodingUTF8, nullptr);
        free(joined);
    }
    free(bytes);
    CFRelease(host_url);
    return translated;
}

EXPORT CFURLRef CFURLCreateCopyAppendingPathComponent(CFAllocatorRef allocator, CFURLRef base, CFStringRef part,
                                                      Boolean directory) {
    CFURLRef result = HOST(CFURLCreateCopyAppendingPathComponent)(allocator, base, part, directory);
    if (result == nullptr || !file_url(result)) {
        return result;
    }
    char child[PATH_MAX], parent[PATH_MAX], guest[PATH_MAX], mapped[PATH_MAX];
    if (!HOST(CFURLGetFileSystemRepresentation)(result, true, (UInt8 *)child, sizeof(child)) ||
        !hidden_path(child, guest) ||
        !HOST(CFURLGetFileSystemRepresentation)(base, true, (UInt8 *)parent, sizeof(parent)) ||
        !appended_path(parent, child, guest, mapped)) {
        return result;
    }
    CFURLRef translated = url_with_path(allocator, result, mapped);
    CFRelease(result);
    return translated;
}

// A file URL that a guest writes as a string names a guest path, which becomes the host path in its place.
EXPORT CFURLRef CFURLCreateWithString(CFAllocatorRef allocator, CFStringRef string, CFURLRef base) {
    CFURLRef url = HOST(CFURLCreateWithString)(allocator, string, base);
    // A URL relative to a base has the path of the base, a host path, before its own.
    if (url == nullptr || CFURLGetBaseURL(url) != nullptr) {
        return url;
    }
    if (!file_url(url)) {
        return url;
    }
    char path[PATH_MAX], host[PATH_MAX];
    if (!HOST(CFURLGetFileSystemRepresentation)(url, false, (UInt8 *)path, sizeof(path)) ||
        !swipterm_path_to_host(path, host, false)) {
        CFRelease(url);
        return nullptr;
    }
    if (strcmp(path, host) == 0) {
        return url;
    }
    CFURLRef translated = url_with_path(allocator, url, host);
    CFRelease(url);
    return translated;
}
