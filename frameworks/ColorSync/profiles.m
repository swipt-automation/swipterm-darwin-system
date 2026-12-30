#import <ColorSync/ColorSync.h>
#import "file_url.h"
#include "cf_file_url.h"

#define HOST_FRAMEWORK "Frameworks/ColorSync.framework/Versions/A/ColorSync"
#include "host_framework.h"

static void return_error(CFErrorRef *error, CFErrorRef failure) {
    if (failure != nullptr) {
        *error = (__bridge_retained CFErrorRef)guest_file_error(CFBridgingRelease(failure));
    }
}

SWIPTERM_EXPORT ColorSyncProfileRef ColorSyncProfileCreateWithURL(CFURLRef url, CFErrorRef *error) {
    CFURLRef target = file_target(url, true, error);
    if (target == nullptr) {
        return nullptr;
    }
    CFErrorRef failure = nullptr;
    ColorSyncProfileRef profile = HOST(ColorSyncProfileCreateWithURL)(target, error ? &failure : nullptr);
    CFRelease(target);
    return_error(error, failure);
    return profile;
}

SWIPTERM_EXPORT ColorSyncProfileRef ColorSyncProfileCreateWithURLAndOptions(CFURLRef url, CFDictionaryRef options,
                                                                           CFErrorRef *error) {
    typeof(&ColorSyncProfileCreateWithURLAndOptions) create = HOST(ColorSyncProfileCreateWithURLAndOptions);
    if (create == nullptr) {
        if (options == nullptr) {
            return ColorSyncProfileCreateWithURL(url, error);
        }
        if (error != nullptr) {
            *error = CFErrorCreate(nullptr, kCFErrorDomainPOSIX, ENOTSUP, nullptr);
        }
        return nullptr;
    }
    CFURLRef target = file_target(url, true, error);
    if (target == nullptr) {
        return nullptr;
    }
    CFErrorRef failure = nullptr;
    ColorSyncProfileRef profile = create(target, options, error ? &failure : nullptr);
    CFRelease(target);
    return_error(error, failure);
    return profile;
}

SWIPTERM_EXPORT CFURLRef ColorSyncProfileGetURL(ColorSyncProfileRef profile, CFErrorRef *error) {
    CFErrorRef failure = nullptr;
    CFURLRef url = HOST(ColorSyncProfileGetURL)(profile, error ? &failure : nullptr);
    return_error(error, failure);
    NSURL *host = (__bridge NSURL *)url;
    NSURL *guest = guest_url(host);
    if (guest != host) {
        static const char key;
        objc_setAssociatedObject(host, &key, guest, OBJC_ASSOCIATION_RETAIN);
    }
    return (__bridge CFURLRef)guest;
}
