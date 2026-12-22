// xcode-select, xcrun and the developer tool commands of /usr/bin, which macOS implements with libxcselect: one
// program, dispatching on the name it runs as.

#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

static const char link_path[] = "/var/db/xcode_select_link";
static const char *const default_directories[] = {
    "/Applications/Xcode.app/Contents/Developer",
    "/Library/Developer/CommandLineTools",
};

static bool is_directory(const char *path) {
    struct stat info;
    return stat(path, &info) == 0 && S_ISDIR(info.st_mode);
}

// An Xcode bundle stands for its Contents/Developer directory.
static bool developer_path(const char *path, char out[PATH_MAX]) {
    char contents[PATH_MAX];
    if (snprintf(contents, sizeof(contents), "%s/Contents/Developer", path) < (int)sizeof(contents) &&
        is_directory(contents)) {
        return realpath(contents, out) != nullptr;
    }
    return is_directory(path) && realpath(path, out) != nullptr;
}

typedef enum {
    NO_DEVELOPER_DIRECTORY,
    DEVELOPER_ENVIRONMENT,
    DEVELOPER_SELECTION,
    DEVELOPER_DEFAULT,
} developer_source;

static developer_source developer_directory(char out[PATH_MAX]) {
    const char *environment = getenv("DEVELOPER_DIR");
    if (environment != nullptr && environment[0] != '\0') {
        return developer_path(environment, out) ? DEVELOPER_ENVIRONMENT : NO_DEVELOPER_DIRECTORY;
    }
    char target[PATH_MAX];
    ssize_t length = readlink(link_path, target, sizeof(target) - 1);
    if (length > 0) {
        target[length] = '\0';
        return developer_path(target, out) ? DEVELOPER_SELECTION : NO_DEVELOPER_DIRECTORY;
    }
    for (size_t index = 0; index < sizeof(default_directories) / sizeof(default_directories[0]); ++index) {
        if (developer_path(default_directories[index], out)) {
            return DEVELOPER_DEFAULT;
        }
    }
    return NO_DEVELOPER_DIRECTORY;
}

#ifdef XCSELECT_LIBRARY

bool xcselect_get_developer_dir_path(char *path, size_t size, bool *from_environment, bool *command_line_tools,
                                     bool *from_default) {
    char directory[PATH_MAX];
    developer_source source = developer_directory(directory);
    if (source == NO_DEVELOPER_DIRECTORY) {
        return false;
    }
    if (from_environment) {
        *from_environment = source == DEVELOPER_ENVIRONMENT;
    }
    if (command_line_tools) {
        *command_line_tools = strcmp(directory, "/Library/Developer/CommandLineTools") == 0;
    }
    if (from_default) {
        *from_default = source == DEVELOPER_DEFAULT;
    }
    strlcpy(path, directory, size);
    return true;
}

#endif

static const char no_tools_message[] =
    "xcode-select: note: No developer tools were found. Import Xcode or the Command Line Tools, or use `sudo "
    "xcode-select --switch path/to/Xcode.app` to select developer tools in a non-default location.\n";

// Both Xcode and Command Line Tools provide the lookup implementation in the selected developer directory.
_Noreturn void xcselect_invoke_xcrun(const char *tool, int argc, char *const argv[], bool) {
    char developer[PATH_MAX];
    developer_source source = developer_directory(developer);
    if (source == NO_DEVELOPER_DIRECTORY) {
        fputs(no_tools_message, stderr);
        exit(1);
    }
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/usr/lib/libxcrun.dylib", developer);
    if (access(path, F_OK) != 0) {
        fprintf(stderr, "xcrun: error: invalid %s path (%s), missing xcrun at: %s/usr/bin/xcrun\n",
                source == DEVELOPER_ENVIRONMENT ? "DEVELOPER_DIR" : "active developer", developer, developer);
        exit(1);
    }
    void *library = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
    void (*run)(const char *, int, char *const *, const char *) = library ? dlsym(library, "xcrun_main") : nullptr;
    if (!run) {
        fprintf(stderr, "xcrun: error: unable to load libxcrun (%s).\n", dlerror());
        exit(1);
    }
    run(tool, argc, argv, developer);
    abort();
}

