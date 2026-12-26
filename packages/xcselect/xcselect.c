#include "xcselect_private.h"

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default")))

static const char command_line_tools_path[] = "/Library/Developer/CommandLineTools";

// MARK: - Paths

static bool is_directory(const char *path) {
    struct stat info;
    return stat(path, &info) == 0 && S_ISDIR(info.st_mode);
}

static void path_join(char path[PATH_MAX], const char *directory, const char *name) {
    size_t length = strlen(directory);
    snprintf(path, PATH_MAX, "%s%s%s", directory, length > 0 && directory[length - 1] == '/' ? "" : "/", name);
}

static bool contains(const char *directory, const char *name) {
    char path[PATH_MAX];
    path_join(path, directory, name);
    return access(path, F_OK) == 0;
}

static bool contains_xcrun(const char *directory) {
    return contains(directory, "usr/lib/libxcrun.dylib") || contains(directory, "usr/bin/xcrun");
}

static bool is_command_line_tools(const char *directory) {
    const char *name = strrchr(directory, '/');
    return name != nullptr && strcmp(name + 1, "CommandLineTools") == 0;
}

static void remove_trailing_slashes(char *path) {
    for (size_t length = strlen(path); length > 1 && path[length - 1] == '/'; --length) {
        path[length - 1] = '\0';
    }
}

EXPORT bool xcselect_find_developer_contents_from_path(const char *path, char *contents, int size,
                                                       bool *command_line_tools) {
    char directory[PATH_MAX], candidate[PATH_MAX];
    if (path[0] == '/') {
        strlcpy(directory, path, sizeof(directory));
    } else {
        char current[PATH_MAX];
        path_join(directory, getcwd(current, sizeof(current)) ?: "", path);
    }
    remove_trailing_slashes(directory);

    bool root = strcmp(directory, "/") == 0;
    if (root || is_command_line_tools(directory)) {
        strlcpy(contents, root ? command_line_tools_path : directory, (size_t)size);
        *command_line_tools = contains_xcrun(contents);
        return *command_line_tools;
    }
    path_join(candidate, directory, "Contents/Developer");
    if (!is_directory(candidate)) {
        if (contains_xcrun(directory)) {
            strlcpy(candidate, directory, sizeof(candidate));
        } else {
            path_join(candidate, directory, "Xcode.app/Contents/Developer");
        }
    }
    strlcpy(contents, candidate, (size_t)size);
    *command_line_tools = false;
    return is_directory(candidate);
}

EXPORT bool xcselect_get_developer_dir_path(char *path, int size, bool *from_environment, bool *command_line_tools,
                                            bool *from_default) {
    *from_environment = false;
    *command_line_tools = false;
    *from_default = false;

    const char *environment = getenv("DEVELOPER_DIR");
    if (environment != nullptr && environment[0] != '\0') {
        *from_environment = true;
        if (!xcselect_find_developer_contents_from_path(environment, path, size, command_line_tools)) {
            strlcpy(path, environment, (size_t)size);
        } else if (strcmp(path, environment) != 0) {
            setenv("DEVELOPER_DIR", path, 1);
        }
        return true;
    }

    static const char *const links[] = {"/var/select/developer_dir", "/var/db/xcode_select_link"};
    for (size_t index = 0; index < sizeof(links) / sizeof(links[0]); ++index) {
        ssize_t length = readlink(links[index], path, (size_t)size - 1);
        if (length > 0) {
            path[length] = '\0';
            if (is_directory(path)) {
                *command_line_tools = is_command_line_tools(path);
                return true;
            }
        } else if (errno == EACCES) {
            fprintf(stderr, "xcode-select: error: invalid permissions for data link at '%s'\n", links[index]);
            return false;
        } else if (errno != ENOENT) {
            fprintf(stderr, "xcode-select: error: unable to read data link at '%s', expected symbolic link (%s)\n",
                    links[index], strerror(errno));
            return false;
        }
    }

    *from_default = true;
    FILE *automatic = fopen("/var/select/default_developer_dir", "r");
    if (automatic) {
        bool found = fgets(path, size, automatic) && contains_xcrun(path);
        fclose(automatic);
        if (found) {
            return true;
        }
    }
    static const char *const defaults[] = {
        "/Applications/Xcode.app/Contents/Developer",
        command_line_tools_path,
        "/Applications/Xcode-beta.app/Contents/Developer",
    };
    for (size_t index = 0; index < sizeof(defaults) / sizeof(defaults[0]); ++index) {
        if (contains(defaults[index], "usr/lib/libxcrun.dylib")) {
            strlcpy(path, defaults[index], (size_t)size);
            *command_line_tools = defaults[index] == command_line_tools_path;
            return true;
        }
    }
    return false;
}

