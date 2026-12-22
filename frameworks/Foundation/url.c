// Guest imports of Swift URL (Foundation). Like the NSURLs of guests (paths.m), their URLs hold host
// paths: Foundation reads and writes the files they name in host code, while guests build them from guest paths and
// read guest paths back. URLs that Foundation builds from guest strings itself (decoding them, say) hold guest paths,
// which the file entries of Data and String translate.
//
// Guests reach these entries whether they import them from Foundation.framework or from libswiftFoundation, whose
// library here re-exports this one. The host has them in either, by its release.
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "swipterm.h"

typedef struct {
    uintptr_t bits;
    void *object;
} swift_string;

#define EXPORT SWIPTERM_EXPORT
#define SWIFT __attribute__((swiftcall))
#define RESULT __attribute__((swift_indirect_result))
#define SELF __attribute__((swift_context))
#define ERROR __attribute__((swift_error_result))

typedef struct {
    uintptr_t first;
    uintptr_t second;
} swift_pair;

// Room for a URL value, which is two words in Foundation.
typedef struct {
    uintptr_t words[4];
} url_storage;

typedef SWIFT CFStringRef (*string_to_cf_function)(swift_string string);
typedef SWIFT swift_string (*string_from_cf_function)(CFStringRef string);
typedef SWIFT void (*url_from_path_function)(void *url RESULT, swift_string path);
typedef SWIFT void (*url_from_path_directory_function)(void *url RESULT, swift_string path, bool directory);
typedef SWIFT void (*url_from_path_base_function)(void *url RESULT, swift_string path, const void *base);
typedef SWIFT void (*url_from_path_directory_base_function)(void *url RESULT, swift_string path, bool directory,
                                                            const void *base);
typedef SWIFT void (*url_from_file_path_function)(void *url RESULT, swift_string path, void *hint, void *base);
typedef SWIFT void (*url_from_representation_function)(void *url RESULT, const char *path, bool directory,
                                                       const void *base);
typedef SWIFT void (*representation_body)(void *result RESULT, const char *path, void *context SELF,
                                          void **error ERROR);
typedef SWIFT void (*with_representation_function)(void *result RESULT, representation_body body, void *context,
                                                   const void *type, const void *url SELF, void **error ERROR);
typedef SWIFT swift_string (*url_path_function)(const void *url SELF);
typedef SWIFT swift_string (*url_encoded_path_function)(bool encoded, const void *url SELF);
typedef SWIFT bool (*url_is_file_function)(const void *url SELF);
typedef SWIFT const void *(*metadata_accessor_function)(uintptr_t request);
typedef SWIFT void (*value_destroy_function)(void *value, const void *metadata);
// Entries that take a URL first, then words, and throw.
typedef SWIFT swift_pair (*url_entry_function)(const void *url, uintptr_t a1, uintptr_t a2, uintptr_t a3,
                                               void *context SELF, void **error ERROR);

static struct {
    string_to_cf_function string_to_cf;
    string_from_cf_function string_from_cf;
    void (*string_release)(void *object);
    url_from_path_function from_path;
    url_from_path_directory_function from_path_directory;
    url_from_path_base_function from_path_base;
    url_from_path_directory_base_function from_path_directory_base;
    url_from_file_path_function from_file_path;
    url_from_representation_function from_representation;
    with_representation_function with_representation;
    url_path_function path;
    url_encoded_path_function encoded_path;
    url_path_function relative_path;
    url_path_function resource_path;
    url_path_function canonical_path;
    url_is_file_function is_file;
    const void *url_metadata;
} swift;

static pthread_once_t swift_once = PTHREAD_ONCE_INIT;

static void *host_symbol(const char *name) {
    static void *foundation, *overlay;
    if (foundation == nullptr) {
        foundation = dlopen("@host/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", RTLD_LAZY);
        overlay = dlopen("@host/usr/lib/swift/libswiftFoundation.dylib", RTLD_LAZY);
    }
    void *symbol = foundation == nullptr ? nullptr : dlsym(foundation, name);
    return symbol != nullptr || overlay == nullptr ? symbol : dlsym(overlay, name);
}

static void *host_entry(const char *name) {
    void *symbol = host_symbol(name);
    if (symbol != nullptr) {
        return symbol;
    }
    char mangled[512];
    snprintf(mangled, sizeof(mangled), "_%s", name);
    return swipterm_missing_symbol("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", mangled);
}

