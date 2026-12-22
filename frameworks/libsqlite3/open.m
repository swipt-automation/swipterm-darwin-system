#import "sqlite_path.h"

#include <dlfcn.h>
#include <sqlite3.h>

static typeof(&sqlite3_open) host_open;
static typeof(&sqlite3_open_v2) host_open_v2;
static typeof(&sqlite3_open16) host_open16;

__attribute__((constructor)) static void sqlite_init(void) {
    void *library = dlopen("@host/usr/lib/libsqlite3.dylib", RTLD_LAZY | RTLD_LOCAL);
    host_open = dlsym(library, "sqlite3_open");
    host_open_v2 = dlsym(library, "sqlite3_open_v2");
    host_open16 = dlsym(library, "sqlite3_open16");
}

SWIPTERM_EXPORT int sqlite3_open(const char *filename, sqlite3 **database) {
    @autoreleasepool {
        NSString *path = sqlite_path(@(filename), true);
        if (!path) {
            *database = nullptr;
            return SQLITE_CANTOPEN;
        }
        return host_open(path.UTF8String, database);
    }
}

SWIPTERM_EXPORT int sqlite3_open_v2(const char *filename, sqlite3 **database, int flags, const char *vfs) {
    @autoreleasepool {
        if (flags & SQLITE_OPEN_MEMORY) {
            return host_open_v2(filename, database, flags, vfs);
        }
        NSString *path = sqlite_path(@(filename), true);
        if (!path) {
            *database = nullptr;
            return SQLITE_CANTOPEN;
        }
        return host_open_v2(path.UTF8String, database, flags, vfs);
    }
}

SWIPTERM_EXPORT int sqlite3_open16(const void *filename, sqlite3 **database) {
    @autoreleasepool {
        const unichar *characters = filename;
        NSUInteger length = 0;
        while (characters[length]) {
            length++;
        }
        NSString *path = sqlite_path([NSString stringWithCharacters:characters length:length], true);
        if (!path) {
            *database = nullptr;
            return SQLITE_CANTOPEN;
        }
        return host_open16([path cStringUsingEncoding:NSUTF16LittleEndianStringEncoding], database);
    }
}
