#include "xcselect_private.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// macOS keeps both links, and libxcselect reads them in this order.
static const char *const links[] = {"/var/select/developer_dir", "/var/db/xcode_select_link"};

typedef enum {
    VERSION = 1 << 0,
    PRINT_PATH = 1 << 1,
    SHOW_MANPATHS = 1 << 2,
    INSTALL = 1 << 3,
    RESET = 1 << 4,
} action;

static bool matches(const char *argument, const char *first, const char *second, const char *third) {
    return strcmp(argument, first) == 0 || strcmp(argument, second) == 0 || strcmp(argument, third) == 0;
}

_Noreturn static void usage(int status) {
    fprintf(stderr,
            "Usage: %s [options]\n\n"
            "Print or change the path to the active developer directory. This directory\n"
            "controls which tools are used for the Xcode command line tools (for example, \n"
            "xcodebuild) as well as the BSD development commands (such as cc and make).\n\n"
            "Options:\n"
            "  -h, --help                  print this help message and exit\n"
            "  -p, --print-path            print the path of the active developer directory\n"
            "  -s <path>, --switch <path>  set the path for the active developer directory\n"
            "  --install                   open the Xcode installation panel\n"
            "  -v, --version               print the xcode-select version\n"
            "  -r, --reset                 reset to the default command line tools path\n",
            getprogname());
    exit(status);
}

static bool remove_link(const char *path, const char *description) {
    if (unlink(path) == 0 || errno == ENOENT) {
        return true;
    }
    fprintf(stderr, "%s: error: unable to remove %s at '%s' (%s).\n", getprogname(), description, path,
            strerror(errno));
    return false;
}

static int switch_directory(const char *path) {
    char developer[PATH_MAX];
    bool command_line_tools = false;
    if (!xcselect_find_developer_contents_from_path(path, developer, sizeof(developer), &command_line_tools)) {
        fprintf(stderr, "%s: error: invalid developer directory '%s'\n", getprogname(), path);
        return 1;
    }
    if (geteuid() != 0) {
        fprintf(stderr, "%s: error: --switch must be run as root (e.g. `sudo %s --switch <xcode_folder_path>`).\n",
                getprogname(), getprogname());
        return 1;
    }
    umask(022);
    mkdir("/var/select", 0755);
    for (size_t index = 0; index < sizeof(links) / sizeof(links[0]); ++index) {
        if (!remove_link(links[index], "existing data link")) {
            return 2;
        }
        if (symlink(developer, links[index]) != 0) {
            fprintf(stderr, "%s: error: unable to create data link (%s).\n", getprogname(), strerror(errno));
            return 2;
        }
    }
    return 0;
}

static int reset_directory(void) {
    if (geteuid() != 0) {
        fprintf(stderr, "%s: error: --reset must be run as root (e.g. `sudo %s --reset`).\n", getprogname(),
                getprogname());
        return 1;
    }
    for (size_t index = 0; index < sizeof(links) / sizeof(links[0]); ++index) {
        if (!remove_link(links[index], "file")) {
            return 2;
        }
    }
    return 0;
}

static int print_directory(void) {
    char developer[PATH_MAX];
    bool from_environment, command_line_tools, from_default;
    if (!xcselect_get_developer_dir_path(developer, sizeof(developer), &from_environment, &command_line_tools,
                                         &from_default)) {
        fprintf(stderr,
                "%s: error: Unable to get active developer directory. Use `sudo xcode-select --switch "
                "path/to/Xcode.app` to set one (or see `man xcode-select`)\n",
                getprogname());
        return 2;
    }
    puts(developer);
    return 0;
}

static int print_manpaths(void) {
    xcselect_manpaths *manpaths = xcselect_get_manpaths(nullptr);
    if (manpaths == nullptr) {
        fprintf(stderr, "%s: error: unable to get manpaths\n", getprogname());
        return 1;
    }
    uint32_t count = xcselect_manpaths_get_num_paths(manpaths);
    for (uint32_t index = 0; index < count; ++index) {
        puts(xcselect_manpaths_get_path(manpaths, index));
    }
    xcselect_manpaths_free(manpaths);
    return 0;
}

static int install_tools(void) {
    if (access("/Library/Developer/CommandLineTools/usr/lib/libxcrun.dylib", F_OK) == 0) {
        fprintf(stderr,
                "%s: note: Command line tools are already installed. Use \"Software Update\" in System Settings or the "
                "softwareupdate command line interface to install updates\n",
                getprogname());
        return 1;
    }
    if (!xcselect_trigger_install_request("xcode-select")) {
        fputs("xcode-select: run 'swipterm xcode install' to install Xcode.\n", stderr);
        return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    unsigned actions = 0;
    bool help = false;
    const char *selected = nullptr;
    for (int index = 1; index < argc; ++index) {
        const char *argument = argv[index];
        if (matches(argument, "-h", "--help", "--help")) {
            help = true;
        } else if (matches(argument, "-v", "-version", "--version")) {
            actions |= VERSION;
        } else if (matches(argument, "-p", "-print-path", "--print-path")) {
            actions |= PRINT_PATH;
        } else if (strcmp(argument, "--show-manpaths") == 0) {
            actions |= SHOW_MANPATHS;
        } else if (strcmp(argument, "--install") == 0) {
            actions |= INSTALL;
        } else if (matches(argument, "-r", "--reset", "--reset")) {
            actions |= RESET;
        } else if (!matches(argument, "-s", "-switch", "--switch")) {
            fprintf(stderr, "%s: error: invalid argument '%s'\n", getprogname(), argument);
            usage(1);
        } else if (++index == argc) {
            fprintf(stderr, "%s: error: missing argument to '%s'\n", getprogname(), argument);
            usage(1);
        } else {
            selected = argv[index];
        }
    }
    if (__builtin_popcount(actions) > 1) {
        fputs("xcode-select: error: cannot execute multiple actions\n", stderr);
        usage(1);
    }
    if (help) {
        usage(0);
    }
    switch (actions) {
    case VERSION:
        printf("%s version %s.\n", getprogname(), xcselect_get_version());
        return 0;
    case PRINT_PATH:
        return print_directory();
    case SHOW_MANPATHS:
        return print_manpaths();
    case INSTALL:
        return install_tools();
    }
    if (selected != nullptr) {
        return switch_directory(selected);
    }
    if (actions == RESET) {
        return reset_directory();
    }
    fputs("xcode-select: error: no command option given\n", stderr);
    usage(1);
}