static CFURLRef (*host_url_create)(CFAllocatorRef, const UInt8 *, CFIndex, Boolean);

static void swift_load(void) {
    host_url_create =
        dlsym(dlopen("@host/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation", RTLD_LAZY),
              "CFURLCreateFromFileSystemRepresentation");
    swift.string_to_cf = host_symbol("$sSS10FoundationE19_bridgeToObjectiveCSo8NSStringCyF");
    swift.string_from_cf = host_symbol("$sSS10FoundationE36_unconditionallyBridgeFromObjectiveCySSSo8NSStringCSgFZ");
    swift.string_release = dlsym(RTLD_DEFAULT, "swift_bridgeObjectRelease");
    swift.from_path = host_entry("$s10Foundation3URLV15fileURLWithPathACSSh_tcfC");
    swift.from_path_directory = host_entry("$s10Foundation3URLV15fileURLWithPath11isDirectoryACSSh_SbtcfC");
    swift.from_path_base = host_entry("$s10Foundation3URLV15fileURLWithPath10relativeToACSSh_ACSghtcfC");
    swift.from_path_directory_base =
        host_entry("$s10Foundation3URLV15fileURLWithPath11isDirectory10relativeToACSSh_SbACSghtcfC");
    swift.from_file_path =
        host_entry("$s10Foundation3URLV8filePath13directoryHint10relativeToACSS_AC09DirectoryF0OACSgtcfC");
    swift.from_representation = host_entry(
        "$s10Foundation3URLV35fileURLWithFileSystemRepresentation11isDirectory10relativeToACSPys4Int8VG_SbACSghtcfC");
    swift.with_representation =
        host_entry("$s10Foundation3URLV34withUnsafeFileSystemRepresentationyxxSPys4Int8VGSgKXEKlF");
    swift.path = host_entry("$s10Foundation3URLV4pathSSvg");
    swift.encoded_path = host_entry("$s10Foundation3URLV4path14percentEncodedSSSb_tF");
    swift.relative_path = host_entry("$s10Foundation3URLV12relativePathSSvg");
    swift.resource_path = host_entry("$s10Foundation17URLResourceValuesV4pathSSSgvg");
    swift.canonical_path = host_entry("$s10Foundation17URLResourceValuesV13canonicalPathSSSgvg");
    swift.is_file = host_symbol("$s10Foundation3URLV06isFileB0Sbvg");
    metadata_accessor_function url_metadata = host_symbol("$s10Foundation3URLVMa");
    if (url_metadata != nullptr) {
        const void *metadata = url_metadata(0);
        // The value witnesses precede the metadata; their size is the ninth word.
        const uintptr_t *witnesses = ((const uintptr_t *const *)metadata)[-1];
        swift.url_metadata = witnesses[8] <= sizeof(url_storage) ? metadata : nullptr;
    }
}

static void swift_ensure(void) {
    pthread_once(&swift_once, swift_load);
}

static bool string_to_c(swift_string string, char *buffer, size_t size) {
    CFStringRef cf = swift.string_to_cf(string);
    bool converted = CFStringGetCString(cf, buffer, (CFIndex)size, kCFStringEncodingUTF8);
    CFRelease(cf);
    return converted;
}

static swift_string string_from_c(const char *string) {
    CFStringRef cf = CFStringCreateWithCString(nullptr, string, kCFStringEncodingUTF8);
    swift_string result = swift.string_from_cf(cf);
    CFRelease(cf);
    return result;
}

static bool translate_path(swift_string path, bool relative, bool follow, swift_string *host, bool *changed) {
    *changed = false;
    char guest[PATH_MAX], translated[PATH_MAX];
    if (!string_to_c(path, guest, sizeof(guest))) {
        errno = ENAMETOOLONG;
        return false;
    }
    if (!relative && guest[0] != '/') {
        return true;
    }
    const char *value = host_cpath(guest, follow, translated);
    if (value == nullptr) {
        return false;
    }
    if (strcmp(guest, value) != 0) {
        *host = string_from_c(value);
        *changed = true;
    }
    return true;
}

static bool host_string(swift_string path, bool relative, swift_string *host) {
    bool changed = false;
    return translate_path(path, relative, false, host, &changed) && changed;
}

