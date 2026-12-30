#import "corefoundation.h"

#import <Foundation/NSURL.h>
#include <fcntl.h>
#include <libgen.h>
#include <sys/mount.h>
#include <unistd.h>

Class url_class(void) {
    static dispatch_once_t once;
    dispatch_once(
        &once, ^{ dlopen("@host/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", RTLD_LAZY); });
    return objc_lookUpClass("NSURL");
}

void return_url_error(CFErrorRef *error, CFErrorRef failure) {
    if (error != nullptr && failure != nullptr) {
        *error = (CFErrorRef)guest_result(CFRetain(failure));
    }
}

EXPORT Boolean CFURLResourceIsReachable(CFURLRef url, CFErrorRef *error) {
    if (!file_url(url)) {
        return HOST(CFURLResourceIsReachable)(url, error);
    }
    CFURLRef target = file_target(url, false, error);
    if (target == nullptr) {
        return false;
    }
    @autoreleasepool {
        SEL selector = @selector(checkResourceIsReachableAndReturnError:);
        IMP method = swipterm_objc_original(url_class(), selector);
        CFErrorRef failure = nullptr;
        BOOL ok = ((BOOL (*)(CFURLRef, SEL, CFErrorRef *))method)(target, selector, error ? &failure : nullptr);
        return_url_error(error, failure);
        CFRelease(target);
        return ok;
    }
}

static CFTypeRef resource_value(CFURLRef url, CFStringRef key, CFTypeRef value) {
    if (value == nullptr) {
        return nullptr;
    }
    char path[PATH_MAX];
    if (CFEqual(key, kCFURLPathKey) || CFEqual(key, kCFURLCanonicalPathKey) ||
        CFEqual(key, kCFURLParentDirectoryURLKey)) {
        if (CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
            char buffer[PATH_MAX];
            if (CFEqual(key, kCFURLPathKey)) {
                return CFStringCreateWithFileSystemRepresentation(nullptr, path);
            }
            if (CFEqual(key, kCFURLCanonicalPathKey) && realpath(path, buffer) != nullptr) {
                return CFStringCreateWithFileSystemRepresentation(nullptr, buffer);
            }
            if (CFEqual(key, kCFURLParentDirectoryURLKey) && dirname_r(path, buffer) != nullptr) {
                return path_url(nullptr, buffer, true);
            }
        }
    } else if (CFEqual(key, kCFURLVolumeURLKey) || CFEqual(key, kCFURLVolumeIsReadOnlyKey)) {
        if (CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
            int fd = open(path, O_EVTONLY | O_SYMLINK | O_CLOEXEC);
            if (fd >= 0) {
                struct statfs info;
                bool found = fstatfs(fd, &info) == 0;
                close(fd);
                if (found && CFEqual(key, kCFURLVolumeIsReadOnlyKey)) {
                    return CFRetain((info.f_flags & MNT_RDONLY) != 0 ? kCFBooleanTrue : kCFBooleanFalse);
                }
                if (found && info.f_mntonname[0] != '\0') {
                    return path_url(nullptr, info.f_mntonname, true);
                }
            }
        }
    }
    return guest_result(CFRetain(value));
}

extern Boolean _CFURLCopyResourcePropertyForKeyFromCache(CFURLRef url, CFStringRef key, void *value);

static CFTypeRef cached_property(CFURLRef url, CFStringRef key) {
    CFTypeRef cached = nullptr;
    typeof(&_CFURLCopyResourcePropertyForKeyFromCache) copy = HOST(_CFURLCopyResourcePropertyForKeyFromCache);
    if (copy != nullptr) {
        copy(url, key, &cached);
    }
    return cached;
}

EXPORT Boolean CFURLCopyResourcePropertyForKey(CFURLRef url, CFStringRef key, void *value, CFErrorRef *error) {
    if (!file_url(url) || key == nullptr) {
        return HOST(CFURLCopyResourcePropertyForKey)(url, key, value, error);
    }
    if (CFEqual(key, kCFURLQuarantinePropertiesKey)) {
        return copy_quarantine(url, value, error);
    }
    CFTypeRef result = cached_property(url, key);
    if (result == nullptr) {
        CFURLRef target = file_target(url, false, error);
        if (target == nullptr) {
            return false;
        }
        @autoreleasepool {
            SEL selector = @selector(getResourceValue:forKey:error:);
            IMP method = swipterm_objc_original(url_class(), selector);
            CFTypeRef host = nullptr;
            CFErrorRef failure = nullptr;
            BOOL ok = ((BOOL (*)(CFURLRef, SEL, CFTypeRef *, CFStringRef, CFErrorRef *))method)(
                target, selector, &host, key, error ? &failure : nullptr);
            if (ok) {
                result = resource_value(url, key, host);
                if (result != nullptr) {
                    CFURLSetTemporaryResourcePropertyForKey(url, key, result);
                }
            } else {
                return_url_error(error, failure);
            }
            CFRelease(target);
            if (!ok) {
                return false;
            }
        }
    }
    if (value != nullptr) {
        *(CFTypeRef *)value = result;
    } else if (result != nullptr) {
        CFRelease(result);
    }
    return true;
}

