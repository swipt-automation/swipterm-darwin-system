#include "corefoundation.h"

#include "bundle_path.h"
#include <dispatch/dispatch.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// MARK: - Main bundle

// The guest path of the bundle of the executable `executable`, which is its directory unless it is the
// X.app/Contents/MacOS/X of a bundle.
static bool main_bundle_path(const char *executable, char bundle[PATH_MAX]) {
    strlcpy(bundle, executable, PATH_MAX);
    char *slash = strrchr(bundle, '/');
    if (slash == nullptr) {
        return false;
    }
    *slash = '\0';
    size_t length = strlen(bundle);
    static const char suffix[] = "/Contents/MacOS";
    if (length > sizeof(suffix) - 1 && strcmp(bundle + length - (sizeof(suffix) - 1), suffix) == 0) {
        bundle[length - (sizeof(suffix) - 1)] = '\0';
        return true;
    }
    return false;
}

static bool executable_path(char path[PATH_MAX]) {
    uint32_t size = PATH_MAX;
    return _NSGetExecutablePath(path, &size) == 0;
}

static CFBundleRef create_main_bundle(void) {
    char executable[PATH_MAX], bundle[PATH_MAX];
    if (!executable_path(executable)) {
        return nullptr;
    }
    main_bundle_path(executable, bundle);
    CFURLRef url = host_url(bundle, true);
    if (url == nullptr) {
        return nullptr;
    }
    CFBundleRef created = HOST(CFBundleCreate)(nullptr, url);
    CFRelease(url);
    return created;
}

static CFBundleRef main_bundle(void) {
    static dispatch_once_t once;
    static CFBundleRef main;
    dispatch_once(&once, ^{ main = create_main_bundle(); });
    return main;
}

