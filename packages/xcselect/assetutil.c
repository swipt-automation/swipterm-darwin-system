// assetutil carries its own copy of CoreUI, and every platform of Xcode has the same program as macOS.

#include "xcselect_private.h"

#include <err.h>
#include <limits.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    (void)argc;
    char path[PATH_MAX];
    bool from_environment, command_line_tools, is_default;
    if (!xcselect_get_developer_dir_path(path, sizeof(path), &from_environment, &command_line_tools, &is_default)) {
        xcselect_trigger_install_request("assetutil");
        errx(1, "no developer tools selected. Run 'swipterm xcode install' or 'swipterm xcode list'.");
    }
    strlcat(path, "/Platforms/iPhoneOS.platform/usr/bin/assetutil", sizeof(path));
    execv(path, argv);
    err(1, "%s", path);
}
