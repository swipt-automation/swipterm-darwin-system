#import "corefoundation.h"

#import <Foundation/NSURL.h>

EXPORT CFDataRef CFURLCreateBookmarkData(CFAllocatorRef allocator, CFURLRef url, CFURLBookmarkCreationOptions options,
                                         CFArrayRef keys, CFURLRef relative, CFErrorRef *error) {
    CFURLRef target = file_target(url, false, error);
    if (target == nullptr) {
        return nullptr;
    }
    CFURLRef base = file_target(relative, false, error);
    if (relative != nullptr && base == nullptr) {
        CFRelease(target);
        return nullptr;
    }
    @autoreleasepool {
        SEL selector = @selector(bookmarkDataWithOptions:includingResourceValuesForKeys:relativeToURL:error:);
        IMP method = swipterm_objc_original(url_class(), selector);
        CFErrorRef failure = nullptr;
        CFDataRef data =
            ((CFDataRef (*)(CFURLRef, SEL, CFURLBookmarkCreationOptions, CFArrayRef, CFURLRef, CFErrorRef *))method)(
                target, selector, options, keys, base, error ? &failure : nullptr);
        CFDataRef result = data == nullptr ? nullptr : CFDataCreateCopy(allocator, data);
        return_url_error(error, failure);
        if (base != nullptr) {
            CFRelease(base);
        }
        CFRelease(target);
        return result;
    }
}

EXPORT CFURLRef CFURLCreateByResolvingBookmarkData(CFAllocatorRef allocator, CFDataRef data,
                                                   CFURLBookmarkResolutionOptions options, CFURLRef relative,
                                                   CFArrayRef keys, Boolean *stale, CFErrorRef *error) {
    CFURLRef base = file_target(relative, false, error);
    if (relative != nullptr && base == nullptr) {
        return nullptr;
    }
    @autoreleasepool {
        Class cls = url_class();
        SEL selector = @selector(URLByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:);
        IMP method = swipterm_objc_original(object_getClass(cls), selector);
        CFErrorRef failure = nullptr;
        BOOL outdated = NO;
        CFURLRef host = ((CFURLRef (*)(Class, SEL, CFDataRef, CFURLBookmarkResolutionOptions, CFURLRef, BOOL *,
                                       CFErrorRef *))method)(cls, selector, data, options, base,
                                                             stale ? &outdated : nullptr, error ? &failure : nullptr);
        if (stale != nullptr) {
            *stale = outdated;
        }
        return_url_error(error, failure);
        if (base != nullptr) {
            CFRelease(base);
        }
        if (host == nullptr) {
            return nullptr;
        }
        CFURLRef url = guest_result(CFRetain(host));
        if (allocator != nullptr && allocator != CFGetAllocator(url)) {
            CFURLRef copy = CFURLCreateWithString(allocator, CFURLGetString(url), CFURLGetBaseURL(url));
            CFRelease(url);
            url = copy;
        }
        if (url != host && (options & kCFURLBookmarkResolutionWithSecurityScope) != 0) {
            objc_setAssociatedObject((__bridge id)url, @selector(startAccessingSecurityScopedResource),
                                     (__bridge id)host, OBJC_ASSOCIATION_RETAIN);
        }
        if (keys != nullptr && CFArrayGetCount(keys) != 0) {
            _CFURLCacheResourcePropertiesForKeys(url, keys, nullptr);
        }
        return url;
    }
}

EXPORT CFDictionaryRef CFURLCreateResourcePropertiesForKeysFromBookmarkData(CFAllocatorRef allocator, CFArrayRef keys,
                                                                            CFDataRef data) {
    @autoreleasepool {
        Class cls = url_class();
        SEL selector = @selector(resourceValuesForKeys:fromBookmarkData:);
        IMP method = swipterm_objc_original(object_getClass(cls), selector);
        CFDictionaryRef values =
            ((CFDictionaryRef (*)(Class, SEL, CFArrayRef, CFDataRef))method)(cls, selector, keys, data);
        return values == nullptr ? nullptr : guest_result(CFDictionaryCreateCopy(allocator, values));
    }
}

