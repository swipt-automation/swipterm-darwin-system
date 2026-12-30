#include "pack.h"

#include <archive.h>
#include <archive_entry.h>
#include <compression.h>
#include <copyfile.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <libkern/OSByteOrder.h>
#include <search.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <unistd.h>

enum { BATCH_BLOCKS = 8, BLOCK_SIZE = 16 << 20, READ_SIZE = 1 << 20, FIELD_LIMIT = 0777777 };

// The size of a file has 11 octal digits.
static const off_t size_limit = 1ll << 33;
static const off_t segment_size = 1ll << 30;

typedef struct {
    ino_t inode;
    dev_t device;
    uint32_t number;
} linked_file;

typedef struct {
    const packing *options;
    int output;
    struct archive *archive;
    // The blocks of a payload with LZMA compression that are not written yet.
    uint8_t *blocks;
    size_t pending;
    uint64_t size;
    uint32_t count;
    void *links;
    void *buffer;
    char *failure;
} packer;

static bool fail(packer *packer, const char *path) {
    if (!packer->failure) {
        asprintf(&packer->failure, "%s: %s", path, strerror(errno));
    }
    return false;
}

static bool write_all(int output, const void *bytes, size_t size) {
    for (size_t offset = 0; offset < size;) {
        ssize_t written = write(output, (const char *)bytes + offset, size - offset);
        if (written < 0 && errno != EINTR) {
            return false;
        }
        offset += (size_t)MAX(written, 0);
    }
    return true;
}

static bool write_blocks(packer *packer) {
    size_t count = howmany(packer->pending, BLOCK_SIZE);
    uint8_t *packed = malloc(count * BLOCK_SIZE);
    size_t sizes[BATCH_BLOCKS], *packed_sizes = sizes;
    dispatch_apply(count, DISPATCH_APPLY_AUTO, ^(size_t index) {
        size_t offset = index * BLOCK_SIZE, size = MIN(packer->pending - offset, BLOCK_SIZE);
        packed_sizes[index] = compression_encode_buffer(packed + offset, size - 1, packer->blocks + offset, size,
                                                        nullptr, COMPRESSION_LZMA);
    });
    bool written = true;
    for (size_t index = 0; index < count && written; ++index) {
        size_t offset = index * BLOCK_SIZE, size = MIN(packer->pending - offset, BLOCK_SIZE);
        // A block that does not get smaller stays as it is.
        size_t stored = sizes[index] ?: size;
        uint64_t header[2] = {OSSwapHostToBigInt64(size), OSSwapHostToBigInt64(stored)};
        written = write_all(packer->output, header, sizeof(header)) &&
                  write_all(packer->output, (sizes[index] ? packed : packer->blocks) + offset, stored);
    }
    free(packed);
    packer->pending = 0;
    return written;
}

static la_ssize_t archive_output(struct archive *archive, void *context, const void *bytes, size_t size) {
    packer *packer = context;
    bool written;
    if (packer->blocks) {
        size = MIN(size, BATCH_BLOCKS * BLOCK_SIZE - packer->pending);
        memcpy(packer->blocks + packer->pending, bytes, size);
        packer->pending += size;
        written = packer->pending < BATCH_BLOCKS * BLOCK_SIZE || write_blocks(packer);
    } else {
        written = write_all(packer->output, bytes, size);
    }
    if (!written) {
        archive_set_error(archive, errno, "%s", strerror(errno));
        return -1;
    }
    return (la_ssize_t)size;
}

static bool archive_input(packer *packer, const void *bytes, size_t size) {
    if (size > 0 && archive_write_data(packer->archive, bytes, size) < 0) {
        if (!packer->failure) {
            packer->failure = strdup(archive_error_string(packer->archive));
        }
        return false;
    }
    packer->size += size;
    return true;
}

static bool write_header(packer *packer, const char *path, const struct stat *info, uint32_t number, off_t size) {
    char header[77];
    bool owned = packer->options->preserve_owner;
    snprintf(header, sizeof(header), "070707%06o%06o%06o%06o%06o%06o%06o%011llo%06zo%011llo", number >> 18,
             number & FIELD_LIMIT, info->st_mode, owned ? info->st_uid & FIELD_LIMIT : 0,
             owned ? info->st_gid & FIELD_LIMIT : 0, info->st_nlink, 0, MAX(info->st_mtimespec.tv_sec, 0ll),
             strlen(path) + 1, size);
    return archive_input(packer, header, sizeof(header) - 1) && archive_input(packer, path, strlen(path) + 1);
}

