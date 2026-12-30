#pragma once

#include <stdbool.h>
#include <sys/stat.h>
#include "payload.h"

typedef struct {
    // The directory whose files go into the payload.
    const char *root;
    // The only item of the root to pack. Packs all without it.
    const char *item;
    payload_encoding encoding;
    // Whether the root only stands for the place where its items go, as it does with an item.
    bool partial;
    // Tells which paths relative to the root to leave out with everything below them.
    bool (^exclude)(const char *path);
    // Whether a file of any size fits, as entries with the same path that follow one another.
    bool segments;
    // The files belong to root otherwise.
    bool preserve_owner;
    // Whether files of the current user belong to root even so.
    bool replace_user;
    // Whether to follow each file that has extended attributes with a file that has them in AppleDouble format.
    bool attributes;
    // Receives each file with its path relative to the root, which is empty for the root itself. A file with extended
    // attributes has the status of the file that they belong to.
    void (^visit)(const char *path, const struct stat *info, bool attributes);
} packing;

// Writes a payload. Returns the reason of a failure, for the caller to free.
char *payload_pack(int output, const packing *options);
