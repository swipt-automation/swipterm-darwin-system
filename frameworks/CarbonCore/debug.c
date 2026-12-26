#include <CoreServices/CoreServices.h>
#include <stdio.h>

#include "swipterm.h"

SWIPTERM_EXPORT void Debugger(void) {
    fputs("Debugger() was called!\n", stderr);
}

extern void CFLog(int32_t level, CFStringRef format, ...);

SWIPTERM_EXPORT void DebugAssert(OSType component, UInt32 options, const char *assertion, const char *label,
                                 const char *message, const char *file, long line, void *value) {
    (void)component, (void)options;
    char status[256] = "";
    if (value != nullptr) {
        snprintf(status, sizeof(status), " [%ld]", (long)value);
    }
    CFLog(3, CFSTR("DebugAssert: %s%s %s %s[%s:%ld]"), assertion, status, label ?: "", message ?: "", file ?: "", line);
}
