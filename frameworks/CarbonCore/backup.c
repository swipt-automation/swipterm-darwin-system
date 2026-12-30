#include <CoreServices/CoreServices.h>
#include <errno.h>
#include <string.h>
#include <sys/xattr.h>
#include <unistd.h>

#include "swipterm.h"

// Where Time Machine looks for what to leave out: this attribute on the item, whose value is "com.apple.backupd", or
// a list of paths in its preferences, which only root can change.
#define EXCLUDE_ATTRIBUTE "com.apple.metadata:com_apple_backup_excludeItem"
#define PREFERENCES CFSTR("com.apple.TimeMachine")
#define SKIP_PATHS CFSTR("SkipPaths")

// tmutil(1) shows the POSIX errors as 100000 more than their numbers.
static OSStatus posix_status(int error) {
    return kPOSIXErrorBase + error;
}

static CFArrayRef copy_skip_paths(void) {
    CFPreferencesSynchronize(PREFERENCES, kCFPreferencesAnyUser, kCFPreferencesCurrentHost);
    CFPropertyListRef paths =
        CFPreferencesCopyValue(SKIP_PATHS, PREFERENCES, kCFPreferencesAnyUser, kCFPreferencesCurrentHost);
    if (paths != nullptr && CFGetTypeID(paths) != CFArrayGetTypeID()) {
        CFRelease(paths);
        return nullptr;
    }
    return paths;
}

static OSStatus set_path_excluded(const char *path, bool exclude) {
    if (geteuid() != 0) {
        return writErr;
    }
    CFStringRef name = CFStringCreateWithFileSystemRepresentation(nullptr, path);
    if (name == nullptr) {
        return paramErr;
    }
    CFArrayRef current = copy_skip_paths();
    CFMutableArrayRef paths = current != nullptr ? CFArrayCreateMutableCopy(nullptr, 0, current)
                                                 : CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    CFIndex index = CFArrayGetFirstIndexOfValue(paths, CFRangeMake(0, CFArrayGetCount(paths)), name);
    if (exclude && index == kCFNotFound) {
        CFArrayAppendValue(paths, name);
    } else if (!exclude && index != kCFNotFound) {
        CFArrayRemoveValueAtIndex(paths, index);
    }
    CFPreferencesSetValue(SKIP_PATHS, paths, PREFERENCES, kCFPreferencesAnyUser, kCFPreferencesCurrentHost);
    bool saved = CFPreferencesSynchronize(PREFERENCES, kCFPreferencesAnyUser, kCFPreferencesCurrentHost);
    CFRelease(paths);
    if (current != nullptr) {
        CFRelease(current);
    }
    CFRelease(name);
    return saved ? noErr : writErr;
}

SWIPTERM_EXPORT OSStatus CSBackupSetItemExcluded(CFURLRef item, Boolean exclude, Boolean exclude_by_path) {
    char path[PATH_MAX];
    if (item == nullptr || !CFURLGetFileSystemRepresentation(item, true, (UInt8 *)path, sizeof(path))) {
        return paramErr;
    }
    if (exclude_by_path) {
        return set_path_excluded(path, exclude);
    }
    if (!exclude) {
        return removexattr(path, EXCLUDE_ATTRIBUTE, 0) == 0 || errno == ENOATTR ? noErr : posix_status(errno);
    }
    CFDataRef value =
        CFPropertyListCreateData(nullptr, CFSTR("com.apple.backupd"), kCFPropertyListBinaryFormat_v1_0, 0, nullptr);
    int result =
        setxattr(path, EXCLUDE_ATTRIBUTE, CFDataGetBytePtr(value), (size_t)CFDataGetLength(value), 0, 0) == 0 ? 0 : errno;
    CFRelease(value);
    return result == 0 ? noErr : posix_status(result);
}

// An item is left out together with everything inside of it.
SWIPTERM_EXPORT Boolean CSBackupIsItemExcluded(CFURLRef item, Boolean *exclude_by_path) {
    if (exclude_by_path != nullptr) {
        *exclude_by_path = false;
    }
    char path[PATH_MAX];
    if (item == nullptr || !CFURLGetFileSystemRepresentation(item, true, (UInt8 *)path, sizeof(path))) {
        return false;
    }
    CFArrayRef paths = copy_skip_paths();
    bool excluded = false;
    while (!excluded && path[0] == '/' && path[1] != '\0') {
        if (getxattr(path, EXCLUDE_ATTRIBUTE, nullptr, 0, 0, 0) >= 0) {
            excluded = true;
        } else if (paths != nullptr) {
            CFStringRef name = CFStringCreateWithFileSystemRepresentation(nullptr, path);
            if (name != nullptr) {
                excluded = CFArrayContainsValue(paths, CFRangeMake(0, CFArrayGetCount(paths)), name);
                CFRelease(name);
            }
            if (excluded && exclude_by_path != nullptr) {
                *exclude_by_path = true;
            }
        }
        *strrchr(path, '/') = '\0';
    }
    if (paths != nullptr) {
        CFRelease(paths);
    }
    return excluded;
}