EXPORT CFDictionaryRef CFURLCopyResourcePropertiesForKeys(CFURLRef url, CFArrayRef keys, CFErrorRef *error) {
    if (!file_url(url) || keys == nullptr) {
        return HOST(CFURLCopyResourcePropertiesForKeys)(url, keys, error);
    }
    CFMutableDictionaryRef result =
        CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableArrayRef missing = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (CFIndex i = 0, count = CFArrayGetCount(keys); i < count; ++i) {
        CFStringRef key = CFArrayGetValueAtIndex(keys, i);
        CFTypeRef value = nullptr;
        if (CFEqual(key, kCFURLQuarantinePropertiesKey)) {
            if (!copy_quarantine(url, &value, error)) {
                CFRelease(missing);
                CFRelease(result);
                return nullptr;
            }
        } else {
            value = cached_property(url, key);
            if (value == nullptr) {
                CFArrayAppendValue(missing, key);
            }
        }
        if (value != nullptr) {
            CFDictionarySetValue(result, key, value);
            CFRelease(value);
        }
    }
    if (CFArrayGetCount(missing) != 0) {
        CFURLRef target = file_target(url, false, error);
        if (target == nullptr) {
            CFRelease(missing);
            CFRelease(result);
            return nullptr;
        }
        @autoreleasepool {
            SEL selector = @selector(resourceValuesForKeys:error:);
            IMP method = swipterm_objc_original(url_class(), selector);
            CFErrorRef failure = nullptr;
            CFDictionaryRef host = ((CFDictionaryRef (*)(CFURLRef, SEL, CFArrayRef, CFErrorRef *))method)(
                target, selector, missing, error ? &failure : nullptr);
            if (host != nullptr) {
                for (CFIndex i = 0, count = CFArrayGetCount(missing); i < count; ++i) {
                    CFStringRef key = CFArrayGetValueAtIndex(missing, i);
                    CFTypeRef value = resource_value(url, key, CFDictionaryGetValue(host, key));
                    if (value != nullptr) {
                        CFDictionarySetValue(result, key, value);
                        CFURLSetTemporaryResourcePropertyForKey(url, key, value);
                        CFRelease(value);
                    }
                }
            } else {
                return_url_error(error, failure);
                CFRelease(result);
                result = nullptr;
            }
            CFRelease(target);
        }
    }
    CFRelease(missing);
    return result;
}

EXPORT Boolean CFURLSetResourcePropertyForKey(CFURLRef url, CFStringRef key, CFTypeRef value, CFErrorRef *error) {
    if (!file_url(url) || key == nullptr) {
        return HOST(CFURLSetResourcePropertyForKey)(url, key, value, error);
    }
    if (CFEqual(key, kCFURLQuarantinePropertiesKey)) {
        return set_quarantine(url, value, error);
    }
    CFURLRef target = file_target(url, false, error);
    if (target == nullptr) {
        return false;
    }
    @autoreleasepool {
        SEL selector = @selector(setResourceValue:forKey:error:);
        IMP method = swipterm_objc_original(url_class(), selector);
        CFErrorRef failure = nullptr;
        BOOL ok = ((BOOL (*)(CFURLRef, SEL, CFTypeRef, CFStringRef, CFErrorRef *))method)(target, selector, value, key,
                                                                                          error ? &failure : nullptr);
        if (ok) {
            CFURLClearResourcePropertyCacheForKey(url, key);
        }
        return_url_error(error, failure);
        CFRelease(target);
        return ok;
    }
}

static void clear_property(const void *key, const void *value, void *context) {
    (void)value;
    CFURLClearResourcePropertyCacheForKey(context, key);
}

EXPORT Boolean CFURLSetResourcePropertiesForKeys(CFURLRef url, CFDictionaryRef values, CFErrorRef *error) {
    if (!file_url(url)) {
        return HOST(CFURLSetResourcePropertiesForKeys)(url, values, error);
    }
    CFTypeRef quarantine = CFDictionaryGetValue(values, kCFURLQuarantinePropertiesKey);
    if (quarantine != nullptr && !set_quarantine(url, quarantine, error)) {
        return false;
    }
    if (quarantine != nullptr && CFDictionaryGetCount(values) == 1) {
        return true;
    }
    CFURLRef target = file_target(url, false, error);
    if (target == nullptr) {
        return false;
    }
    CFMutableDictionaryRef rest = nullptr;
    if (quarantine != nullptr) {
        rest = CFDictionaryCreateMutableCopy(nullptr, 0, values);
        CFDictionaryRemoveValue(rest, kCFURLQuarantinePropertiesKey);
        values = rest;
    }
    @autoreleasepool {
        SEL selector = @selector(setResourceValues:error:);
        IMP method = swipterm_objc_original(url_class(), selector);
        CFErrorRef failure = nullptr;
        BOOL ok = ((BOOL (*)(CFURLRef, SEL, CFDictionaryRef, CFErrorRef *))method)(target, selector, values,
                                                                                   error ? &failure : nullptr);
        CFDictionaryApplyFunction(values, clear_property, (void *)url);
        return_url_error(error, failure);
        if (rest != nullptr) {
            CFRelease(rest);
        }
        CFRelease(target);
        return ok;
    }
}

EXPORT Boolean _CFURLCacheResourcePropertyForKey(CFURLRef url, CFStringRef key, CFErrorRef *error) {
    return CFURLCopyResourcePropertyForKey(url, key, nullptr, error);
}

EXPORT Boolean _CFURLCacheResourcePropertiesForKeys(CFURLRef url, CFArrayRef keys, CFErrorRef *error) {
    CFDictionaryRef values = CFURLCopyResourcePropertiesForKeys(url, keys, error);
    if (values == nullptr) {
        return false;
    }
    CFRelease(values);
    return true;
}
