#include "corefoundation.h"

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
    void *creation = creation_begin(host);
    Boolean result = HOST(CFBurstTrieSerialize)(trie, host, options);
    swipterm_creation_end(creation);
    CFRelease(host);
    return result;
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

EXPORT CFReadStreamRef CFReadStreamCreateWithFile(CFAllocatorRef allocator, CFURLRef url) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFReadStreamRef stream = HOST(CFReadStreamCreateWithFile)(allocator, target);
    CFRelease(target);
    return stream;
}

EXPORT CFWriteStreamRef CFWriteStreamCreateWithFile(CFAllocatorRef allocator, CFURLRef url) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFWriteStreamRef stream = HOST(CFWriteStreamCreateWithFile)(allocator, target);
    CFStringRef path = HOST(CFURLCopyFileSystemPath)(target, kCFURLPOSIXPathStyle);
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

EXPORT CFErrorRef CFReadStreamCopyError(CFReadStreamRef stream) {
    return (CFErrorRef)guest_result(HOST(CFReadStreamCopyError)(stream));
}

EXPORT CFErrorRef CFWriteStreamCopyError(CFWriteStreamRef stream) {
    return (CFErrorRef)guest_result(HOST(CFWriteStreamCopyError)(stream));
}

EXPORT CFTypeRef CFReadStreamCopyProperty(CFReadStreamRef stream, CFStreamPropertyKey key) {
    return guest_result(HOST(CFReadStreamCopyProperty)(stream, key));
}

EXPORT CFTypeRef CFWriteStreamCopyProperty(CFWriteStreamRef stream, CFStreamPropertyKey key) {
    return guest_result(HOST(CFWriteStreamCopyProperty)(stream, key));
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

EXPORT CFTypeRef CFURLCreatePropertyFromResource(CFAllocatorRef allocator, CFURLRef url, CFStringRef property,
                                                 SInt32 *error) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = kCFURLResourceNotFoundError;
        }
        return nullptr;
    }
    CFTypeRef value = HOST(CFURLCreatePropertyFromResource)(allocator, target, property, error);
    CFRelease(target);
    return guest_result(value);
}

EXPORT Boolean CFURLCreateDataAndPropertiesFromResource(CFAllocatorRef allocator, CFURLRef url, CFDataRef *data,
                                                        CFDictionaryRef *properties, CFArrayRef keys, SInt32 *error) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = kCFURLResourceNotFoundError;
        }
        return false;
    }
    CFDictionaryRef values = nullptr;
    Boolean ok = HOST(CFURLCreateDataAndPropertiesFromResource)(allocator, target, data, properties ? &values : nullptr,
                                                                keys, error);
    if (properties != nullptr) {
        *properties = guest_result(values);
    }
    CFRelease(target);
    return ok;
}

EXPORT Boolean CFURLWriteDataAndPropertiesToResource(CFURLRef url, CFDataRef data, CFDictionaryRef properties,
                                                     SInt32 *error) {
    CFURLRef target = file_target(url, true, nullptr);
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

EXPORT Boolean CFURLDestroyResource(CFURLRef url, SInt32 *error) {
    CFURLRef target = file_target(url, false, nullptr);
    if (target == nullptr) {
        if (error != nullptr) {
            *error = kCFURLResourceNotFoundError;
        }
        return false;
    }
    Boolean ok = HOST(CFURLDestroyResource)(target, error);
    CFRelease(target);
    return ok;
}

#pragma clang diagnostic pop