EXPORT bool xcselect_developer_dir_matches_path(const char *developer, const char *path) {
    char directory[PATH_MAX];
    if (developer != nullptr) {
        strlcpy(directory, developer, sizeof(directory));
    } else {
        bool from_environment, command_line_tools, from_default;
        if (!xcselect_get_developer_dir_path(directory, sizeof(directory), &from_environment, &command_line_tools,
                                             &from_default)) {
            return false;
        }
    }
    remove_trailing_slashes(directory);
    static const char suffix[] = "/Contents/Developer";
    size_t length = strlen(directory);
    if (length > strlen(".app") + strlen(suffix) &&
        strncmp(directory + length - strlen(suffix) - strlen(".app"), ".app", strlen(".app")) == 0 &&
        strcmp(directory + length - strlen(suffix), suffix) == 0) {
        length -= strlen(suffix);
    }
    return length > 0 && path != nullptr && strncmp(directory, path, length) == 0;
}

// MARK: - Information

EXPORT const char *xcselect_get_version(void) {
    return "2418";
}

EXPORT bool xcselect_bundle_is_developer_tool(const char *identifier) {
    static const char *const identifiers[] = {
        "com.apple.dt.Xcode",
        "com.apple.dt.SourceEdit",
        "com.apple.iphonesimulator",
        "com.apple.dt.Instruments",
        "com.apple.FileMerge",
        "com.apple.itunes.connect.ApplicationLoader",
        "com.apple.AccessibilityInspector",
        "com.apple.RealityComposer",
        "com.apple.RealityComposerPro",
    };
    for (size_t index = 0; identifier != nullptr && index < sizeof(identifiers) / sizeof(identifiers[0]); ++index) {
        if (strcmp(identifier, identifiers[index]) == 0) {
            return true;
        }
    }
    return false;
}

typedef struct {
    char *latest;
    int latest_version[2];
    char *matching;
} host_sdks;

static void find_host_sdks(host_sdks *sdks, const char *directory, int host_version) {
    DIR *entries = opendir(directory);
    if (entries == nullptr) {
        return;
    }
    for (struct dirent *entry; (entry = readdir(entries)) != nullptr;) {
        int version[2] = {0, 0};
        char path[PATH_MAX];
        path_join(path, directory, entry->d_name);
        if (!contains(path, "usr/include/sys/cdefs.h")) {
            continue;
        }
        sscanf(entry->d_name, "MacOSX%d.%d", &version[0], &version[1]);
        if (sdks->latest == nullptr || version[0] > sdks->latest_version[0] ||
            (version[0] == sdks->latest_version[0] && version[1] > sdks->latest_version[1])) {
            free(sdks->latest);
            sdks->latest = strdup(path);
            memcpy(sdks->latest_version, version, sizeof(version));
        }
        if (sdks->matching == nullptr && version[0] == host_version) {
            sdks->matching = strdup(path);
        }
    }
    closedir(entries);
}

