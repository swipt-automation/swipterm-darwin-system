#include <IOKit/kext/KextManager.h>
#include <libkern/OSKextLib.h>
#include <unistd.h>
#include "iokit.h"

// A container shares the kernel of the device: it has no kernel extensions of its own and cannot load any.

static CFDictionaryRef loaded(void) {
    return CFDictionaryCreate(nullptr, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}

SWIPTERM_EXPORT CFDictionaryRef KextManagerCopyLoadedKextInfo(CFArrayRef identifiers, CFArrayRef keys) {
    (void)identifiers;
    (void)keys;
    return loaded();
}

SWIPTERM_EXPORT CFDictionaryRef OSKextCopyLoadedKextInfo(CFArrayRef identifiers, CFArrayRef keys) {
    (void)identifiers;
    (void)keys;
    return loaded();
}

SWIPTERM_EXPORT CFURLRef KextManagerCreateURLForBundleIdentifier(CFAllocatorRef allocator, CFStringRef identifier) {
    (void)allocator;
    (void)identifier;
    return nullptr;
}

SWIPTERM_EXPORT OSReturn KextManagerLoadKextWithIdentifier(CFStringRef identifier, CFArrayRef folders) {
    (void)folders;
    if (identifier == nullptr) {
        return kOSKextReturnInvalidArgument;
    }
    return geteuid() == 0 ? kOSKextReturnNotFound : kOSKextReturnNotPrivileged;
}

SWIPTERM_EXPORT OSReturn KextManagerLoadKextWithURL(CFURLRef url, CFArrayRef dependencies) {
    (void)dependencies;
    if (url == nullptr) {
        return kOSKextReturnInvalidArgument;
    }
    if (geteuid() != 0) {
        return kOSKextReturnNotPrivileged;
    }
    char path[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path)) || access(path, F_OK) != 0) {
        return kOSKextReturnNotFound;
    }
    return kOSKextReturnNotLoadable;
}

SWIPTERM_EXPORT OSReturn KextManagerUnloadKextWithIdentifier(CFStringRef identifier) {
    if (identifier == nullptr) {
        return kOSKextReturnInvalidArgument;
    }
    return geteuid() == 0 ? kOSKextReturnNotFound : kOSKextReturnNotPrivileged;
}
