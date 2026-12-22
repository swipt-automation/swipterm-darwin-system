#pragma once

#include <limits.h>
#include <mach-o/dyld.h>
#include <string.h>

static const char *const bundle_extensions[] = {
    ".framework", ".bundle",    ".app",    ".xpc",  ".appex",    ".plugin",     ".xcplugin",
    ".ideplugin", ".dvtplugin", ".xctest", ".kext", ".spplugin", ".mdimporter", ".qlgenerator",
};

// The guest path of the innermost bundle that holds the image at the guest path `image`.
static bool image_bundle(uint32_t index, char bundle[PATH_MAX]) {
    const char *image = _dyld_get_image_name(index);
    if (image == nullptr) {
        return false;
    }
    strlcpy(bundle, image, PATH_MAX);
    for (char *slash = strrchr(bundle, '/'); slash != nullptr && slash != bundle; slash = strrchr(bundle, '/')) {
        *slash = '\0';
        size_t length = strlen(bundle);
        for (size_t index = 0; index < sizeof(bundle_extensions) / sizeof(bundle_extensions[0]); ++index) {
            size_t extension = strlen(bundle_extensions[index]);
            if (length > extension && strcmp(bundle + length - extension, bundle_extensions[index]) == 0) {
                const char *relative = image + length + 1;
                const char *file = strrchr(relative, '/');
                if (file == nullptr || (file - relative == 14 && !strncmp(relative, "Contents/MacOS", 14))) {
                    return true;
                }
                return !strncmp(relative, "Versions/", 9) && strchr(relative + 9, '/') == file;
            }
        }
    }
    return false;
}