// The guest path of the host path in `path`, which it consumes.
static swift_string guest_string(swift_string path) {
    char host[PATH_MAX];
    char guest[PATH_MAX];
    if (!string_to_c(path, host, sizeof(host)) || host[0] != '/') {
        return path;
    }
    swipterm_path_to_guest(host, guest);
    if (strcmp(host, guest) == 0) {
        return path;
    }
    swift.string_release(path.object);
    return string_from_c(guest);
}

// MARK: - Construction

EXPORT SWIFT void url_from_path(void *url RESULT,
                                swift_string path) __asm__("_$s10Foundation3URLV15fileURLWithPathACSSh_tcfC");

SWIFT void url_from_path(void *url RESULT, swift_string path) {
    swift_ensure();
    swift_string host;
    bool translated = host_string(path, true, &host);
    char guest[PATH_MAX];
    struct stat info;
    // Swift URL(fileURLWithPath:) on macOS treats a link as a non-directory,
    // including links to directories. NSURL infers the target's directory hint.
    if (string_to_c(path, guest, sizeof(guest)) && lstat(guest, &info) == 0 && S_ISLNK(info.st_mode)) {
        swift.from_path_directory(url, translated ? host : path, false);
    } else {
        swift.from_path(url, translated ? host : path);
    }
    if (translated) {
        swift.string_release(host.object);
    }
}

EXPORT SWIFT void
url_from_path_directory(void *url RESULT, swift_string path,
                        bool directory) __asm__("_$s10Foundation3URLV15fileURLWithPath11isDirectoryACSSh_SbtcfC");

SWIFT void url_from_path_directory(void *url RESULT, swift_string path, bool directory) {
    swift_ensure();
    swift_string host;
    bool translated = host_string(path, true, &host);
    swift.from_path_directory(url, translated ? host : path, directory);
    if (translated) {
        swift.string_release(host.object);
    }
}

EXPORT SWIFT void
url_from_path_base(void *url RESULT, swift_string path,
                   const void *base) __asm__("_$s10Foundation3URLV15fileURLWithPath10relativeToACSSh_ACSghtcfC");

SWIFT void url_from_path_base(void *url RESULT, swift_string path, const void *base) {
    swift_ensure();
    swift_string host;
    bool translated = host_string(path, false, &host);
    swift.from_path_base(url, translated ? host : path, base);
    if (translated) {
        swift.string_release(host.object);
    }
}

EXPORT SWIFT void url_from_path_directory_base(
    void *url RESULT, swift_string path, bool directory,
    const void *base) __asm__("_$s10Foundation3URLV15fileURLWithPath11isDirectory10relativeToACSSh_SbACSghtcfC");

SWIFT void url_from_path_directory_base(void *url RESULT, swift_string path, bool directory, const void *base) {
    swift_ensure();
    swift_string host;
    bool translated = host_string(path, false, &host);
    swift.from_path_directory_base(url, translated ? host : path, directory, base);
    if (translated) {
        swift.string_release(host.object);
    }
}

// The path, the directory hint and the base URL are owned: the original consumes them.
EXPORT SWIFT void url_from_file_path(void *url RESULT, swift_string path, void *hint, void *base) __asm__(
    "_$s10Foundation3URLV8filePath13directoryHint10relativeToACSS_AC09DirectoryF0OACSgtcfC");

SWIFT void url_from_file_path(void *url RESULT, swift_string path, void *hint, void *base) {
    swift_ensure();
    swift_string host;
    if (host_string(path, false, &host)) {
        swift.string_release(path.object);
        path = host;
    }
    swift.from_file_path(url, path, hint, base);
}

EXPORT SWIFT void url_from_representation(void *url RESULT, const char *path, bool directory, const void *base) __asm__(
    "_$s10Foundation3URLV35fileURLWithFileSystemRepresentation11isDirectory10relativeToACSPys4Int8VG_SbACSghtcfC");

SWIFT void url_from_representation(void *url RESULT, const char *path, bool directory, const void *base) {
    swift_ensure();
    char host[PATH_MAX];
    if (path != nullptr && path[0] == '/') {
        path = host_cpath(path, false, host) ?: path;
    }
    swift.from_representation(url, path, directory, base);
}

