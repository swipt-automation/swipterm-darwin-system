#include "corefoundation.h"

#include <errno.h>
#include <objc/runtime.h>

EXPORT void *CFBurstTrieCreateFromFile(CFStringRef path) {
    CFStringRef host = host_string(path, true);
    if (host == nullptr) {
        return nullptr;
    }
    void *trie = HOST(CFBurstTrieCreateFromFile)(host);
    CFRelease(host);
    return trie;
}

EXPORT Boolean CFBurstTrieSerialize(void *trie, CFStringRef path, CFOptionFlags options) {
    CFStringRef host = host_string(path, true);
    if (host == nullptr) {
        return false;
    }
    Boolean result = HOST(CFBurstTrieSerialize)(trie, host, options);
    CFRelease(host);
    return result;
}

static void *creation_begin(CFTypeRef file) {
    char path[PATH_MAX];
    bool known = file != nullptr && (CFGetTypeID(file) == CFURLGetTypeID()
                                         ? CFURLGetFileSystemRepresentation(file, true, (UInt8 *)path, sizeof(path))
                                         : CFStringGetFileSystemRepresentation(file, path, sizeof(path)));
    return known ? swipterm_creation_begin(path) : nullptr;
}

EXPORT Boolean _CFPreferencesWriteDomainDictionaryToPath(CFDictionaryRef values, CFStringRef directory,
                                                         CFStringRef domain) {
    CFStringRef host = host_string(directory, true);
    if (host == nullptr) {
        return false;
    }
    CFStringRef file = CFStringCreateWithFormat(nullptr, nullptr, CFSTR("%@/%@.plist"), host, domain);
    void *creation = creation_begin(file);
    Boolean result = HOST(_CFPreferencesWriteDomainDictionaryToPath)(values, host, domain);
    swipterm_creation_end(creation);
    CFRelease(file);
    CFRelease(host);
    return result;
}

// These operations follow the last link. An absolute link is rooted in the
// guest namespace, so the host cannot dereference it on our behalf.
static CFURLRef file_target(CFURLRef url) {
    CFStringRef scheme = CFURLCopyScheme(url);
    bool file = scheme != nullptr && CFStringCompare(scheme, CFSTR("file"), kCFCompareCaseInsensitive) == 0;
    if (scheme != nullptr) {
        CFRelease(scheme);
    }
    if (!file) {
        return CFRetain(url);
    }
    char path[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
        errno = ENAMETOOLONG;
        return nullptr;
    }
    return host_url(path, CFURLHasDirectoryPath(url));
}

EXPORT CFDataRef CFURLCreateBookmarkDataFromFile(CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    CFURLRef target = file_target(url);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = CFErrorCreate(allocator, kCFErrorDomainPOSIX, errno, nullptr);
        }
        return nullptr;
    }
    CFDataRef data = HOST(CFURLCreateBookmarkDataFromFile)(allocator, target, error);
    CFRelease(target);
    return data;
}

EXPORT CFReadStreamRef CFReadStreamCreateWithFile(CFAllocatorRef allocator, CFURLRef url) {
    CFURLRef target = file_target(url);
    if (target == nullptr) {
        return nullptr;
    }
    CFReadStreamRef stream = HOST(CFReadStreamCreateWithFile)(allocator, target);
    CFRelease(target);
    return stream;
}

EXPORT CFWriteStreamRef CFWriteStreamCreateWithFile(CFAllocatorRef allocator, CFURLRef url) {
    CFURLRef target = file_target(url);
    if (target == nullptr) {
        return nullptr;
    }
    CFWriteStreamRef stream = HOST(CFWriteStreamCreateWithFile)(allocator, target);
    CFStringRef path = CFURLCopyFileSystemPath(target, kCFURLPOSIXPathStyle);
    if (stream != nullptr && path != nullptr) {
        objc_setAssociatedObject((id)stream, sel_registerName(SWIPTERM_STREAM_PATH), (id)path, OBJC_ASSOCIATION_COPY);
    }
    if (path != nullptr) {
        CFRelease(path);
    }
    CFRelease(target);
    return stream;
}

EXPORT Boolean CFWriteStreamOpen(CFWriteStreamRef stream) {
    void *creation =
        creation_begin((CFTypeRef)objc_getAssociatedObject((id)stream, sel_registerName(SWIPTERM_STREAM_PATH)));
    Boolean opened = HOST(CFWriteStreamOpen)(stream);
    swipterm_creation_end(creation);
    return opened;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

EXPORT CFTypeRef CFURLCreatePropertyFromResource(CFAllocatorRef allocator, CFURLRef url, CFStringRef property,
                                                 SInt32 *error) {
    CFURLRef target = file_target(url);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = kCFURLResourceNotFoundError;
        }
        return nullptr;
    }
    CFTypeRef value = HOST(CFURLCreatePropertyFromResource)(allocator, target, property, error);
    CFRelease(target);
    return value;
}

EXPORT Boolean CFURLCreateDataAndPropertiesFromResource(CFAllocatorRef allocator, CFURLRef url, CFDataRef *data,
                                                        CFDictionaryRef *properties, CFArrayRef keys, SInt32 *error) {
    CFURLRef target = file_target(url);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = kCFURLResourceNotFoundError;
        }
        return false;
    }
    Boolean ok = HOST(CFURLCreateDataAndPropertiesFromResource)(allocator, target, data, properties, keys, error);
    CFRelease(target);
    return ok;
}

EXPORT Boolean CFURLWriteDataAndPropertiesToResource(CFURLRef url, CFDataRef data, CFDictionaryRef properties,
                                                     SInt32 *error) {
    CFURLRef target = file_target(url);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = kCFURLResourceNotFoundError;
        }
        return false;
    }
    void *creation = creation_begin(target);
    Boolean ok = HOST(CFURLWriteDataAndPropertiesToResource)(target, data, properties, error);
    swipterm_creation_end(creation);
    CFRelease(target);
    return ok;
}

#pragma clang diagnostic pop
