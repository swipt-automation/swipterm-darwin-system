#include "swipterm.h"

// The container has no screen saver to hold back.
SWIPTERM_EXPORT int SACSetScreenSaverCanRun(bool) {
    return 0;
}

SWIPTERM_EXPORT bool SACScreenSaverIsRunning(void) {
    return false;
}