// The Info.plist of the bundle, or the one the executable embeds when it is no bundle.
static CFDictionaryRef create_main_info(void) {
    char executable[PATH_MAX], bundle[PATH_MAX];
    if (executable_path(executable)) {
        bool is_bundle = main_bundle_path(executable, bundle);
        CFURLRef url = host_url(is_bundle ? bundle : executable, is_bundle);
        if (url != nullptr) {
            CFDictionaryRef info = guest_result(HOST(CFBundleCopyInfoDictionaryForURL)(url));
            CFRelease(url);
            if (info != nullptr) {
                return info;
            }
        }
    }
    return CFDictionaryCreate(nullptr, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}

static CFDictionaryRef main_info(void) {
    static dispatch_once_t once;
    static CFDictionaryRef info;
    dispatch_once(&once, ^{ info = create_main_info(); });
    return info;
}

static bool is_main(CFBundleRef bundle) {
    return bundle != nullptr && bundle == main_bundle();
}

EXPORT CFBundleRef CFBundleGetMainBundle(void) {
    return main_bundle();
}

EXPORT CFBundleRef _CFBundleGetMainBundleIfLooksLikeBundle(void) {
    char executable[PATH_MAX], bundle[PATH_MAX];
    return executable_path(executable) && main_bundle_path(executable, bundle) ? main_bundle() : nullptr;
}

static CFDictionaryRef guest_info(CFDictionaryRef info) {
    if (info == nullptr) {
        return nullptr;
    }
    static const char key;
    CFDictionaryRef guest = (CFDictionaryRef)objc_getAssociatedObject((id)info, &key);
    if (guest == nullptr) {
        guest = guest_result(CFRetain(info));
        if (guest != info) {
            objc_setAssociatedObject((id)info, &key, (id)guest, OBJC_ASSOCIATION_RETAIN);
        }
        CFRelease(guest);
    }
    return guest;
}

EXPORT CFDictionaryRef CFBundleGetInfoDictionary(CFBundleRef bundle) {
    return is_main(bundle) ? main_info() : guest_info(HOST(CFBundleGetInfoDictionary)(bundle));
}

EXPORT CFDictionaryRef CFBundleGetLocalInfoDictionary(CFBundleRef bundle) {
    return is_main(bundle) ? main_info() : guest_info(HOST(CFBundleGetLocalInfoDictionary)(bundle));
}

EXPORT CFTypeRef CFBundleGetValueForInfoDictionaryKey(CFBundleRef bundle, CFStringRef key) {
    if (is_main(bundle)) {
        return CFDictionaryGetValue(main_info(), key);
    }
    CFTypeRef value = HOST(CFBundleGetValueForInfoDictionaryKey)(bundle, key);
    return value == nullptr ? nullptr : CFAutorelease(guest_result(CFRetain(value)));
}

EXPORT CFStringRef CFBundleGetIdentifier(CFBundleRef bundle) {
    if (!is_main(bundle)) {
        return HOST(CFBundleGetIdentifier)(bundle);
    }
    CFTypeRef identifier = CFDictionaryGetValue(main_info(), kCFBundleIdentifierKey);
    return identifier != nullptr && CFGetTypeID(identifier) == CFStringGetTypeID() ? identifier : nullptr;
}

// On macOS the executable name defaults to the bundle name without its last extension.
// The old key is used only when the current key is absent.
static CFStringRef executable_name(CFBundleRef bundle, CFURLRef url) {
    CFDictionaryRef info = HOST(CFBundleGetInfoDictionary)(bundle);
    CFStringRef name = CFDictionaryGetValue(info, kCFBundleExecutableKey);
    if (name == nullptr) {
        name = CFDictionaryGetValue(info, CFSTR("NSExecutable"));
    }
    if (name != nullptr && CFGetTypeID(name) == CFStringGetTypeID() && CFStringGetLength(name) > 0) {
        return CFRetain(name);
    }
    CFURLRef stem = CFURLCreateCopyDeletingPathExtension(nullptr, url);
    if (stem == nullptr) {
        return nullptr;
    }
    name = CFURLCopyLastPathComponent(stem);
    CFRelease(stem);
    return name;
}

// The host's auxiliary lookup follows absolute symlinks in the host filesystem. Check existence
// in the guest, keeping the URL of the link just as CFBundle does on macOS.
static CFURLRef executable_in(CFURLRef directory, CFStringRef name) {
    CFURLRef url = CFURLCreateCopyAppendingPathComponent(nullptr, directory, name, false);
    char host[PATH_MAX], path[PATH_MAX];
    if (url != nullptr && (!CFURLGetFileSystemRepresentation(url, true, (UInt8 *)host, sizeof(host)) ||
                           !swipterm_path_to_guest(host, path) || access(path, F_OK) != 0)) {
        CFRelease(url);
        return nullptr;
    }
    return url;
}

static CFURLRef parent_directory(CFURLRef url) {
    CFURLRef parent = CFURLCreateCopyDeletingLastPathComponent(nullptr, url);
    CFRelease(url);
    return parent;
}

static bool directory_named(CFURLRef url, CFStringRef name) {
    CFStringRef component = CFURLCopyLastPathComponent(url);
    bool equal = CFEqual(component, name);
    CFRelease(component);
    return equal;
}

static bool is_flat(CFBundleRef bundle, CFURLRef root) {
    CFURLRef support = HOST(CFBundleCopySupportFilesDirectoryURL)(bundle);
    CFURLRef resources = HOST(CFBundleCopyResourcesDirectoryURL)(bundle);
    bool flat = CFEqual(support, root) && CFEqual(resources, root);
    CFRelease(resources);
    CFRelease(support);
    return flat;
}

// CFBundle_Executable.c only looks in the root for bundles with top-level Resources.
// The earlier Support Files layout keeps executables one level below the support directory.
static CFURLRef executable_directory(CFBundleRef bundle, CFURLRef root) {
    CFURLRef support = HOST(CFBundleCopySupportFilesDirectoryURL)(bundle);
    if (CFEqual(support, root)) {
        if (!is_flat(bundle, root)) {
            CFRelease(support);
            return nullptr;
        }
    } else if (directory_named(support, CFSTR("Support Files"))) {
        CFURLRef directory = CFURLCreateCopyAppendingPathComponent(nullptr, support, CFSTR("Executables"), true);
        CFRelease(support);
        support = directory;
    }
    return support;
}

static CFURLRef bundle_executable(CFBundleRef bundle) {
    CFURLRef root = HOST(CFBundleCopyBundleURL)(bundle);
    if (root == nullptr) {
        return HOST(CFBundleCopyExecutableURL)(bundle);
    }
    char host[PATH_MAX];
    bool guest = HOST(CFURLGetFileSystemRepresentation)(root, true, (UInt8 *)host, sizeof(host)) && in_container(host);
    CFStringRef name = guest ? executable_name(bundle, root) : nullptr;
    CFURLRef executable = nullptr;
    if (name != nullptr && CFStringFind(name, CFSTR("/"), 0).location == kCFNotFound) {
        CFURLRef directory = executable_directory(bundle, root);
        if (directory != nullptr) {
            CFURLRef platform = CFURLCreateCopyAppendingPathComponent(nullptr, directory, CFSTR("MacOS"), true);
            executable = executable_in(platform, name);
            CFRelease(platform);
            if (executable == nullptr && !CFEqual(directory, root)) {
                executable = executable_in(directory, name);
            }
            CFRelease(directory);
        }
        if (executable == nullptr) {
            executable = executable_in(root, name);
        }
    }
    if (name != nullptr) {
        CFRelease(name);
    }
    CFRelease(root);
    return executable ?: HOST(CFBundleCopyExecutableURL)(bundle);
}

EXPORT CFURLRef CFBundleCopyExecutableURL(CFBundleRef bundle) {
    char executable[PATH_MAX];
    if (!is_main(bundle) || !executable_path(executable)) {
        return guest_result(bundle_executable(bundle));
    }
    return path_url(nullptr, executable, false);
}

EXPORT CFURLRef _CFBundleCopyMainBundleExecutableURL(Boolean *unbundled) {
    char executable[PATH_MAX], bundle[PATH_MAX];
    if (!executable_path(executable)) {
        return nullptr;
    }
    if (unbundled != nullptr) {
        *unbundled = !main_bundle_path(executable, bundle);
    }
    return path_url(nullptr, executable, false);
}

static bool same_file(CFURLRef left, CFURLRef right) {
    char paths[2][PATH_MAX];
    return CFURLGetFileSystemRepresentation(left, true, (UInt8 *)paths[0], PATH_MAX) &&
           CFURLGetFileSystemRepresentation(right, true, (UInt8 *)paths[1], PATH_MAX) &&
           strcmp(paths[0], paths[1]) == 0;
}

// The bundle whose main executable is `url`. A directory without an Info.plist that only happens to hold the
// executable is no bundle.
extern CFBundleRef _CFBundleCreateWithExecutableURLIfMightBeBundle(CFAllocatorRef allocator, CFURLRef url);

EXPORT CFBundleRef _CFBundleCreateWithExecutableURLIfMightBeBundle(CFAllocatorRef allocator, CFURLRef url) {
    CFURLRef directory = CFURLCreateCopyDeletingLastPathComponent(nullptr, url);
    if (directory_named(directory, CFSTR("MacOS"))) {
        directory = parent_directory(directory);
        if (directory_named(directory, CFSTR("Executables"))) {
            directory = parent_directory(directory);
        }
        directory = parent_directory(directory);
    }
    CFBundleRef bundle = CFBundleCreate(allocator, directory);
    CFRelease(directory);
    if (bundle == nullptr) {
        return nullptr;
    }
    CFURLRef executable = CFBundleCopyExecutableURL(bundle);
    bool found = executable != nullptr && same_file(executable, url);
    if (executable != nullptr) {
        CFRelease(executable);
    }
    if (found) {
        CFURLRef root = HOST(CFBundleCopyBundleURL)(bundle);
        found = !is_flat(bundle, root) || CFDictionaryGetCount(HOST(CFBundleGetInfoDictionary)(bundle)) > 0;
        CFRelease(root);
    }
    if (!found) {
        CFRelease(bundle);
        return nullptr;
    }
    return bundle;
}

CFStringRef current_application(void) {
    CFStringRef identifier = CFBundleGetIdentifier(main_bundle());
    if (identifier != nullptr && CFStringGetLength(identifier) > 0) {
        return CFRetain(identifier);
    }
    return CFStringCreateWithFileSystemRepresentation(nullptr, getprogname());
}

// MARK: - Loading

static pthread_mutex_t bundles_lock = PTHREAD_MUTEX_INITIALIZER;

// The host path of the executable of a bundle that is not the main bundle, when it is a file of the container.
static bool container_executable(CFBundleRef bundle, char host[PATH_MAX]) {
    CFURLRef url = bundle_executable(bundle);
    bool found = url != nullptr && HOST(CFURLGetFileSystemRepresentation)(url, true, (UInt8 *)host, PATH_MAX);
    if (url != nullptr) {
        CFRelease(url);
    }
    return found && in_container(host);
}

// Load a container bundle once per process.
static void *container_handle(const char *host, CFErrorRef *error) {
    static CFMutableDictionaryRef loaded;
    CFStringRef key = CFStringCreateWithFileSystemRepresentation(nullptr, host);
    pthread_mutex_lock(&bundles_lock);
    if (loaded == nullptr) {
        loaded = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, nullptr);
    }
    void *handle = (void *)CFDictionaryGetValue(loaded, key);
    pthread_mutex_unlock(&bundles_lock);
    if (handle == nullptr) {
        char guest[PATH_MAX];
        swipterm_path_to_guest(host, guest);
        handle = dlopen(guest, RTLD_LAZY | RTLD_GLOBAL);
        if (handle != nullptr) {
            pthread_mutex_lock(&bundles_lock);
            CFDictionarySetValue(loaded, key, handle);
            pthread_mutex_unlock(&bundles_lock);
        } else if (error != nullptr) {
            const char *reason = dlerror();
            CFStringRef path = CFStringCreateWithFileSystemRepresentation(nullptr, guest);
            CFStringRef description = CFStringCreateWithCString(
                nullptr, reason != nullptr ? reason : "cannot load the executable", kCFStringEncodingUTF8);
            const void *keys[] = {CFSTR("NSFilePath"), kCFErrorLocalizedFailureReasonKey};
            const void *values[] = {path, description};
            CFDictionaryRef info = CFDictionaryCreate(nullptr, keys, values, 2, &kCFTypeDictionaryKeyCallBacks,
                                                      &kCFTypeDictionaryValueCallBacks);
            // NSExecutableLoadError.
            *error = CFErrorCreate(nullptr, kCFErrorDomainCocoa, 3587, info);
            CFRelease(info);
            CFRelease(description);
            CFRelease(path);
        }
    }
    CFRelease(key);
    return handle;
}

