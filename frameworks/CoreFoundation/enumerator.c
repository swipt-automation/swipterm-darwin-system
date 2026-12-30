#include "corefoundation.h"

#include <objc/runtime.h>
#include <stdlib.h>
#include <sys/mount.h>

static const char current_key, volumes_key, properties_key;

EXPORT CFURLEnumeratorRef CFURLEnumeratorCreateForDirectoryURL(CFAllocatorRef allocator, CFURLRef directory,
                                                               CFURLEnumeratorOptions options, CFArrayRef keys) {
    CFURLRef target = file_target(directory, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFURLEnumeratorRef enumerator = HOST(CFURLEnumeratorCreateForDirectoryURL)(allocator, target, options, keys);
    CFRelease(target);
    if (enumerator != nullptr && keys != nullptr) {
        objc_setAssociatedObject((id)enumerator, &properties_key, (id)keys, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return enumerator;
}

EXPORT CFURLEnumeratorRef CFURLEnumeratorCreateForMountedVolumes(CFAllocatorRef allocator,
                                                                 CFURLEnumeratorOptions options, CFArrayRef keys) {
    CFURLEnumeratorRef enumerator = HOST(CFURLEnumeratorCreateForMountedVolumes)(allocator, options, nullptr);
    if (enumerator == nullptr) {
        return nullptr;
    }
    struct statfs *mounts = nullptr;
    int count = getmntinfo_r_np(&mounts, MNT_NOWAIT);
    CFMutableArrayRef volumes = CFArrayCreateMutable(allocator, count, &kCFTypeArrayCallBacks);
    for (int index = count - 1; index >= 0; --index) {
        if ((options & kCFURLEnumeratorSkipInvisibles) && (mounts[index].f_flags & MNT_DONTBROWSE)) {
            continue;
        }
        CFURLRef url = path_url(allocator, mounts[index].f_mntonname, true);
        if (url != nullptr && (options & kCFURLEnumeratorGenerateFileReferenceURLs)) {
            CFURLRef reference = CFURLCreateFileReferenceURL(allocator, url, nullptr);
            CFRelease(url);
            url = reference;
        }
        if (url != nullptr) {
            CFArrayAppendValue(volumes, url);
            CFRelease(url);
        }
    }
    free(mounts);
    objc_setAssociatedObject((id)enumerator, &volumes_key, (id)volumes, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CFRelease(volumes);
    if (keys != nullptr) {
        objc_setAssociatedObject((id)enumerator, &properties_key, (id)keys, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return enumerator;
}

EXPORT CFURLEnumeratorResult CFURLEnumeratorGetNextURL(CFURLEnumeratorRef enumerator, CFURLRef *url,
                                                       CFErrorRef *error) {
    CFMutableArrayRef volumes = (CFMutableArrayRef)objc_getAssociatedObject((id)enumerator, &volumes_key);
    CFURLEnumeratorResult result = kCFURLEnumeratorSuccess;
    CFURLRef next = nullptr;
    if (volumes != nullptr) {
        CFIndex count = CFArrayGetCount(volumes);
        if (count == 0) {
            return kCFURLEnumeratorEnd;
        }
        next = CFRetain(CFArrayGetValueAtIndex(volumes, count - 1));
        CFArrayRemoveValueAtIndex(volumes, count - 1);
    } else {
        CFURLRef host = nullptr;
        CFErrorRef failure = nullptr;
        result = HOST(CFURLEnumeratorGetNextURL)(enumerator, &host, error ? &failure : nullptr);
        if (failure != nullptr) {
            *error = (CFErrorRef)guest_result(failure);
        }
        if (host == nullptr) {
            return result;
        }
        next = guest_result(CFRetain(host));
    }
    CFArrayRef keys = (CFArrayRef)objc_getAssociatedObject((id)enumerator, &properties_key);
    if (keys != nullptr && CFArrayGetCount(keys) != 0) {
        _CFURLCacheResourcePropertiesForKeys(next, keys, nullptr);
    }
    objc_setAssociatedObject((id)enumerator, &current_key, (id)next, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (url != nullptr) {
        *url = next;
    }
    CFRelease(next);
    return result;
}