EXPORT SWIFT void url_current_directory(void *url RESULT) __asm__("_$s10Foundation3URLV16currentDirectoryACyFZ");

SWIFT void url_current_directory(void *url RESULT) {
    swift_ensure();
    char guest[PATH_MAX];
    char host[PATH_MAX];
    const char *resolved = ".";
    if (getcwd(guest, sizeof(guest)) != nullptr) {
        resolved = host_cpath(guest, true, host) ?: guest;
    }
    swift_string path = string_from_c(resolved);
    swift.from_path_directory(url, path, true);
    swift.string_release(path.object);
}

// MARK: - Paths

typedef struct {
    representation_body body;
    void *context;
} representation_closure;

static SWIFT void guest_representation(void *result RESULT, const char *path, void *context SELF, void **error ERROR) {
    representation_closure *closure = context;
    char guest[PATH_MAX];
    if (path != nullptr && path[0] == '/' && swipterm_path_to_guest(path, guest)) {
        path = guest;
    }
    closure->body(result, path, closure->context, error);
}

EXPORT SWIFT void url_with_representation(
    void *result RESULT, representation_body body, void *context, const void *type, const void *url SELF,
    void **error ERROR) __asm__("_$s10Foundation3URLV34withUnsafeFileSystemRepresentationyxxSPys4Int8VGSgKXEKlF");

SWIFT void url_with_representation(void *result RESULT, representation_body body, void *context, const void *type,
                                   const void *url SELF, void **error ERROR) {
    swift_ensure();
    representation_closure closure = {body, context};
    swift.with_representation(result, guest_representation, &closure, type, url, error);
}

EXPORT SWIFT swift_string url_path(const void *url SELF) __asm__("_$s10Foundation3URLV4pathSSvg");

SWIFT swift_string url_path(const void *url SELF) {
    swift_ensure();
    return guest_string(swift.path(url));
}

EXPORT SWIFT swift_string url_relative_path(const void *url SELF) __asm__("_$s10Foundation3URLV12relativePathSSvg");

SWIFT swift_string url_relative_path(const void *url SELF) {
    swift_ensure();
    return guest_string(swift.relative_path(url));
}

EXPORT SWIFT swift_string
resource_path(const void *values SELF) __asm__("_$s10Foundation17URLResourceValuesV4pathSSSgvg");

SWIFT swift_string resource_path(const void *values SELF) {
    swift_ensure();
    swift_string path = swift.resource_path(values);
    return path.object != nullptr ? guest_string(path) : path;
}

EXPORT SWIFT swift_string
canonical_path(const void *values SELF) __asm__("_$s10Foundation17URLResourceValuesV13canonicalPathSSSgvg");

SWIFT swift_string canonical_path(const void *values SELF) {
    swift_ensure();
    swift_string path = swift.canonical_path(values);
    return path.object != nullptr ? guest_string(path) : path;
}

static swift_string guest_url_string(const void *url, swift_string string) {
    if (host_url_create == nullptr || !swift.is_file(url)) {
        return string;
    }
    swift_string path = swift.path(url);
    char host[PATH_MAX], guest[PATH_MAX];
    bool converted = string_to_c(path, host, sizeof(host));
    swift.string_release(path.object);
    if (!converted || host[0] != '/') {
        return string;
    }
    swipterm_path_to_guest(host, guest);
    if (strcmp(host, guest) == 0) {
        return string;
    }
    CFURLRef host_url = host_url_create(nullptr, (const UInt8 *)host, (CFIndex)strlen(host), false);
    CFURLRef guest_url = host_url_create(nullptr, (const UInt8 *)guest, (CFIndex)strlen(guest), false);
    CFStringRef host_path = CFURLCopyPath(host_url);
    CFStringRef guest_path = CFURLCopyPath(guest_url);
    CFStringRef original = swift.string_to_cf(string);
    CFMutableStringRef result = CFStringCreateMutableCopy(nullptr, 0, original);
    CFRange range = CFStringFind(original, host_path, 0);
    if (range.location != kCFNotFound) {
        CFStringReplace(result, range, guest_path);
    }
    swift.string_release(string.object);
    string = swift.string_from_cf(result);
    CFRelease(result);
    CFRelease(original);
    CFRelease(guest_path);
    CFRelease(host_path);
    CFRelease(guest_url);
    CFRelease(host_url);
    return string;
}

