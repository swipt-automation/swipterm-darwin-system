#pragma once

#include <stdbool.h>
#include <limits.h>

// Moves a file or a directory with its content, to another volume if necessary. Replaces a file at the target, but not
// a directory. Failure sets errno.
bool move_file(const char *source, const char *target);

// Moves the content of the directory `source` into the directory `target`. Directories that exist in both keep what
// they have and the attributes they have in the target. Whatever else is in the way of a file gives way to it.
// Unless `follow_links` is set, a symbolic link is in the way of a directory even if it leads to another one.
// Failure sets errno and writes the path to `failed`.
bool merge_directory(const char *source, const char *target, bool follow_links, char failed[PATH_MAX]);
