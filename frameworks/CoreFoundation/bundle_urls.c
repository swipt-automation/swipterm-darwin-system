#include "corefoundation.h"

#define CREATE_BUNDLE(name)                                                                                            \
    EXPORT CFBundleRef name(CFAllocatorRef allocator, CFURLRef url) {                                                  \
        CFURLRef target = file_target(url, true, nullptr);                                                             \
        if (target == nullptr) {                                                                                       \
            return nullptr;                                                                                            \
        }                                                                                                              \
        CFBundleRef bundle = HOST(name)(allocator, target);                                                            \
        CFRelease(target);                                                                                             \
        return bundle;                                                                                                 \
    }

CREATE_BUNDLE(CFBundleCreate)
CREATE_BUNDLE(CFPlugInCreate)
CREATE_BUNDLE(_CFBundleCreateUnique)
CREATE_BUNDLE(_CFBundleCreateIfLooksLikeBundle)
CREATE_BUNDLE(_CFBundleCreateIfMightBeBundle)
CREATE_BUNDLE(_CFBundleCreateWithExecutableURLIfLooksLikeBundle)

EXPORT CFBundleRef _CFBundleCreateUniqueWithOptions(CFAllocatorRef allocator, CFURLRef url, CFTypeRef info,
                                                    CFOptionFlags options) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFBundleRef bundle = HOST(_CFBundleCreateUniqueWithOptions)(allocator, target, info, options);
    CFRelease(target);
    return bundle;
}

EXPORT CFBundleRef _CFBundleGetExistingBundleWithBundleURL(CFURLRef url) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFBundleRef bundle = HOST(_CFBundleGetExistingBundleWithBundleURL)(target);
    CFRelease(target);
    return bundle;
}

EXPORT CFArrayRef CFBundleCreateBundlesFromDirectory(CFAllocatorRef allocator, CFURLRef directory, CFStringRef type) {
    CFURLRef target = file_target(directory, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFArrayRef bundles = HOST(CFBundleCreateBundlesFromDirectory)(allocator, target, type);
    CFRelease(target);
    return bundles;
}

#define BUNDLE_URL(name)                                                                                               \
    EXPORT CFURLRef name(CFBundleRef bundle) {                                                                         \
        return guest_result(HOST(name)(bundle));                                                                       \
    }

BUNDLE_URL(CFBundleCopyBundleURL)
BUNDLE_URL(CFBundleCopySupportFilesDirectoryURL)
BUNDLE_URL(CFBundleCopyResourcesDirectoryURL)
BUNDLE_URL(CFBundleCopyPrivateFrameworksURL)
BUNDLE_URL(CFBundleCopySharedFrameworksURL)
BUNDLE_URL(CFBundleCopySharedSupportURL)
BUNDLE_URL(CFBundleCopyBuiltInPlugInsURL)
BUNDLE_URL(_CFBundleCopyInfoPlistURL)
BUNDLE_URL(_CFBundleCopyAppStoreReceiptURL)
BUNDLE_URL(_CFBundleCopyPrivateFrameworksURL)
BUNDLE_URL(_CFBundleCopySharedFrameworksURL)
BUNDLE_URL(_CFBundleCopySharedSupportURL)
BUNDLE_URL(_CFBundleCopyWrappedBundleURL)
BUNDLE_URL(_CFBundleCopyWrapperContainerURL)

#define COPY_FOR_URL(result_type, name)                                                                                \
    EXPORT result_type name(CFURLRef url) {                                                                            \
        CFURLRef target = file_target(url, true, nullptr);                                                             \
        if (target == nullptr) {                                                                                       \
            return nullptr;                                                                                            \
        }                                                                                                              \
        result_type result = HOST(name)(target);                                                                       \
        CFRelease(target);                                                                                             \
        return guest_result(result);                                                                                   \
    }

COPY_FOR_URL(CFDictionaryRef, CFBundleCopyInfoDictionaryInDirectory)
COPY_FOR_URL(CFDictionaryRef, CFBundleCopyInfoDictionaryForURL)
COPY_FOR_URL(CFArrayRef, CFBundleCopyLocalizationsForURL)
COPY_FOR_URL(CFArrayRef, CFBundleCopyExecutableArchitecturesForURL)
COPY_FOR_URL(CFURLRef, _CFBundleCopyExecutableURLInDirectory)
COPY_FOR_URL(CFURLRef, _CFBundleCopyOtherExecutableURLInDirectory)
COPY_FOR_URL(CFURLRef, _CFBundleCopyBundleURLForExecutableURL)
COPY_FOR_URL(CFStringRef, _CFBundleCopyFileTypeForFileURL)

EXPORT CFURLRef _CFBundleCopyFrameworkURLForExecutablePath(CFStringRef path) {
    CFStringRef host = host_string(path, true);
    if (host == nullptr) {
        return nullptr;
    }
    CFURLRef url = HOST(_CFBundleCopyFrameworkURLForExecutablePath)(host);
    CFRelease(host);
    return guest_result(url);
}

EXPORT Boolean CFBundleGetPackageInfoInDirectory(CFURLRef directory, UInt32 *type, UInt32 *creator) {
    CFURLRef target = file_target(directory, true, nullptr);
    if (target == nullptr) {
        return false;
    }
    Boolean ok = HOST(CFBundleGetPackageInfoInDirectory)(target, type, creator);
    CFRelease(target);
    return ok;
}

EXPORT Boolean CFBundleIsExecutableLoadableForURL(CFURLRef url) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return false;
    }
    typeof(&CFBundleIsExecutableLoadableForURL) loadable = HOST(CFBundleIsExecutableLoadableForURL);
    Boolean result = loadable != nullptr && loadable(target);
    CFRelease(target);
    return result;
}

