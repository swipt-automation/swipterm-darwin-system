#include "swipterm.h"

// Reports usage statistics to Apple, which the container does not collect.
SWIPTERM_EXPORT void msgtracer_log_with_keys(const char *, int, ...) {}
