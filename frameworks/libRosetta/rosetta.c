#include "swipterm.h"

// The container runs no Intel code.
SWIPTERM_EXPORT bool rosetta_is_translation_available(void) {
    return false;
}

SWIPTERM_EXPORT bool rosetta_is_process_translated(pid_t) {
    return false;
}

SWIPTERM_EXPORT uint64_t rosetta_get_runtime_version(void) {
    return 0;
}

SWIPTERM_EXPORT uint64_t rosetta_get_expected_version(void) {
    return 0;
}