EXPORT Boolean CFBundleLoadExecutableAndReturnError(CFBundleRef bundle, CFErrorRef *error) {
    char host[PATH_MAX];
    if (is_main(bundle)) {
        return true;
    }
    CFErrorRef failure = nullptr;
    CFErrorRef *slot = error != nullptr ? &failure : nullptr;
    Boolean loaded = container_executable(bundle, host) ? container_handle(host, slot) != nullptr
                                                        : HOST(CFBundleLoadExecutableAndReturnError)(bundle, slot);
    if (failure != nullptr) {
        *error = (CFErrorRef)guest_result(failure);
    }
    return loaded;
}

EXPORT Boolean CFBundlePreflightExecutable(CFBundleRef bundle, CFErrorRef *error) {
    if (is_main(bundle)) {
        return true;
    }
    CFErrorRef failure = nullptr;
    Boolean ok = HOST(CFBundlePreflightExecutable)(bundle, error != nullptr ? &failure : nullptr);
    if (failure != nullptr) {
        *error = (CFErrorRef)guest_result(failure);
    }
    return ok;
}

EXPORT Boolean CFBundleLoadExecutable(CFBundleRef bundle) {
    return CFBundleLoadExecutableAndReturnError(bundle, nullptr);
}

EXPORT Boolean CFBundleIsExecutableLoaded(CFBundleRef bundle) {
    char host[PATH_MAX];
    if (is_main(bundle)) {
        return true;
    }
    if (!container_executable(bundle, host)) {
        return HOST(CFBundleIsExecutableLoaded)(bundle);
    }
    char guest[PATH_MAX];
    swipterm_path_to_guest(host, guest);
    void *handle = dlopen(guest, RTLD_LAZY | RTLD_NOLOAD);
    if (handle == nullptr) {
        return false;
    }
    dlclose(handle);
    return true;
}

