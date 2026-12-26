#include "xcselect_private.h"

#include <crt_externs.h>
#include <errno.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

bool request_install(const char *group, const char *tool) {
    if (!getenv("TERM_SESSION_ID") || getenv("SSH_CONNECTION") || getenv("SSH_TTY") || getenv("CI") ||
        !isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO) || !isatty(STDERR_FILENO) ||
        tcgetpgrp(STDIN_FILENO) != getpgrp()) {
        return false;
    }
    char *args[] = {"/usr/local/libexec/swipterm-tool", (char *)group, (char *)tool, nullptr};
    pid_t pid;
    if (posix_spawn(&pid, args[0], nullptr, nullptr, args, *_NSGetEnviron())) {
        return false;
    }
    int status;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return false;
        }
    }
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}