EXPORT errno_t xcselect_host_sdk_path(xcselect_host_sdk_policy_t policy, char **path) {
    if (path == nullptr || policy < XCSELECT_HOST_SDK_POLICY_MATCHING_PREFERRED ||
        policy > XCSELECT_HOST_SDK_POLICY_LATEST) {
        return EINVAL;
    }
    char version[32] = "";
    size_t size = sizeof(version);
    sysctlbyname("kern.osproductversion", version, &size, nullptr, 0);
    int host_version = atoi(version);

    host_sdks sdks = {};
    char developer[PATH_MAX], directory[PATH_MAX];
    bool from_environment, command_line_tools, from_default;
    if (xcselect_get_developer_dir_path(developer, sizeof(developer), &from_environment, &command_line_tools,
                                        &from_default) &&
        !command_line_tools && !from_default) {
        path_join(directory, developer, "Platforms/MacOSX.platform/Developer/SDKs");
        find_host_sdks(&sdks, directory, host_version);
    }
    path_join(directory, command_line_tools_path, "SDKs");
    find_host_sdks(&sdks, directory, host_version);

    bool matching = policy == XCSELECT_HOST_SDK_POLICY_MATCHING_ONLY ||
                    (policy == XCSELECT_HOST_SDK_POLICY_MATCHING_PREFERRED && sdks.matching != nullptr);
    *path = matching ? sdks.matching : sdks.latest;
    free(matching ? sdks.latest : sdks.matching);
    return *path == nullptr ? ENOENT : 0;
}

// MARK: - Manuals

struct xcselect_manpaths {
    char **paths;
    uint32_t count;
};

static void manpaths_append(xcselect_manpaths *manpaths, const char *path) {
    manpaths->paths = reallocf(manpaths->paths, (manpaths->count + 1) * sizeof(char *));
    manpaths->paths[manpaths->count++] = strdup(path);
}

EXPORT xcselect_manpaths *xcselect_get_manpaths(const char *sdk) {
    char developer[PATH_MAX], path[PATH_MAX];
    bool from_environment, command_line_tools, from_default;
    if (!xcselect_get_developer_dir_path(developer, sizeof(developer), &from_environment, &command_line_tools,
                                         &from_default)) {
        return nullptr;
    }
    xcselect_manpaths *manpaths = calloc(1, sizeof(*manpaths));
    path_join(path, developer, "usr/lib/libxcrun.dylib");
    if (access(path, F_OK) == 0) {
        void *library = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
        if (library == nullptr) {
            fprintf(stderr, "%s: error: unable to load libxcrun (%s).\n", getprogname(), dlerror());
            free(manpaths);
            return nullptr;
        }
        void (*iterate)(const char *, const char *, void (^)(const char *)) = dlsym(library, "xcrun_iter_manpaths");
        if (iterate != nullptr) {
            iterate(developer, sdk, ^(const char *manpath) { manpaths_append(manpaths, manpath); });
            return manpaths;
        }
    }
    static const char *const directories[] = {
        "usr/share/man",
        "usr/llvm-gcc-4.2/share/man",
        "Toolchains/XcodeDefault.xctoolchain/usr/share/man",
    };
    for (size_t index = 0; index < sizeof(directories) / sizeof(directories[0]); ++index) {
        path_join(path, developer, directories[index]);
        manpaths_append(manpaths, path);
    }
    return manpaths;
}

EXPORT uint32_t xcselect_manpaths_get_num_paths(xcselect_manpaths *manpaths) {
    return manpaths->count;
}

EXPORT const char *xcselect_manpaths_get_path(xcselect_manpaths *manpaths, uint32_t index) {
    return index < manpaths->count ? manpaths->paths[index] : nullptr;
}

EXPORT void xcselect_manpaths_free(xcselect_manpaths *manpaths) {
    for (uint32_t index = 0; index < manpaths->count; ++index) {
        free(manpaths->paths[index]);
    }
    free(manpaths->paths);
    free(manpaths);
}

// MARK: - xcrun

EXPORT bool xcselect_trigger_install_request(const char *tool) {
    return request_install("xcode", tool ?: "xcrun");
}

static char **prepend_arguments(const char *program, const char *tool, int argc, char *const argv[]) {
    char **arguments = calloc((size_t)argc + 3, sizeof(char *));
    size_t count = 0;
    arguments[count++] = (char *)program;
    if (tool != nullptr) {
        arguments[count++] = (char *)tool;
    }
    memcpy(arguments + count, argv, (size_t)argc * sizeof(char *));
    return arguments;
}