// The handle that finds the symbols of a bundle of the container, NULL for a host bundle (in `*container`).
static void *symbols_handle(CFBundleRef bundle, bool *container) {
    char host[PATH_MAX];
    *container = true;
    if (is_main(bundle)) {
        return dlopen(nullptr, RTLD_LAZY);
    }
    if (!container_executable(bundle, host)) {
        *container = false;
        return nullptr;
    }
    return container_handle(host, nullptr);
}

static void *symbol(void *handle, CFStringRef name) {
    char buffer[512];
    return handle != nullptr && CFStringGetCString(name, buffer, sizeof(buffer), kCFStringEncodingUTF8)
               ? dlsym(handle, buffer)
               : nullptr;
}

EXPORT void *CFBundleGetFunctionPointerForName(CFBundleRef bundle, CFStringRef name) {
    bool container;
    void *handle = symbols_handle(bundle, &container);
    return container ? symbol(handle, name) : HOST(CFBundleGetFunctionPointerForName)(bundle, name);
}

EXPORT void *CFBundleGetDataPointerForName(CFBundleRef bundle, CFStringRef name) {
    bool container;
    void *handle = symbols_handle(bundle, &container);
    return container ? symbol(handle, name) : HOST(CFBundleGetDataPointerForName)(bundle, name);
}

EXPORT void CFBundleGetFunctionPointersForNames(CFBundleRef bundle, CFArrayRef names, void *pointers[]) {
    bool container;
    void *handle = symbols_handle(bundle, &container);
    if (!container) {
        HOST(CFBundleGetFunctionPointersForNames)(bundle, names, pointers);
        return;
    }
    for (CFIndex index = 0; index < CFArrayGetCount(names); ++index) {
        pointers[index] = symbol(handle, CFArrayGetValueAtIndex(names, index));
    }
}