#ifndef XCSELECT_LIBRARY

static int xcode_select_main(int argc, char **argv) {
    const char *option = argc > 1 ? argv[1] : "-h";
    option += option[0] == '-' && option[1] == '-' ? 2 : option[0] == '-' ? 1 : 0;
    if (strcmp(option, "p") == 0 || strcmp(option, "print-path") == 0) {
        char developer[PATH_MAX];
        if (!developer_directory(developer)) {
            fputs("xcode-select: error: unable to get active developer directory. Use `sudo xcode-select --switch "
                  "path/to/Xcode.app` to set one (or see `man xcode-select`)\n",
                  stderr);
            return 2;
        }
        puts(developer);
        return 0;
    }
    if (strcmp(option, "s") == 0 || strcmp(option, "switch") == 0 || strcmp(option, "r") == 0 ||
        strcmp(option, "reset") == 0) {
        bool reset = option[0] == 'r';
        if (geteuid() != 0) {
            fprintf(stderr, "xcode-select: error: --%s must be run as root (e.g. `sudo xcode-select --%s%s`).\n",
                    reset ? "reset" : "switch", reset ? "reset" : "switch", reset ? "" : " <xcode_folder_path>");
            return 1;
        }
        if (reset) {
            if (unlink(link_path) != 0 && errno != ENOENT) {
                fprintf(stderr, "xcode-select: error: %s: %s\n", link_path, strerror(errno));
                return 1;
            }
            return 0;
        }
        char developer[PATH_MAX];
        if (argc < 3 || !developer_path(argv[2], developer)) {
            fprintf(stderr, "xcode-select: error: invalid developer directory '%s'\n", argc < 3 ? "" : argv[2]);
            return 1;
        }
        char temporary[PATH_MAX];
        snprintf(temporary, sizeof(temporary), "%s.%d", link_path, getpid());
        if (symlink(developer, temporary) != 0 || rename(temporary, link_path) != 0) {
            fprintf(stderr, "xcode-select: error: %s: %s\n", link_path, strerror(errno));
            unlink(temporary);
            return 1;
        }
        return 0;
    }
    if (strcmp(option, "install") == 0) {
        fputs("xcode-select: error: developer tools cannot be installed from the command line here; import Xcode or "
              "the Command Line Tools instead.\n",
              stderr);
        return 1;
    }
    if (strcmp(option, "v") == 0 || strcmp(option, "version") == 0) {
        puts("xcode-select version 2412.");
        return 0;
    }
    FILE *stream = strcmp(option, "h") == 0 || strcmp(option, "help") == 0 ? stdout : stderr;
    fputs("Usage: xcode-select [options]\n\n"
          "Print or change the path to the active developer directory. This directory\n"
          "controls which tools are used for the Xcode command line tools (for example,\n"
          "xcodebuild) as well as the BSD development commands (such as cc and make).\n\n"
          "Options:\n"
          "  -h, --help                  print this help message and exit\n"
          "  -p, --print-path            print the path of the active developer directory\n"
          "  -s <path>, --switch <path>  set the path for the active developer directory\n"
          "  --install                   open a dialog for installation of the command line developer tools\n"
          "  -v, --version               print the xcode-select version\n"
          "  -r, --reset                 reset to the default command line tools path\n",
          stream);
    return stream == stdout ? 0 : 1;
}

int main(int argc, char **argv) {
    const char *name = getprogname();
    if (*name == '-') {
        name++;
    }
    if (strcmp(name, "xcode-select") == 0) {
        return xcode_select_main(argc, argv);
    }
    xcselect_invoke_xcrun(strcasecmp(name, "xcrun") == 0 ? nullptr : name, argc - 1, argv + 1, false);
}
#endif