_Noreturn static void run_without_developer_directory(const char *tool, int argc, char *const argv[]) {
    static const char *const directories[] = {"/usr/libexec/DeveloperTools", "/usr/local/bin"};
    for (size_t index = 0; tool != nullptr && index < sizeof(directories) / sizeof(directories[0]); ++index) {
        char path[PATH_MAX];
        path_join(path, directories[index], tool);
        if (access(path, F_OK) == 0) {
            execv(path, prepend_arguments(path, nullptr, argc, argv));
            fprintf(stderr, "xcrun: error: unable to exec %s (%s).\n", path, strerror(errno));
            exit(1);
        }
    }
    fprintf(stderr, "%s: no developer tools selected. Run 'swipterm xcode install' or 'swipterm xcode list'.\n",
            tool ?: "xcrun");
    xcselect_trigger_install_request(tool);
    exit(1);
}

_Noreturn static void run_library(const char *path, const char *tool, int argc, char *const argv[],
                                  const char *developer) {
    void *library = dlopen(path, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
    if (library == nullptr) {
        fprintf(stderr, "xcrun: error: unable to load libxcrun (%s).\n", dlerror());
        exit(1);
    }
    void (*run)(const char *, int, char *const *, const char *) = dlsym(library, "xcrun_main");
    if (run == nullptr) {
        fprintf(stderr, "xcrun: error: unable to resolve xcrun_main (%s).\n", dlerror());
        exit(1);
    }
    if (strcmp(getprogname(), "xcrun") != 0) {
        void (*set_handler)(void (^)(const char *)) = dlsym(library, "xcrun_set_unknown_utility_handler");
        if (set_handler != nullptr) {
            set_handler(^(const char *name) {
                fprintf(stderr,
                        "xcode-select: '%s' is unavailable in the active developer directory. "
                        "Run 'swipterm xcode list'.\n",
                        name);
            });
        }
    }
    run(tool, argc, argv, developer);
    fputs("xcrun: error: unexpected exit from xcrun_main", stderr);
    exit(1);
}

EXPORT _Noreturn void xcselect_invoke_xcrun(const char *tool, int argc, char *const argv[], bool requires_xcode) {
    char developer[PATH_MAX], path[PATH_MAX];
    bool from_environment, command_line_tools, from_default;
    if (!xcselect_get_developer_dir_path(developer, sizeof(developer), &from_environment, &command_line_tools,
                                         &from_default)) {
        run_without_developer_directory(tool, argc, argv);
    }
    if (requires_xcode && command_line_tools) {
        fprintf(stderr,
                "xcode-select: error: tool '%s' requires Xcode, but active developer directory '%s' is a command line "
                "tools instance\n",
                tool, developer);
        exit(1);
    }
    if (tool != nullptr) {
        unsetenv("xcrun_log");
    }

    path_join(path, developer, "usr/lib/libxcrun.dylib");
    if (access(path, F_OK) == 0) {
        run_library(path, tool, argc, argv, developer);
    }
    path_join(path, developer, "usr/bin/xcrun");
    struct stat own, selected;
    if (stat("/usr/bin/xcrun", &own) == 0 && stat(path, &selected) == 0 && own.st_dev == selected.st_dev &&
        own.st_ino == selected.st_ino) {
        fprintf(stderr, "xcode-select: error: malformed developer path (\"%s\")\n", developer);
        exit(1);
    }
    execv(path, prepend_arguments(path, tool, argc, argv));
    int error = errno;
    if (error != ENOENT) {
        fprintf(stderr, "xcrun: error: unable to exec Xcode native xcrun (%s).\n", strerror(error));
    } else if (is_directory(developer)) {
        fprintf(stderr, "xcrun: error: invalid %s path (%s), missing xcrun at: %s\n",
                from_environment ? "DEVELOPER_DIR" : "active developer", developer, path);
    } else if (from_environment) {
        fprintf(stderr, "xcrun: error: missing DEVELOPER_DIR path: %s\n", developer);
    } else {
        fprintf(stderr,
                "xcrun: error: active developer path (\"%s\") does not exist\n"
                "Use `sudo xcode-select --switch path/to/Xcode.app` to specify the Xcode that you wish to use for "
                "command line developer tools, or use `xcode-select --install` to install the standalone command line "
                "developer tools.\nSee `man xcode-select` for more details.\n",
                developer);
    }
    exit(1);
}
