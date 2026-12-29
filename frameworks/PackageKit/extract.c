#include "payload.h"

#include <archive.h>
#include <archive_entry.h>
#include <copyfile.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
    payload *payload;
    void (^progress)(uint64_t size);
    uint64_t size;
} source;

static la_ssize_t source_read(struct archive *reader, void *context, const void **bytes) {
    source *source = context;
    ssize_t size = payload_next(source->payload, bytes);
    if (size < 0) {
        archive_set_error(reader, EINVAL, "Damaged archive payload");
    } else if (source->progress) {
        source->size += (uint64_t)size;
        source->progress(source->size);
    }
    return size;
}

// Reads the cpio archive in a payload and closes it.
static char *read_entries(payload *payload, void (^progress)(uint64_t size),
                          int (^action)(struct archive *reader, struct archive_entry *entry)) {
    source source = {.payload = payload, .progress = progress};
    struct archive *reader = archive_read_new();
    archive_read_support_filter_gzip(reader);
    archive_read_support_filter_bzip2(reader);
    archive_read_support_format_cpio(reader);
    int status = archive_read_open(reader, &source, nullptr, source_read, nullptr);
    while (status == ARCHIVE_OK) {
        struct archive_entry *entry;
        status = archive_read_next_header(reader, &entry);
        if (status == ARCHIVE_OK) {
            status = action(reader, entry);
        }
    }
    char *reason = status == ARCHIVE_EOF ? nullptr : strdup(archive_error_string(reader));
    archive_read_free(reader);
    // The checksum covers what follows the last file as well.
    const void *rest;
    ssize_t size;
    while (!reason && (size = payload_next(payload, &rest)) != 0) {
        if (size < 0) {
            break;
        }
    }
    if (!payload_close(payload) && !reason) {
        reason = strdup("The archive does not match its checksum");
    }
    return reason;
}

char *payload_list(payload *payload, void (^action)(const char *path)) {
    return read_entries(payload, nullptr, ^(struct archive *reader, struct archive_entry *entry) {
        (void)reader;
        action(archive_entry_pathname(entry));
        return ARCHIVE_OK;
    });
}

static const char *relative_path(const char *path) {
    while (path[0] == '/' || (path[0] == '.' && (path[1] == '/' || path[1] == '\0'))) {
        ++path;
    }
    return path;
}

// The files in AppleDouble format next to the file whose extended attributes they have.
typedef struct {
    char **paths;
    size_t count;
} sidecars;

static const char *file_name(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static bool is_sidecar(const char *path) {
    return strncmp(file_name(path), "._", 2) == 0;
}

static char *sidecar_file(const char *path) {
    char *file;
    asprintf(&file, "%.*s%s", (int)(file_name(path) - path), path, file_name(path) + 2);
    return file;
}

static void apply_sidecars(sidecars *sidecars) {
    for (size_t index = 0; index < sidecars->count; ++index) {
        char *path = sidecars->paths[index];
        char *file = sidecar_file(path);
        struct stat info;
        if (lstat(file, &info) == 0 &&
            copyfile(path, file, nullptr,
                     COPYFILE_UNPACK | COPYFILE_XATTR | COPYFILE_ACL | COPYFILE_NOFOLLOW) == 0) {
            unlink(path);
        }
        free(file);
        free(path);
    }
    free(sidecars->paths);
}

static void set_path(struct archive_entry *entry, void (*set)(struct archive_entry *, const char *),
                     const char *directory, const char *path) {
    char *absolute;
    asprintf(&absolute, "%s/%s", directory, path);
    set(entry, absolute);
    free(absolute);
}

// A sidecar goes with its file.
static bool includes(const extraction *options, const char *path) {
    if (!options->includes) {
        return true;
    }
    if (!is_sidecar(path)) {
        return options->includes(path);
    }
    char *file = sidecar_file(path);
    bool included = options->includes(file);
    free(file);
    return included;
}

static int extract_entry(struct archive *reader, struct archive *writer, struct archive_entry *entry,
                         const extraction *options, sidecars *sidecars) {
    const char *path = relative_path(archive_entry_pathname(entry));
    if (path[0] == '\0' || !includes(options, path)) {
        return ARCHIVE_OK;
    }
    const char *hardlink = archive_entry_hardlink(entry);
    if (hardlink) {
        hardlink = relative_path(hardlink);
        // The archive repeats the data for each hard link, including links to read-only files. The extended attributes
        // of a linked file have its inode number but are a file of their own.
        if (!is_sidecar(path) && !is_sidecar(hardlink) && includes(options, hardlink)) {
            set_path(entry, archive_entry_copy_hardlink, options->directory, hardlink);
            archive_entry_set_size(entry, 0);
        } else {
            archive_entry_set_hardlink(entry, nullptr);
        }
    }
    set_path(entry, archive_entry_copy_pathname, options->directory, path);
    if (is_sidecar(archive_entry_pathname(entry))) {
        sidecars->paths = realloc(sidecars->paths, (sidecars->count + 1) * sizeof(char *));
        sidecars->paths[sidecars->count++] = strdup(archive_entry_pathname(entry));
    }
    return archive_read_extract2(reader, entry, writer);
}

char *payload_extract(payload *payload, const extraction *options) {
    struct archive *writer = archive_write_disk_new();
    archive_write_disk_set_options(writer, ARCHIVE_EXTRACT_TIME | ARCHIVE_EXTRACT_SECURE_SYMLINKS |
                                               ARCHIVE_EXTRACT_SECURE_NODOTDOT |
                                               (options->preserve_owner ? ARCHIVE_EXTRACT_OWNER | ARCHIVE_EXTRACT_PERM
                                                                        : 0));
    __block sidecars sidecars = {};
    char *reason = read_entries(payload, options->progress, ^(struct archive *reader, struct archive_entry *entry) {
        return extract_entry(reader, writer, entry, options, &sidecars);
    });
    if (archive_write_close(writer) != ARCHIVE_OK && !reason) {
        reason = strdup(archive_error_string(writer));
    }
    archive_write_free(writer);
    apply_sidecars(&sidecars);
    return reason;
}
