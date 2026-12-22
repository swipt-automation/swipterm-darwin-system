#include <err.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    static const char selector[] = "/private/var/select/sh";
    const char *shell = "/bin/bash";
    char path[PATH_MAX];
    if (realpath(selector, path) != NULL) {
        if (!strcmp(path, "/bin/bash") || !strcmp(path, "/bin/dash") || !strcmp(path, "/bin/zsh")) {
            shell = path;
        } else {
            warnx("Unrecognized shell referenced in %s: %s", selector, path);
        }
    }
    execv(shell, argv);
    err(1, "Failed to exec %s as variant for /bin/sh", shell);
}
