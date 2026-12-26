#include <CoreFoundation/CoreFoundation.h>

#include "swipterm.h"

SWIPTERM_EXPORT const CFStringRef kTCCServiceDeveloperTool = CFSTR("kTCCServiceDeveloperTool");

// Access of the guest is decided for the app as a whole, whichever process is responsible.
SWIPTERM_EXPORT bool TCCAccessSetPidResponsibleForPid(pid_t, pid_t) {
    return true;
}
