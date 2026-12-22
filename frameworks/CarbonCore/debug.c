#include <CoreServices/CoreServices.h>
#include <stdio.h>

#include "swipterm.h"

SWIPTERM_EXPORT void Debugger(void) {
    fputs("Debugger() was called!\n", stderr);
}