EXPORT SWIFT swift_string
url_encoded_path(bool encoded, const void *url SELF) __asm__("_$s10Foundation3URLV4path14percentEncodedSSSb_tF");

SWIFT swift_string url_encoded_path(bool encoded, const void *url SELF) {
    swift_ensure();
    swift_string path = swift.encoded_path(encoded, url);
    return encoded ? guest_url_string(url, path) : guest_string(path);
}

typedef SWIFT swift_string (*url_string_function)(const void *url SELF);

#define STRING_ENTRY(symbol, entry)                                                                                    \
    EXPORT SWIFT swift_string entry(const void *url SELF) __asm__("_" symbol);                                         \
    SWIFT swift_string entry(const void *url SELF) {                                                                   \
        static url_string_function original;                                                                           \
        swift_ensure();                                                                                                \
        if (original == nullptr) {                                                                                     \
            original = (url_string_function)host_entry(symbol);                                                        \
        }                                                                                                              \
        return guest_url_string(url, original(url));                                                                   \
    }

STRING_ENTRY("$s10Foundation3URLV14absoluteStringSSvg", url_absolute_string)
STRING_ENTRY("$s10Foundation3URLV11descriptionSSvg", url_description)
STRING_ENTRY("$s10Foundation3URLV16debugDescriptionSSvg", url_debug_description)

// MARK: - Files

static const void *host_url(const void *url, bool follow, url_storage *storage) {
    if (swift.url_metadata == nullptr || !swift.is_file(url)) {
        return url;
    }
    swift_string path = guest_string(swift.path(url));
    swift_string host;
    bool changed = false;
    bool ok = translate_path(path, false, follow, &host, &changed);
    swift.string_release(path.object);
    if (!ok) {
        return nullptr;
    }
    if (!changed) {
        return url;
    }
    swift.from_path(storage, host);
    swift.string_release(host.object);
    return storage;
}

static void host_url_release(const void *url, url_storage *storage) {
    if (url == storage) {
        const uintptr_t *witnesses = ((const uintptr_t *const *)swift.url_metadata)[-1];
        ((value_destroy_function)witnesses[1])(storage, swift.url_metadata);
    }
}

#define URL_ENTRY(symbol, entry, follow)                                                                               \
    EXPORT SWIFT swift_pair entry(const void *url, uintptr_t a1, uintptr_t a2, uintptr_t a3, void *context SELF,       \
                                  void **error ERROR) __asm__("_" symbol);                                             \
    SWIFT swift_pair entry(const void *url, uintptr_t a1, uintptr_t a2, uintptr_t a3, void *context SELF,              \
                           void **error ERROR) {                                                                       \
        static url_entry_function original;                                                                            \
        swift_ensure();                                                                                                \
        if (original == nullptr) {                                                                                     \
            original = (url_entry_function)host_entry(symbol);                                                         \
        }                                                                                                              \
        url_storage storage;                                                                                           \
        const void *host = host_url(url, follow, &storage);                                                            \
        if (host == nullptr) {                                                                                         \
            *error = (void *)CFErrorCreate(nullptr, kCFErrorDomainPOSIX, errno, nullptr);                              \
            return (swift_pair){};                                                                                     \
        }                                                                                                              \
        swift_pair result = original(host, a1, a2, a3, context, error);                                                \
        host_url_release(host, &storage);                                                                              \
        return result;                                                                                                 \
    }

URL_ENTRY("$s10Foundation4DataV10contentsOf7optionsAcA3URLVh_So20NSDataReadingOptionsVtKcfC", data_read, true)
URL_ENTRY("$s10Foundation4DataV5write2to7optionsyAA3URLV_So20NSDataWritingOptionsVtKF", data_write, (a1 & 1) == 0)
URL_ENTRY("$sSS10FoundationE10contentsOfSSAA3URLVh_tKcfC", string_read, true)
URL_ENTRY("$sSS10FoundationE10contentsOf8encodingSSAA3URLVh_SSAAE8EncodingVtKcfC", string_read_encoding, true)
URL_ENTRY("$sSS10FoundationE10contentsOf12usedEncodingSSAA3URLVh_SSAAE0E0VztKcfC", string_read_used_encoding, true)