EXPORT void CFBundleGetDataPointersForNames(CFBundleRef bundle, CFArrayRef names, void *pointers[]) {
    CFBundleGetFunctionPointersForNames(bundle, names, pointers);
}

// MARK: - Loaded images

static CFBundleRef copy_image_bundle(uint32_t index) {
    char path[PATH_MAX];
    if (!image_bundle(index, path)) {
        return nullptr;
    }
    CFURLRef url = host_url(path, true);
    if (url == nullptr) {
        return nullptr;
    }
    CFBundleRef bundle = HOST(CFBundleCreate)(nullptr, url);
    CFRelease(url);
    return bundle;
}

static bool visible_bundle(CFBundleRef bundle) {
    if (is_main(bundle)) {
        return true;
    }
    char path[PATH_MAX];
    CFURLRef root = HOST(CFBundleCopyBundleURL)(bundle);
    bool found = root != nullptr && HOST(CFURLGetFileSystemRepresentation)(root, true, (UInt8 *)path, sizeof(path));
    if (root != nullptr) {
        CFRelease(root);
    }
    if (visible_bundle_root(found ? path : nullptr)) {
        return true;
    }
    CFURLRef executable = HOST(CFBundleCopyExecutableURL)(bundle);
    found =
        executable != nullptr && HOST(CFURLGetFileSystemRepresentation)(executable, true, (UInt8 *)path, sizeof(path));
    if (executable != nullptr) {
        CFRelease(executable);
    }
    return found && mapped_bundle_executable(path);
}

// CFBundle includes the bundles of newly loaded images on each enumeration. Keep them alive until the host takes
// its snapshot, so explicitly opened bundles and bundles discovered through dyld share the same registry.
EXPORT CFArrayRef CFBundleGetAllBundles(void) {
    CFMutableArrayRef images = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (uint32_t index = 0, count = _dyld_image_count(); index < count; ++index) {
        CFBundleRef bundle = copy_image_bundle(index);
        if (bundle != nullptr) {
            CFArrayAppendValue(images, bundle);
            CFRelease(bundle);
        }
    }
    CFArrayRef snapshot = CFArrayCreateCopy(nullptr, HOST(CFBundleGetAllBundles)());
    CFRelease(images);
    CFMutableArrayRef visible = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (CFIndex index = 0; index < CFArrayGetCount(snapshot); ++index) {
        CFBundleRef bundle = (CFBundleRef)CFArrayGetValueAtIndex(snapshot, index);
        if (visible_bundle(bundle)) {
            CFArrayAppendValue(visible, bundle);
        }
    }
    CFRelease(snapshot);
    CFArrayRef result = CFArrayCreateCopy(nullptr, visible);
    CFRelease(visible);
    return CFAutorelease(result);
}

// The host finds the bundles it knows of; those of the images the process loaded it does not know of until they exist.
EXPORT CFBundleRef CFBundleGetBundleWithIdentifier(CFStringRef identifier) {
    CFStringRef main = CFBundleGetIdentifier(main_bundle());
    if (identifier == nullptr || (main != nullptr && CFEqual(main, identifier))) {
        return identifier == nullptr ? nullptr : main_bundle();
    }
    CFBundleRef found = HOST(CFBundleGetBundleWithIdentifier)(identifier);
    if (found != nullptr) {
        return found;
    }
    static CFMutableDictionaryRef identified;
    pthread_mutex_lock(&bundles_lock);
    if (identified == nullptr) {
        identified =
            CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    found = (CFBundleRef)CFDictionaryGetValue(identified, identifier);
    pthread_mutex_unlock(&bundles_lock);
    if (found != nullptr) {
        return found;
    }
    for (uint32_t index = 0, count = _dyld_image_count(); index < count && found == nullptr; ++index) {
        CFBundleRef candidate = copy_image_bundle(index);
        if (candidate == nullptr) {
            continue;
        }
        CFStringRef candidate_identifier = HOST(CFBundleGetIdentifier)(candidate);
        if (candidate_identifier != nullptr && CFEqual(candidate_identifier, identifier)) {
            pthread_mutex_lock(&bundles_lock);
            CFDictionarySetValue(identified, identifier, candidate);
            found = (CFBundleRef)CFDictionaryGetValue(identified, identifier);
            pthread_mutex_unlock(&bundles_lock);
        }
        CFRelease(candidate);
    }
    return found;
}