static bool write_content(packer *packer, const char *source, int input, off_t rest) {
    while (rest > 0) {
        ssize_t size = read(input, packer->buffer, (size_t)MIN(rest, READ_SIZE));
        if (size <= 0) {
            errno = size ? errno : EIO;
            return fail(packer, source);
        }
        if (!archive_input(packer, packer->buffer, (size_t)size)) {
            return false;
        }
        rest -= size;
    }
    return true;
}

static bool write_segments(packer *packer, const char *source, const char *path, const struct stat *info,
                           uint32_t number, int input, off_t rest) {
    struct stat segment = *info;
    segment.st_nlink = 1;
    while (rest > 0) {
        off_t size = MIN(rest, segment_size);
        if (!write_header(packer, path, &segment, number, size) || !write_content(packer, source, input, size)) {
            return false;
        }
        rest -= size;
        number = packer->count++;
    }
    return true;
}

static bool write_file(packer *packer, const char *source, const char *path, const struct stat *info,
                       uint32_t number) {
    int input = open(source, O_RDONLY | O_NOFOLLOW);
    struct stat current;
    if (input < 0 || fstat(input, &current) != 0) {
        fail(packer, source);
        close(input);
        return false;
    }
    bool written;
    if (current.st_size < size_limit) {
        written = write_header(packer, path, info, number, current.st_size) &&
                  write_content(packer, source, input, current.st_size);
    } else if (packer->options->segments) {
        written = write_segments(packer, source, path, info, number, input, current.st_size);
    } else {
        errno = EFBIG;
        written = fail(packer, source);
    }
    close(input);
    return written;
}

static int compare_links(const void *a, const void *b) {
    const linked_file *left = a, *right = b;
    if (left->inode != right->inode) {
        return left->inode < right->inode ? -1 : 1;
    }
    return (left->device > right->device) - (left->device < right->device);
}

static uint32_t file_number(packer *packer, const struct stat *info) {
    if (!S_ISREG(info->st_mode) || info->st_nlink == 1) {
        return packer->count++;
    }
    linked_file *candidate = malloc(sizeof(*candidate));
    *candidate = (linked_file){info->st_ino, info->st_dev, packer->count};
    const linked_file *known = *(linked_file **)tsearch(candidate, &packer->links, compare_links);
    if (known == candidate) {
        ++packer->count;
    } else {
        free(candidate);
    }
    return known->number;
}

