#import "sqlite_path.h"

#include <dlfcn.h>

#define GRDB "/System/Library/PrivateFrameworks/GRDBInternal.framework/Versions/A/GRDBInternal"
#define QUEUE "_$s12GRDBInternal13DatabaseQueueC4path"
#define POOL "_$s12GRDBInternal12DatabasePoolC4path"
#define PATH_INIT "13configurationACSS_AA13ConfigurationVtKcf"

#define SWIFT __attribute__((swiftcall))
#define SELF __attribute__((swift_context))
#define ERROR __attribute__((swift_error_result))

typedef struct {
    uintptr_t bits;
    void *object;
} swift_string;

extern SWIFT CFStringRef to_cf(swift_string) __asm__("_$sSS10FoundationE19_bridgeToObjectiveCSo8NSStringCyF");
extern SWIFT swift_string
    from_cf(CFStringRef) __asm__("_$sSS10FoundationE36_unconditionallyBridgeFromObjectiveCySSSo8NSStringCSgFZ");
extern void swift_bridgeObjectRelease(void *);

typedef SWIFT void *(*database_initializer)(swift_string, void *, void *SELF, void **ERROR);
typedef SWIFT swift_string (*database_getter)(void *SELF);

static void *grdb_symbol(const char *name) {
    void *library = dlopen("@host" GRDB, RTLD_LAZY | RTLD_LOCAL);
    void *symbol = library ? dlsym(library, name + 1) : nullptr;
    return symbol ?: swipterm_missing_symbol(GRDB, name);
}

// GRDBInternal's initializing entry points consume the Swift string.
static swift_string database_path(swift_string path, bool to_host) {
    NSString *value = (__bridge_transfer NSString *)to_cf(path);
    NSString *translated = sqlite_path(value, to_host);
    if (translated == value) {
        return path;
    }
    swift_bridgeObjectRelease(path.object);
    return from_cf((__bridge CFStringRef)(translated ?: @"/dev/null/"));
}

#define DATABASE_INIT(name, symbol)                                                                                    \
    SWIPTERM_EXPORT SWIFT void *name(swift_string, void *, void *SELF, void **ERROR) __asm__(symbol);                  \
    SWIFT void *name(swift_string path, void *configuration, void *self SELF, void **error ERROR) {                    \
        database_initializer initialize = grdb_symbol(symbol);                                                         \
        return initialize(database_path(path, true), configuration, self, error);                                      \
    }

#define DATABASE_PATH(name, symbol)                                                                                    \
    SWIPTERM_EXPORT SWIFT swift_string name(void *SELF) __asm__(symbol);                                               \
    SWIFT swift_string name(void *self SELF) {                                                                         \
        database_getter get = grdb_symbol(symbol);                                                                     \
        return database_path(get(self), false);                                                                        \
    }

DATABASE_INIT(queue_init, QUEUE PATH_INIT "c")
DATABASE_INIT(queue_allocating_init, QUEUE PATH_INIT "C")
DATABASE_PATH(queue_path, QUEUE "SSvg")
DATABASE_INIT(pool_init, POOL PATH_INIT "c")
DATABASE_INIT(pool_allocating_init, POOL PATH_INIT "C")
DATABASE_PATH(pool_path, POOL "SSvg")
