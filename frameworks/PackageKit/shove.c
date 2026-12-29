#include "shove.h"

#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <removefile.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

static bool copy_file(const char *source, const char *target) {
    return clonefile(source, target, CLONE_NOFOLLOW) == 0 ||
           (errno != EEXIST &&
            copyfile(source, target, nullptr, COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW) == 0);
}

bool move_file(const char *source, const char *target) {
    if (rename(source, target) == 0) {
        return true;
    }
    if (errno != EXDEV) {
        return false;
    }
    // Replace the target at once even though the content comes from another volume.
    char staged[PATH_MAX];
    if (snprintf(staged, sizeof(staged), "%s.%d.installing", target, getpid()) >= (int)sizeof(staged)) {
        errno = ENAMETOOLONG;
        return false;
    }
    if (!copy_file(source, staged) || rename(staged, target) != 0) {
        int code = errno;
        removefile(staged, nullptr, REMOVEFILE_RECURSIVE);
        errno = code;
        return false;
    }
    return removefile(source, nullptr, REMOVEFILE_RECURSIVE) == 0;
}

// Renames a file that is in the way to "name 1" or the next number that is free.
static bool move_aside(const char *path) {
    for (int number = 1;; ++number) {
        char aside[PATH_MAX];
        if (snprintf(aside, sizeof(aside), "%s %d", path, number) >= (int)sizeof(aside)) {
            errno = ENAMETOOLONG;
            return false;
        }
        if (renamex_np(path, aside, RENAME_EXCL) == 0) {
            return true;
        }
        if (errno != EEXIST) {
            return false;
        }
    }
}

static bool shove_file(const char *source, const char *target) {
    struct stat existing;
    if (lstat(target, &existing) == 0 && S_ISDIR(existing.st_mode) && rmdir(target) != 0 &&
        (errno != ENOTEMPTY || !move_aside(target))) {
        return false;
    }
    return move_file(source, target);
}

static bool is_directory(const char *path, bool follow_links) {
    struct stat info;
    return (follow_links ? stat(path, &info) : lstat(path, &info)) == 0 && S_ISDIR(info.st_mode);
}

static bool shove(const char *source, const char *target, bool follow_links, char failed[PATH_MAX]) {
    bool moved;
    if (!is_directory(source, false)) {
        moved = shove_file(source, target);
    } else if (!is_directory(target, follow_links)) {
        moved = (unlink(target) == 0 || errno == ENOENT) && move_file(source, target);
    } else if (rename(source, target) == 0) {
        // The target was empty.
        moved = true;
    } else {
        return merge_directory(source, target, follow_links, failed);
    }
    if (!moved) {
        strlcpy(failed, target, PATH_MAX);
    }
    return moved;
}

bool merge_directory(const char *source, const char *target, bool follow_links, char failed[PATH_MAX]) {
    struct dirent **entries;
    int count = scandir(source, &entries, nullptr, nullptr);
    if (count < 0) {
        strlcpy(failed, source, PATH_MAX);
        return false;
    }
    bool merged = true;
    for (int index = 0; index < count; ++index) {
        const char *name = entries[index]->d_name;
        if (merged && strcmp(name, ".") != 0 && strcmp(name, "..") != 0) {
            char from[PATH_MAX], to[PATH_MAX];
            snprintf(from, sizeof(from), "%s/%s", source, name);
            snprintf(to, sizeof(to), "%s/%s", target, name);
            merged = shove(from, to, follow_links, failed);
        }
        free(entries[index]);
    }
    int code = errno;
    free(entries);
    errno = code;
    return merged;
}
