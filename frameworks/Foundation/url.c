#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>

#include "swipterm.h"

#define SWIFT __attribute__((swiftcall))
#define RESULT __attribute__((swift_indirect_result))

typedef struct {
    uintptr_t bits;
    void *object;
} swift_string;

typedef SWIFT void (*path_initializer)(void *url RESULT, swift_string path, bool directory, const void *base);
typedef SWIFT void (*representation_initializer)(void *url RESULT, const char *path, bool directory, const void *base);

static pthread_once_t once = PTHREAD_ONCE_INIT;
static path_initializer from_path;
static representation_initializer from_representation;

static void *host_entry(void *foundation, void *overlay, const char *name) {
    void *symbol = foundation == nullptr ? nullptr : dlsym(foundation, name);
    if (symbol == nullptr && overlay != nullptr) {
        symbol = dlsym(overlay, name);
    }
    if (symbol != nullptr) {
        return symbol;
    }
    char mangled[256];
    snprintf(mangled, sizeof(mangled), "_%s", name);
    return swipterm_missing_symbol("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", mangled);
}

static void load_initializers(void) {
    // Older hosts export Swift URL from libswiftFoundation instead of Foundation.framework.
    void *foundation = dlopen("@host/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", RTLD_LAZY);
    void *overlay = dlopen("@host/usr/lib/swift/libswiftFoundation.dylib", RTLD_LAZY);
    from_path = host_entry(foundation, overlay,
                           "$s10Foundation3URLV15fileURLWithPath11isDirectory10relativeToACSSh_SbACSghtcfC");
    from_representation = host_entry(
        foundation, overlay,
        "$s10Foundation3URLV35fileURLWithFileSystemRepresentation11isDirectory10relativeToACSPys4Int8VG_SbACSghtcfC");
}

SWIFT void swift_file_url(void *url RESULT, swift_string path, bool directory, const void *base) {
    pthread_once(&once, load_initializers);
    from_path(url, path, directory, base);
}

SWIFT void swift_file_url_from_representation(void *url RESULT, const char *path, bool directory, const void *base) {
    pthread_once(&once, load_initializers);
    from_representation(url, path, directory, base);
}
