// The interface of macOS's libxcselect to its own commands, which the SDK's xcselect.h does not declare.
#pragma once

#include <limits.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <xcselect.h>

typedef struct xcselect_manpaths xcselect_manpaths;

bool xcselect_get_developer_dir_path(char *path, int size, bool *from_environment, bool *command_line_tools,
                                     bool *from_default);
bool xcselect_find_developer_contents_from_path(const char *path, char *contents, int size, bool *command_line_tools);
bool xcselect_developer_dir_matches_path(const char *developer, const char *path);
bool xcselect_bundle_is_developer_tool(const char *identifier);
const char *xcselect_get_version(void);
bool xcselect_trigger_install_request(const char *tool);
_Noreturn void xcselect_invoke_xcrun(const char *tool, int argc, char *const argv[], bool requires_xcode);

// `sdk` selects the SDK whose manuals come first, or is NULL.
xcselect_manpaths *xcselect_get_manpaths(const char *sdk);
uint32_t xcselect_manpaths_get_num_paths(xcselect_manpaths *paths);
const char *xcselect_manpaths_get_path(xcselect_manpaths *paths, uint32_t index);
void xcselect_manpaths_free(xcselect_manpaths *paths);

static inline const char *executable_name(void) {
    static char path[PATH_MAX];
    uint32_t size = sizeof(path);
    return _NSGetExecutablePath(path, &size) == 0 ? strrchr(path, '/') + 1 : getprogname();
}

bool request_install(const char *group, const char *tool);