EXPORT CFURLRef CFBundleCopyAuxiliaryExecutableURL(CFBundleRef bundle, CFStringRef name) {
    return guest_result(HOST(CFBundleCopyAuxiliaryExecutableURL)(bundle, name));
}

EXPORT CFURLRef CFBundleCopyResourceURL(CFBundleRef bundle, CFStringRef name, CFStringRef type, CFStringRef directory) {
    return guest_result(HOST(CFBundleCopyResourceURL)(bundle, name, type, directory));
}

EXPORT CFArrayRef CFBundleCopyResourceURLsOfType(CFBundleRef bundle, CFStringRef type, CFStringRef directory) {
    return guest_result(HOST(CFBundleCopyResourceURLsOfType)(bundle, type, directory));
}

EXPORT CFURLRef CFBundleCopyResourceURLInDirectory(CFURLRef url, CFStringRef name, CFStringRef type,
                                                   CFStringRef directory) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFURLRef result = HOST(CFBundleCopyResourceURLInDirectory)(target, name, type, directory);
    CFRelease(target);
    return guest_result(result);
}

EXPORT CFArrayRef CFBundleCopyResourceURLsOfTypeInDirectory(CFURLRef url, CFStringRef type, CFStringRef directory) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CFArrayRef result = HOST(CFBundleCopyResourceURLsOfTypeInDirectory)(target, type, directory);
    CFRelease(target);
    return guest_result(result);
}

EXPORT CFURLRef CFBundleCopyResourceURLForLocalization(CFBundleRef bundle, CFStringRef name, CFStringRef type,
                                                       CFStringRef directory, CFStringRef localization) {
    return guest_result(HOST(CFBundleCopyResourceURLForLocalization)(bundle, name, type, directory, localization));
}

EXPORT CFArrayRef CFBundleCopyResourceURLsOfTypeForLocalization(CFBundleRef bundle, CFStringRef type,
                                                                CFStringRef directory, CFStringRef localization) {
    return guest_result(HOST(CFBundleCopyResourceURLsOfTypeForLocalization)(bundle, type, directory, localization));
}

EXPORT CFURLRef _CFBundleCopyResourceURLForLanguage(CFBundleRef bundle, CFStringRef name, CFStringRef type,
                                                    CFStringRef directory, CFStringRef language) {
    return CFBundleCopyResourceURLForLocalization(bundle, name, type, directory, language);
}

EXPORT CFArrayRef _CFBundleCopyResourceURLsOfTypeForLanguage(CFBundleRef bundle, CFStringRef type,
                                                             CFStringRef directory, CFStringRef language) {
    return CFBundleCopyResourceURLsOfTypeForLocalization(bundle, type, directory, language);
}
