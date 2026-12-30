#include "package_writer.h"
#include <fcntl.h>
#include "bom_writer.h"

xar_t create_package(NSString *path) {
    xar_t archive = xar_open(path.fileSystemRepresentation, WRITE);
    if (archive) {
        xar_opt_set(archive, XAR_OPT_TOCCKSUM, XAR_OPT_VAL_SHA1);
        xar_opt_set(archive, XAR_OPT_FILECKSUM, XAR_OPT_VAL_SHA1);
        xar_opt_set(archive, XAR_OPT_COMPRESSION, XAR_OPT_VAL_GZIP);
    }
    return archive;
}

xar_file_t add_folder(xar_t archive, xar_file_t folder, NSString *name) {
    struct stat status = {.st_mode = S_IFDIR | 0700};
    return xar_add_folder(archive, folder, name.fileSystemRepresentation, &status);
}

xar_file_t add_file(xar_t archive, xar_file_t folder, NSString *name, NSString *path) {
    return xar_add_frompath(archive, folder, name.fileSystemRepresentation, path.fileSystemRepresentation);
}

xar_file_t add_uncompressed(xar_t archive, xar_file_t folder, NSString *name, NSString *path) {
    xar_opt_set(archive, XAR_OPT_COMPRESSION, XAR_OPT_VAL_NONE);
    xar_file_t file = add_file(archive, folder, name, path);
    xar_opt_set(archive, XAR_OPT_COMPRESSION, XAR_OPT_VAL_GZIP);
    return file;
}

xar_file_t add_data(xar_t archive, xar_file_t folder, NSString *name, NSData *data) {
    return xar_add_frombuffer(archive, folder, name.fileSystemRepresentation, (char *)data.bytes, data.length);
}

NSString *write_payload(const packing *options, NSString *payload) {
    int output = open(payload.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (output < 0) {
        return [NSString stringWithFormat:@"%@: %s", payload, strerror(errno)];
    }
    char *reason = payload_pack(output, options);
    if (close(output) != 0 && !reason) {
        reason = strdup(strerror(errno));
    }
    NSString *text = reason ? @(reason) : nil;
    free(reason);
    return text;
}

static void add_path(bm_walk *files, const bm_path *path) {
    if (files->npaths % 1024 == 0) {
        files->paths = realloc(files->paths, (files->npaths + 1024) * sizeof(bm_path));
    }
    bm_path *added = &files->paths[files->npaths++];
    *added = *path;
    added->pid = (uint32_t)files->npaths;
    added->path = strdup(path->path);
    added->name = strdup(path->name);
    added->group = -1;
    if (path->type == BM_TYPE_LNK) {
        char target[PATH_MAX];
        ssize_t size = readlink(path->path, target, sizeof(target));
        added->link = strndup(target, (size_t)MAX(size, 0));
    }
}

// The bill of materials only has the type and the mode of extended attributes, and those of a root of which the payload
// has a single item.
static void list_file(bm_walk *files, NSMutableDictionary<NSString *, NSNumber *> *directories,
                      const packing *options, NSString *path, const struct stat *info, bool attributes) {
    NSString *file = [@(options->root) stringByAppendingPathComponent:path];
    bool is_root = !path.length, partial = options->item || options->partial;
    bool bare = attributes || (is_root && partial);
    struct stat status = {.st_mode = is_root && partial ? 0 : info->st_mode};
    if (options->preserve_owner) {
        status.st_uid = info->st_uid;
        status.st_gid = info->st_gid;
    }
    if (!bare) {
        status.st_mtimespec = info->st_mtimespec;
        status.st_size = info->st_size;
    }
    uint8_t type = attributes                ? BM_TYPE_REG
                   : S_ISDIR(info->st_mode) ? BM_TYPE_DIR
                   : S_ISLNK(info->st_mode) ? BM_TYPE_LNK
                                             : BM_TYPE_REG;
    add_path(files, &(bm_path){
                        .parent = is_root ? 0 : directories[path.stringByDeletingLastPathComponent].unsignedIntValue,
                        .path = (char *)file.fileSystemRepresentation,
                        .name = is_root ? "." : (char *)path.lastPathComponent.fileSystemRepresentation,
                        .st = status,
                        .type = type,
                        .bare = bare,
                    });
    if (type == BM_TYPE_DIR) {
        directories[path] = @(files->npaths);
    }
}

NSString *write_contents(const packing *options, NSString *payload, NSString *bom) {
    __block bm_walk files = {};
    NSMutableDictionary<NSString *, NSNumber *> *directories = [NSMutableDictionary dictionary];
    packing listed = *options;
    listed.visit = ^(const char *path, const struct stat *info, bool attributes) {
        @autoreleasepool {
            list_file(&files, directories, options, @(path), info, attributes);
            if (options->visit) {
                options->visit(path, info, attributes);
            }
        }
    };
    NSString *reason = write_payload(&listed, payload);
    char error[256];
    if (!reason && bm_write_bom(&files, bom.fileSystemRepresentation, error, sizeof(error)) != 0) {
        reason = [NSString stringWithFormat:@"%@: %s", bom, error];
    }
    bm_walk_free(&files);
    return reason;
}
