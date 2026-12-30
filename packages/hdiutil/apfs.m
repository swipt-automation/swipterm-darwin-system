#import "disk.h"
#include "apfs/apfs.h"
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

static uint64_t nanoseconds(struct timespec time) {
    return time.tv_sec < 0 ? 0 : (uint64_t)time.tv_sec * NSEC_PER_SEC + (uint64_t)time.tv_nsec;
}

static int copy_attributes(apfs_volume *volume, const char *path, apfs_ino_t inode) {
    ssize_t size = listxattr(path, NULL, 0, XATTR_NOFOLLOW);
    if (size <= 0) {
        return 0;
    }
    NSMutableData *names = [NSMutableData dataWithLength:(size_t)size];
    size = listxattr(path, names.mutableBytes, names.length, XATTR_NOFOLLOW);
    const char *name = names.bytes, *end = name + MAX(size, 0);
    for (; name < end; name += strlen(name) + 1) {
        if (!strncmp(name, "com.apple.system.", 17)) {
            continue;
        }
        ssize_t length = getxattr(path, name, NULL, 0, 0, XATTR_NOFOLLOW);
        NSMutableData *value = [NSMutableData dataWithLength:(size_t)MAX(length, 0)];
        if (length > 0) {
            length = getxattr(path, name, value.mutableBytes, value.length, 0, XATTR_NOFOLLOW);
        }
        if (length < 0) {
            if (errno == ENOATTR) {
                continue;
            }
            return errno;
        }
        int code = apfs_setxattr(volume, inode, name, value.bytes, (size_t)length, 0, 0);
        if (code) {
            return -code;
        }
    }
    return 0;
}

static int copy_data(apfs_volume *volume, const char *path, apfs_ino_t inode, NSMutableData *buffer) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        return errno;
    }
    int code = 0;
    for (uint64_t offset = 0; !code;) {
        ssize_t n = read(fd, buffer.mutableBytes, buffer.length);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            code = n ? errno : 0;
            break;
        }
        for (ssize_t done = 0; done < n;) {
            ssize_t written = apfs_pwrite(volume, inode, (const char *)buffer.bytes + done, (size_t)(n - done),
                                          offset + (uint64_t)done, NULL);
            if (written <= 0) {
                code = written ? (int)-written : EIO;
                break;
            }
            done += written;
        }
        offset += (uint64_t)n;
    }
    close(fd);
    return code;
}

static int set_attributes(apfs_volume *volume, apfs_ino_t inode, const struct stat *info, build_options options) {
    apfs_stat value = {
        .mode = info->st_mode,
        .uid = options.owners ? info->st_uid : 99,
        .gid = options.owners ? info->st_gid : 99,
        .create_ns = nanoseconds(info->st_birthtimespec),
        .mod_ns = nanoseconds(info->st_mtimespec),
        .change_ns = nanoseconds(info->st_ctimespec),
        .access_ns = nanoseconds(info->st_atimespec),
        .bsd_flags = info->st_flags & ~(uint32_t)UF_COMPRESSED,
    };
    return -apfs_setattr(volume, inode,
                         APFS_SETATTR_MODE | APFS_SETATTR_UID | APFS_SETATTR_GID | APFS_SETATTR_ATIME |
                             APFS_SETATTR_MTIME | APFS_SETATTR_CTIME | APFS_SETATTR_BIRTHTIME | APFS_SETATTR_BSD_FLAGS,
                         &value);
}