// The extended attributes of a file with several links have the number of the file.
static bool write_attributes(packer *packer, const char *source, const char *path, const struct stat *info,
                             uint32_t number) {
    const copyfile_flags_t flags = COPYFILE_XATTR | COPYFILE_ACL | COPYFILE_NOFOLLOW;
    if (!packer->options->attributes || copyfile(source, nullptr, nullptr, flags | COPYFILE_CHECK) <= 0) {
        return true;
    }
    char *sidecar;
    asprintf(&sidecar, "%s/payload.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int temporary = mkstemp(sidecar);
    if (temporary < 0) {
        fail(packer, sidecar);
        free(sidecar);
        return false;
    }
    close(temporary);
    bool written = true;
    if (copyfile(source, sidecar, nullptr, flags | COPYFILE_PACK) != 0) {
        written = fail(packer, source);
    } else {
        const char *name = strrchr(path, '/') + 1;
        char *sidecar_path;
        asprintf(&sidecar_path, "%.*s._%s", (int)(name - path), path, name);
        struct stat sidecar_info = *info;
        sidecar_info.st_mode = S_IFREG | (info->st_mode & 0666);
        written = write_file(packer, sidecar, sidecar_path, &sidecar_info,
                             S_ISREG(info->st_mode) && info->st_nlink > 1 ? number : packer->count++);
        if (written && packer->options->visit) {
            packer->options->visit(sidecar_path + 2, info, true);
        }
        free(sidecar_path);
    }
    unlink(sidecar);
    free(sidecar);
    return written;
}

static bool write_link(packer *packer, const char *source, const char *path, const struct stat *info,
                       uint32_t number) {
    char target[PATH_MAX];
    ssize_t size = readlink(source, target, sizeof(target));
    if (size < 0) {
        return fail(packer, source);
    }
    return write_header(packer, path, info, number, size) && archive_input(packer, target, (size_t)size);
}

static bool write_item(packer *packer, const FTSENT *item, const char *path) {
    struct stat *info = item->fts_statp;
    if (packer->options->replace_user && info->st_uid == getuid()) {
        info->st_uid = info->st_gid = 0;
    }
    if (item->fts_info == FTS_DNR || item->fts_info == FTS_ERR || item->fts_info == FTS_NS) {
        errno = item->fts_errno;
        return fail(packer, item->fts_accpath);
    }
    if (item->fts_info == FTS_DP) {
        return write_attributes(packer, item->fts_accpath, path, info, 0);
    }
    if (!S_ISDIR(info->st_mode) && !S_ISREG(info->st_mode) && !S_ISLNK(info->st_mode)) {
        return true;
    }
    uint32_t number = file_number(packer, info);
    if (packer->options->visit) {
        packer->options->visit(path + 2, info, false);
    }
    if (S_ISDIR(info->st_mode)) {
        return write_header(packer, path, info, number, 0);
    }
    return (S_ISLNK(info->st_mode) ? write_link : write_file)(packer, item->fts_accpath, path, info, number) &&
           write_attributes(packer, item->fts_accpath, path, info, number);
}

static bool write_tree(packer *packer) {
    const packing *options = packer->options;
    struct stat info;
    if (stat(options->root, &info) != 0) {
        return fail(packer, options->root);
    }
    ++packer->count;
    if (options->visit) {
        options->visit("", &info, false);
    }
    if (!write_header(packer, ".", &info, 0, 0)) {
        return false;
    }
    char *root;
    asprintf(&root, options->item ? "%s/%s" : "%s", options->root, options->item);
    size_t prefix = strlen(options->root) + 1;
    FTS *tree = fts_open((char *const[]){root, nullptr},
                         FTS_PHYSICAL | FTS_NOCHDIR | (options->item ? 0 : FTS_COMFOLLOW), nullptr);
    bool written = tree;
    FTSENT *item;
    while (written && (item = fts_read(tree))) {
        if (item->fts_level == FTS_ROOTLEVEL && !options->item) {
            // A slash follows the root, unless it ends with one.
            prefix = item->fts_pathlen + (root[item->fts_pathlen - 1] != '/');
            continue;
        }
        char *path;
        asprintf(&path, "./%s", item->fts_path + prefix);
        if (options->exclude && options->exclude(path + 2)) {
            // A directory comes again after its files, of which there are none now.
            fts_set(tree, item, FTS_SKIP);
        } else {
            written = write_item(packer, item, path);
        }
        free(path);
    }
    if (tree) {
        fts_close(tree);
    } else {
        fail(packer, root);
    }
    free(root);
    return written;
}

static bool write_trailer(packer *packer) {
    static const struct stat info = {.st_nlink = 1};
    static const char padding[512];
    return write_header(packer, "TRAILER!!!", &info, packer->count, 0) &&
           archive_input(packer, padding, -packer->size % sizeof(padding));
}

static struct archive *open_archive(packer *packer) {
    struct archive *archive = archive_write_new();
    archive_write_set_format_raw(archive);
    archive_write_set_bytes_in_last_block(archive, 1);
    if (packer->options->encoding == ENCODING_GZIP) {
        archive_write_add_filter_gzip(archive);
        archive_write_set_filter_option(archive, "gzip", "timestamp", nullptr);
    }
    archive_write_open(archive, packer, nullptr, archive_output, nullptr);
    struct archive_entry *entry = archive_entry_new();
    archive_entry_set_pathname(entry, "Payload");
    archive_entry_set_filetype(entry, AE_IFREG);
    archive_write_header(archive, entry);
    archive_entry_free(entry);
    return archive;
}

static void free_links(void *links) {
    while (links) {
        linked_file *file = *(linked_file **)links;
        tdelete(file, &links, compare_links);
        free(file);
    }
}

char *payload_pack(int output, const packing *options) {
    packer packer = {.options = options, .output = output, .buffer = malloc(READ_SIZE)};
    if (options->encoding == ENCODING_LZMA) {
        packer.blocks = malloc(BATCH_BLOCKS * BLOCK_SIZE);
        const uint64_t block_size = OSSwapHostToBigInt64(BLOCK_SIZE);
        if (!write_all(output, "pbzx", 4) || !write_all(output, &block_size, sizeof(block_size))) {
            fail(&packer, "pbzx");
        }
    }
    packer.archive = open_archive(&packer);
    if (write_tree(&packer) && write_trailer(&packer) && archive_write_close(packer.archive) != ARCHIVE_OK) {
        packer.failure = strdup(archive_error_string(packer.archive));
    }
    if (packer.pending > 0 && !packer.failure && !write_blocks(&packer)) {
        fail(&packer, "pbzx");
    }
    archive_write_free(packer.archive);
    free_links(packer.links);
    free(packer.blocks);
    free(packer.buffer);
    return packer.failure;
}