EXPORT CFTypeRef CFURLCreateResourcePropertyForKeyFromBookmarkData(CFAllocatorRef allocator, CFStringRef key,
                                                                   CFDataRef data) {
    const void *requested[] = {key};
    CFArrayRef keys = CFArrayCreate(allocator, requested, 1, &kCFTypeArrayCallBacks);
    CFDictionaryRef values = CFURLCreateResourcePropertiesForKeysFromBookmarkData(allocator, keys, data);
    CFRelease(keys);
    if (values == nullptr) {
        return nullptr;
    }
    CFTypeRef value = CFDictionaryGetValue(values, key);
    if (value != nullptr) {
        CFRetain(value);
    }
    CFRelease(values);
    return value;
}

EXPORT CFDataRef CFURLCreateBookmarkDataFromFile(CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    CFURLRef target = file_target(url, true, error);
    if (target == nullptr) {
        return nullptr;
    }
    @autoreleasepool {
        Class cls = url_class();
        SEL selector = @selector(bookmarkDataWithContentsOfURL:error:);
        IMP method = swipterm_objc_original(object_getClass(cls), selector);
        CFErrorRef failure = nullptr;
        CFDataRef data = ((CFDataRef (*)(Class, SEL, CFURLRef, CFErrorRef *))method)(cls, selector, target,
                                                                                     error ? &failure : nullptr);
        CFDataRef result = data == nullptr ? nullptr : CFDataCreateCopy(allocator, data);
        return_url_error(error, failure);
        CFRelease(target);
        return result;
    }
}

EXPORT Boolean CFURLWriteBookmarkDataToFile(CFDataRef data, CFURLRef url, CFURLBookmarkFileCreationOptions options,
                                            CFErrorRef *error) {
    CFURLRef target = file_target(url, false, error);
    if (target == nullptr) {
        return false;
    }
    @autoreleasepool {
        Class cls = url_class();
        SEL selector = @selector(writeBookmarkData:toURL:options:error:);
        IMP method = swipterm_objc_original(object_getClass(cls), selector);
        CFErrorRef failure = nullptr;
        void *creation = creation_begin(target);
        BOOL ok = ((BOOL (*)(Class, SEL, CFDataRef, CFURLRef, CFURLBookmarkFileCreationOptions, CFErrorRef *))method)(
            cls, selector, data, target, options, error ? &failure : nullptr);
        swipterm_creation_end(creation);
        return_url_error(error, failure);
        CFRelease(target);
        return ok;
    }
}

static CFURLRef scope_target(CFURLRef url) {
    CFURLRef scoped =
        (__bridge CFURLRef)objc_getAssociatedObject((__bridge id)url, @selector(startAccessingSecurityScopedResource));
    return scoped != nullptr ? CFRetain(scoped) : file_target(url, false, nullptr);
}

EXPORT Boolean CFURLStartAccessingSecurityScopedResource(CFURLRef url) {
    CFURLRef target = scope_target(url);
    if (target == nullptr) {
        return false;
    }
    SEL selector = @selector(startAccessingSecurityScopedResource);
    IMP method = swipterm_objc_original(url_class(), selector);
    BOOL ok = ((BOOL (*)(CFURLRef, SEL))method)(target, selector);
    if (ok && target != url) {
        objc_setAssociatedObject((__bridge id)url, selector, (__bridge id)target, OBJC_ASSOCIATION_RETAIN);
    }
    CFRelease(target);
    return ok;
}

EXPORT void CFURLStopAccessingSecurityScopedResource(CFURLRef url) {
    CFURLRef target = scope_target(url);
    if (target != nullptr) {
        SEL selector = @selector(stopAccessingSecurityScopedResource);
        IMP method = swipterm_objc_original(url_class(), selector);
        ((void (*)(CFURLRef, SEL))method)(target, selector);
        CFRelease(target);
    }
}
