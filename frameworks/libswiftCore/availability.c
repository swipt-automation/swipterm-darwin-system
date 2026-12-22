#include <mach-o/loader.h>
#include <stdint.h>

#include "swipterm.h"

// libSystem's check of the release the process runs as.
typedef struct {
    uint32_t platform;
    uint32_t version;
} build_version;

bool _availability_version_check(uint32_t count, const build_version *versions);

static bool platform_version_at_least(uint32_t platform, intptr_t major, intptr_t minor, intptr_t patch) {
    build_version version = {platform, (uint32_t)major << 16 | (uint32_t)minor << 8 | (uint32_t)patch};
    return major == 9999 || _availability_version_check(1, &version);
}

// Releases that are still to come, which development builds name 9999, count as reached.
SWIPTERM_EXPORT bool os_version_at_least(intptr_t major, intptr_t minor,
                                         intptr_t patch) __asm__("_$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF");

bool os_version_at_least(intptr_t major, intptr_t minor, intptr_t patch) {
    return platform_version_at_least(PLATFORM_MACOS, major, minor, patch);
}

// Zippered code checks the iOS release of Mac Catalyst as the variant; the process is a macOS process.
SWIPTERM_EXPORT bool os_or_variant_version_at_least(
    intptr_t major, intptr_t minor, intptr_t patch, intptr_t variant_major, intptr_t variant_minor,
    intptr_t variant_patch) __asm__("_$ss042_stdlib_isOSVersionAtLeastOrVariantVersiondE0yBi1_Bw_BwBwBwBwBwtF");

bool os_or_variant_version_at_least(intptr_t major, intptr_t minor, intptr_t patch, intptr_t variant_major,
                                    intptr_t variant_minor, intptr_t variant_patch) {
    (void)variant_major, (void)variant_minor, (void)variant_patch;
    return os_version_at_least(major, minor, patch);
}

SWIPTERM_EXPORT bool
variant_os_version_at_least(intptr_t major, intptr_t minor,
                            intptr_t patch) __asm__("_$ss33_stdlib_isVariantOSVersionAtLeastyBi1_Bw_BwBwtF");

bool variant_os_version_at_least(intptr_t major, intptr_t minor, intptr_t patch) {
    return platform_version_at_least(PLATFORM_MACCATALYST, major, minor, patch);
}