static int copy_tree(apfs_volume *volume, NSString *folder, build_options options) {
    char *paths[] = {(char *)folder.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (!stream) {
        return errno;
    }
    NSMutableDictionary<NSString *, NSNumber *> *links = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber *> *parents = [NSMutableArray array];
    NSMutableData *buffer = [NSMutableData dataWithLength:1 << 20];
    int code = 0;
    FTSENT *entry;
    while (errno = 0, !code && (entry = fts_read(stream))) {
        @autoreleasepool {
            const struct stat *info = entry->fts_statp;
            if (entry->fts_info == FTS_DP) {
                // The changes in a directory have changed its dates.
                code = set_attributes(volume, parents.lastObject.unsignedLongLongValue, info, options);
                [parents removeLastObject];
                continue;
            }
            if (entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS) {
                code = entry->fts_errno;
            } else if (S_ISREG(info->st_mode) && faccessat(AT_FDCWD, entry->fts_path, R_OK, AT_EACCESS)) {
                code = errno;
            }
            if (code) {
                if (options.skip_unreadable && entry->fts_level) {
                    code = 0;
                }
                continue;
            }
            if (entry->fts_level == FTS_ROOTLEVEL) {
                if (!S_ISDIR(info->st_mode)) {
                    code = ENOTDIR;
                    continue;
                }
                [parents addObject:@(APFS_ROOT_INO)];
                code = copy_attributes(volume, entry->fts_path, APFS_ROOT_INO);
                continue;
            }
            const char *name = entry->fts_name;
            size_t length = entry->fts_namelen;
            apfs_ino_t parent = parents.lastObject.unsignedLongLongValue;
            NSString *key = nil;
            if (S_ISREG(info->st_mode) && info->st_nlink > 1) {
                key = [NSString stringWithFormat:@"%d:%llu", info->st_dev, info->st_ino];
                if (links[key]) {
                    code = -apfs_link(volume, links[key].unsignedLongLongValue, parent, name, length);
                    if (!code && options.copied) {
                        options.copied(@(entry->fts_path));
                    }
                    continue;
                }
            }
            apfs_stat created = {};
            uint16_t mode = info->st_mode;
            if (S_ISDIR(mode)) {
                code = -apfs_mkdir(volume, parent, name, length, mode, info->st_uid, info->st_gid, &created);
            } else if (S_ISREG(mode)) {
                code = -apfs_create(volume, parent, name, length, mode, info->st_uid, info->st_gid, &created);
            } else if (S_ISLNK(mode)) {
                char target[PATH_MAX];
                ssize_t size = readlink(entry->fts_path, target, sizeof(target));
                code = size < 0 ? errno
                                : -apfs_symlink(volume, parent, name, length, target, (size_t)size, mode, info->st_uid,
                                                info->st_gid, &created);
            } else {
                code = -apfs_mknod(volume, parent, name, length, mode, info->st_uid, info->st_gid,
                                   (uint32_t)info->st_rdev, &created);
            }
            if (!code && S_ISREG(mode)) {
                code = copy_data(volume, entry->fts_path, created.ino, buffer);
            }
            code = code ?: copy_attributes(volume, entry->fts_path, created.ino);
            if (!code && S_ISDIR(mode)) {
                [parents addObject:@(created.ino)];
            } else {
                code = code ?: set_attributes(volume, created.ino, info, options);
            }
            if (!code && key) {
                links[key] = @(created.ino);
            }
            if (!code && options.copied) {
                options.copied(@(entry->fts_path));
            }
        }
    }
    if (!code && !entry && errno) {
        code = errno;
    }
    fts_close(stream);
    return code;
}

static int measure(NSString *folder, uint64_t *blocks) {
    char *paths[] = {(char *)folder.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (!stream) {
        return errno;
    }
    uint64_t data = 0, count = 0;
    for (FTSENT *entry; (entry = fts_read(stream)); ++count) {
        if (entry->fts_info == FTS_F) {
            data += ((uint64_t)entry->fts_statp->st_size + APFS_BLOCK_SIZE - 1) / APFS_BLOCK_SIZE;
            ssize_t size = getxattr(entry->fts_path, XATTR_RESOURCEFORK_NAME, NULL, 0, 0, XATTR_NOFOLLOW);
            data += size > 0 ? (uint64_t)size / APFS_BLOCK_SIZE + 1 : 0;
        }
    }
    fts_close(stream);
    *blocks = data + data / 50 + count;
    return 0;
}

static int build(FileSystem *system, NSString *folder, NSString *path, uint64_t size, build_options options) {
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CLOEXEC | O_TRUNC);
    if (fd < 0) {
        return errno;
    }
    apfs_format_options format = {
        .volume_size_bytes = size,
        .volume_name = system.volumeName.UTF8String,
        .case_sensitive = system.caseSensitive,
        .timestamp_ns = clock_gettime_nsec_np(CLOCK_REALTIME),
    };
    arc4random_buf(format.container_uuid, 16);
    arc4random_buf(format.volume_uuid, 16);
    int code = -apfs_format(fd, &format);
    apfs_volume *volume = NULL;
    apfs_open_options open_options = {.max_size_bytes = size};
    code = code ?: -apfs_open(fd, &open_options, &volume);
    if (!code) {
        code = folder ? copy_tree(volume, folder, options) : 0;
        if (code) {
            apfs_abandon(volume);
        } else {
            code = -apfs_close(volume);
        }
    }
    close(fd);
    return code;
}

bool apfs_build(FileSystem *system, NSString *folder, NSString *path, uint64_t sectors, build_options options,
                NSError **error) {
    if (!system.volumeName.length || strlen(system.volumeName.UTF8String) > 255) {
        fail(error, EINVAL);
        return false;
    }
    if (sectors) {
        uint64_t size = sectors * SECTOR_SIZE / APFS_BLOCK_SIZE * APFS_BLOCK_SIZE;
        if (size < 1024 * APFS_BLOCK_SIZE) {
            image_failure(error, IMAGE_TOO_SMALL);
            return false;
        }
        int code = build(system, folder, path, size, options);
        if (code) {
            fail(error, code);
        }
        return !code;
    }
    uint64_t needed = 0;
    int code = folder ? measure(folder, &needed) : 0;
    // The size of the metadata is only known once it is written.
    for (uint64_t extra = 2048; !code; extra *= 2) {
        code = build(system, folder, path, (needed + extra) * APFS_BLOCK_SIZE, options);
        if (code != ENOSPC || extra > needed + (1 << 20)) {
            break;
        }
        code = 0;
    }
    if (code) {
        fail(error, code);
    }
    return !code;
}

bool file_system_build(FileSystem *system, NSString *folder, NSString *path, uint64_t sectors, build_options options,
                       NSError **error) {
    if ([system.type isEqual:@"hfs"]) {
        return hfs_build(system, folder, path, sectors, options, error);
    }
    if ([system.type isEqual:@"apfs"]) {
        return apfs_build(system, folder, path, sectors, options, error);
    }
    fail(error, ENOTSUP);
    return false;
}
