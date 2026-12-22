#pragma once

#include "swipterm.h"

#include <string.h>

// The host can append "Users" to the backing directory of "/" even though
// the guest mounts "/Users" elsewhere. Only reconsider a hidden result,
// and only if it is a child of a visible base in the container.
static inline bool hidden_path(const char *child, char guest[PATH_MAX]) {
    if (child == nullptr || child[0] != '/') {
        return false;
    }
    // The mount lookup expects a canonical path. A leading slash in
    // the appended component can leave two separators at the boundary.
    if (strstr(child, "//") == nullptr && strstr(child, "/./") == nullptr) {
        return !swipterm_path_to_guest(child, guest);
    }
    char path[PATH_MAX];
    size_t used = 0;
    while (*child != '\0') {
        if (child[0] == '/' && child[1] == '/') {
            ++child;
        } else if (child[0] == '/' && child[1] == '.' && child[2] == '/') {
            child += 2;
        } else if (used + 1 < sizeof(path)) {
            path[used++] = *child++;
        } else {
            return false;
        }
    }
    path[used] = '\0';
    return !swipterm_path_to_guest(path, guest);
}

static inline bool appended_path(const char *parent, const char *child, char guest[PATH_MAX], char host[PATH_MAX]) {
    if (parent == nullptr || parent[0] != '/') {
        return false;
    }
    size_t length = strlen(parent);
    if (strncmp(child, parent, length) != 0 || child[length] != '/' || !swipterm_path_to_guest(parent, guest)) {
        return false;
    }
    const char *suffix = child + length;
    if (strcmp(guest, "/") == 0) {
        ++suffix;
    }
    return strlcat(guest, suffix, PATH_MAX) < PATH_MAX && swipterm_path_to_host(guest, host, false) &&
           strcmp(host, child) != 0;
}
