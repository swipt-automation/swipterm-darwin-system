#include <pthread.h>
#include <stdint.h>

#include "swipterm.h"

// CrashReporterSupport on macOS uses version 7 of __crash_info. The process
// opt-out byte follows the other annotations at offset 0x140.
static struct {
    uint64_t version;
    uint8_t annotations[0x140 - sizeof(uint64_t)];
    volatile uint8_t disabled;
} crash_info __attribute__((section("__DATA,__crash_info"))) = {.version = 7};

static int set_disabled(bool disabled) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    int result = 0;
    if (crash_info.disabled != disabled) {
        result = swipterm_crash_reporting(!disabled);
        if (!result) {
            crash_info.disabled = disabled;
        }
    }
    pthread_mutex_unlock(&lock);
    return result;
}

SWIPTERM_EXPORT int CRDisableCrashReporting(void) {
    return set_disabled(true);
}

SWIPTERM_EXPORT int CREnableCrashReporting(void) {
    return set_disabled(false);
}
