#include "swipterm.h"

#include <CoreServices/CoreServices.h>

SWIPTERM_EXPORT OSStatus SetApplicationIsDaemon(Boolean daemon) {
    return daemon ? noErr : unimpErr;
}
