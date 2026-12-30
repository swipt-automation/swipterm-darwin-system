#import "storaged.h"
#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

@interface DiskEntry : NSObject
@property(copy) NSString *path;
@property(copy) NSString *attribute;
@property(copy) NSString *link;
@property(strong) NSData *value;
@property uint64_t size;
@property mode_t mode;
@property bool alias;
@property bool discard;
@property bool terminated;
@property struct timespec modified;
@end

@implementation DiskEntry
@end

// 7-Zip's CSystemException handler ends stderr with "System ERROR:" and
// "errno=N : <localized message>" and exits with kFatalError (2).
static int archive_error(FILE *stream) {
    char line[512];
    bool header = false, start = true;
    int code = 0;
    while (fgets(line, sizeof(line), stream)) {
        code = 0;
        if (header && !strncmp(line, "errno=", 6)) {
            char *end;
            long value = strtol(line + 6, &end, 10);
            if (value > 0 && value <= ELAST && !strncmp(end, " : ", 3)) {
                code = (int)value;
            }
        }
        header = start && !strcmp(line, "System ERROR:\n");
        start = strchr(line, '\n') != NULL;
    }
    return ferror(stream) ? 0 : code;
}

static int archive_tool(NSString *source, bool list, int (^consume)(FILE *)) {
    char *argv[] = {"/usr/libexec/7zz",
                    list ? "l" : "x",
                    "-bsp0",
                    "-sns",
                    "-sccUTF-8",
                    "-p-",
                    "-y",
                    list ? "-slt" : "-so",
                    (char *)source.fileSystemRepresentation,
                    NULL};
    int pipefd[2], diagnostics[2];
    if (pipe(pipefd)) {
        return errno;
    }
    if (pipe(diagnostics)) {
        int code = errno;
        close(pipefd[0]);
        close(pipefd[1]);
        return code;
    }
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    int result = posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
    if (!result) {
        result = posix_spawn_file_actions_adddup2(&actions, diagnostics[1], STDERR_FILENO);
    }
    pid_t child;
    if (!result) {
        result = posix_spawn(&child, argv[0], &actions, &attributes, argv, *_NSGetEnviron());
    }
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    close(pipefd[1]);
    close(diagnostics[1]);
    if (result) {
        close(pipefd[0]);
        close(diagnostics[0]);
        return result;
    }
    __block int systemError = 0;
    int diagnosticFD = diagnostics[0];
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        FILE *stream = fdopen(diagnosticFD, "r");
        if (stream) {
            systemError = archive_error(stream);
            fclose(stream);
        } else {
            close(diagnosticFD);
        }
    });
    bool reachedEnd = false;
    FILE *reader = fdopen(pipefd[0], "r");
    if (reader) {
        result = consume(reader);
        reachedEnd = feof(reader);
        if (!result && ferror(reader)) {
            result = EIO;
        }
        fclose(reader);
    } else {
        result = errno;
        close(pipefd[0]);
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) {
            return errno;
        }
    }
    if (reachedEnd && WIFEXITED(status) && WEXITSTATUS(status) == 2 && systemError) {
        return systemError;
    }
    return result ?: (status ? EIO : 0);
}

static bool number(NSString *text, uint64_t *value) {
    const char *start = text.UTF8String;
    if (!start || *start < '0' || *start > '9') {
        return false;
    }
    errno = 0;
    char *end;
    *value = strtoull(start, &end, 10);
    return !errno && !*end;
}

// 7-Zip prints trailing "Warnings: N" / "Errors: N" summary lines after the last record.
static bool listing_summary(NSString *text) {
    NSString *prefix = [text hasPrefix:@"Warnings: "] ? @"Warnings: "
                       : [text hasPrefix:@"Errors: "] ? @"Errors: "
                                                      : nil;
    uint64_t count;
    return prefix && number([text substringFromIndex:prefix.length], &count);
}

static int read_listing(FILE *reader, NSMutableArray *records, bool *hfs) {
    bool listing = false, ended = false, supported = false;
    NSMutableDictionary *fields = nil;
    size_t length;
    char *line;
    while ((line = fgetln(reader, &length))) {
        if (!length || line[length - 1] != '\n' || memchr(line, '\0', length)) {
            return EINVAL;
        }
        NSString *text = [[NSString alloc] initWithBytes:line length:length - 1 encoding:NSUTF8StringEncoding];
        if (!text) {
            return EILSEQ;
        }
        if (!listing) {
            if ([text hasPrefix:@"Type = "]) {
                *hfs = [text isEqual:@"Type = HFS"];
                supported = *hfs || [text isEqual:@"Type = APFS"];
            }
            if ([text isEqual:@"----------"]) {
                listing = true;
            }
        } else if (!text.length) {
            if (fields) {
                [records addObject:fields];
            }
            fields = nil;
        } else if (!fields && listing_summary(text)) {
            ended = true;
        } else if (ended) {
            return EINVAL;
        } else {
            NSRange split = [text rangeOfString:@" = "];
            if (split.location == NSNotFound || !split.location) {
                return EINVAL;
            }
            NSString *key = [text substringToIndex:split.location];
            if (fields[key]) {
                return EINVAL;
            }
            if (!fields) {
                fields = [NSMutableDictionary dictionary];
            }
            fields[key] = [text substringFromIndex:NSMaxRange(split)];
        }
    }
    if (fields) {
        [records addObject:fields];
    }
    // An APFS volume without files has no records.
    if (!listing || (!records.count && *hfs)) {
        return EINVAL;
    }
    return supported ? 0 : ENOTSUP;
}

static mode_t file_mode(NSString *text) {
    const char *bits = text.UTF8String;
    if (!bits || strlen(bits) != 10) {
        return 0;
    }
    mode_t mode = *bits == 'd' ? S_IFDIR : *bits == '-' ? S_IFREG : *bits == 'l' ? S_IFLNK : 0;
    if (!mode) {
        return 0;
    }
    for (int i = 0; i < 9; ++i) {
        char c = bits[i + 1];
        if (c == '-') {
            continue;
        }
        if (c == "rwxrwxrwx"[i]) {
            mode |= 0400 >> i;
        } else if (i % 3 == 2 && (c == "sst"[i / 3] || c == "SST"[i / 3])) {
            mode |= 04000 >> (i / 3);
            if (c == "sst"[i / 3]) {
                mode |= 0400 >> i;
            }
        } else {
            return 0;
        }
    }
    return mode;
}

// 7-Zip prints dates in local time, with as many digits of a second as the file system has.
static struct timespec file_time(NSString *text) {
    struct tm fields = {.tm_isdst = -1};
    const char *rest = text ? strptime(text.UTF8String, "%Y-%m-%d %H:%M:%S", &fields) : NULL;
    if (!rest) {
        return (struct timespec){.tv_nsec = UTIME_OMIT};
    }
    struct timespec time = {.tv_sec = mktime(&fields)};
    if (*rest == '.') {
        long unit = NSEC_PER_SEC / 10;
        for (++rest; *rest >= '0' && *rest <= '9'; ++rest, unit /= 10) {
            time.tv_nsec += (*rest - '0') * unit;
        }
    }
    return time;
}

static int set_time(DiskEntry *item) {
    const struct timespec times[2] = {{.tv_nsec = UTIME_OMIT}, item.modified};
    return utimensat(AT_FDCWD, item.path.fileSystemRepresentation, times, AT_SYMLINK_NOFOLLOW) ? errno : 0;
}

static bool valid_path(NSString *path) {
    for (NSString *component in [path componentsSeparatedByString:@"/"]) {
        if (!component.length || [component isEqual:@"."] || [component isEqual:@".."]) {
            return false;
        }
    }
    return path.length > 0;
}

static int disk_entries(NSArray<NSDictionary *> *records, bool hfs, NSString *volume,
                        NSMutableArray<DiskEntry *> *entries, uint64_t *size) {
    NSString *root = hfs ? records.firstObject[@"Path"] : @"";
    NSString *prefix = [root stringByAppendingString:@"/"];
    if (hfs && (!valid_path(root) || [root containsString:@"/"] || ![records.firstObject[@"Folder"] isEqual:@"+"])) {
        return EINVAL;
    }
    NSMutableDictionary<NSString *, DiskEntry *> *files = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, DiskEntry *> *inodes = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *links = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *aliases = [NSMutableDictionary dictionary];
    for (NSDictionary *fields in records) {
        NSString *path = fields[@"Path"];
        if (!valid_path(path)) {
            return EINVAL;
        }
        DiskEntry *item = [DiskEntry new];
        if ([fields[@"Alternate Stream"] isEqual:@"+"]) {
            NSArray *parts = [path componentsSeparatedByString:@":"];
            if (parts.count != 2 || ![parts[1] length]) {
                return ENOTSUP;
            }
            path = parts[0];
            item.attribute = hfs && [parts[1] isEqual:@"rsrc"] ? @"com.apple.ResourceFork" : parts[1];
        } else if (![fields[@"Alternate Stream"] isEqual:@"-"]) {
            return ENOTSUP;
        }
        if (hfs) {
            if (!fields[@"Hard Link"]) {
                return ENOTSUP;
            }
            if ([path isEqual:root]) {
                path = @"";
            } else if ([path hasPrefix:prefix]) {
                path = [path substringFromIndex:prefix.length];
            } else {
                return EINVAL;
            }
        }
        if (path.length && !valid_path(path)) {
            return EINVAL;
        }
        item.path = path;
        if (!item.attribute) {
            item.mode = file_mode(fields[@"Mode"]);
            if (!item.mode) {
                return ENOTSUP;
            }
            if (files[path] || (!path.length && !S_ISDIR(item.mode))) {
                return EINVAL;
            }
            files[path] = item;
            item.modified = file_time(fields[@"Modified"]);
        }
        uint64_t bytes = 0;
        if (!S_ISDIR(item.mode) && !number(fields[@"Size"], &bytes)) {
            return EINVAL;
        }
        if (!hfs && S_ISLNK(item.mode)) {
            if (!bytes) {
                return EINVAL;
            }
            item.terminated = true;
        }
        item.size = bytes;
        [entries addObject:item];
        if (item.attribute) {
            continue;
        }
        if (hfs) {
            NSString *target = fields[@"Hard Link"];
            if ([path hasPrefix:@".HFS+ Private Directory Data\r/"]) {
                return ENOTSUP;
            }
            if (target.length) {
                if (![target hasPrefix:@"[HFS+ Private Data]/iNode"] || bytes || !S_ISREG(item.mode)) {
                    return ENOTSUP;
                }
                if (!aliases[target]) {
                    aliases[target] = [NSMutableArray array];
                }
                [aliases[target] addObject:path];
                item.alias = true;
            }
        } else if (!S_ISDIR(item.mode)) {
            NSString *inode = fields[@"iNode"];
            uint64_t count;
            if (!inode.length || !number(fields[@"Links"], &count) || !count) {
                return EINVAL;
            }
            DiskEntry *first = inodes[inode];
            if (first) {
                if (!S_ISREG(item.mode) || item.mode != first.mode || item.size != first.size ||
                    !links[inode].unsignedLongLongValue) {
                    return ENOTSUP;
                }
                item.link = first.path;
                links[inode] = @(links[inode].unsignedLongLongValue - 1);
            } else {
                inodes[inode] = item;
                links[inode] = @(count - 1);
            }
        }
    }
    for (NSNumber *remaining in links.allValues) {
        if (remaining.unsignedLongLongValue) {
            return ENOTSUP;
        }
    }
    for (NSString *key in aliases) {
        DiskEntry *inode = files[key];
        if (!inode || !S_ISREG(inode.mode) || inode.alias) {
            return ENOTSUP;
        }
        NSString *first = aliases[key].firstObject;
        inode.path = first;
        for (NSString *name in aliases[key]) {
            files[name].link = first;
        }
    }
    for (NSString *name in files) {
        DiskEntry *item = files[name];
        if (hfs && ([name isEqual:@"[HFS+ Private Data]"] || [name isEqual:@".HFS+ Private Directory Data\r"])) {
            if (!S_ISDIR(item.mode)) {
                return ENOTSUP;
            }
            item.path = nil;
        } else if (hfs && [name hasPrefix:@"[HFS+ Private Data]/"] && !aliases[name]) {
            return ENOTSUP;
        } else if (hfs && ([name isEqual:@".journal"] || [name isEqual:@".journal_info_block"]) &&
                   S_ISREG(item.mode) && !(item.mode & ALLPERMS)) {
            item.path = nil;
            item.discard = true;
        }
        NSString *parent = name.stringByDeletingLastPathComponent;
        if (parent.length && !S_ISDIR(files[parent].mode)) {
            return EINVAL;
        }
    }
    NSMutableSet *attributes = [NSMutableSet set];
    for (DiskEntry *item in entries) {
        if (!item.path) {
            continue;
        }
        if (item.attribute) {
            DiskEntry *owner = files[item.path];
            if (item.path.length && !owner.path) {
                if (hfs && owner) {
                    item.path = nil;
                    item.discard = true;
                    continue;
                }
                return EINVAL;
            }
            if (owner) {
                item.path = owner.link ?: owner.path;
            }
            NSArray *key = @[ item.path, item.attribute ];
            item.alias = [attributes containsObject:key];
            [attributes addObject:key];
        }
        if (!item.alias && !item.link && __builtin_add_overflow(*size, item.size - item.terminated, size)) {
            return EFBIG;
        }
    }
    for (DiskEntry *item in entries) {
        if (!item.path) {
            continue;
        }
        item.path = item.path.length ? [volume stringByAppendingPathComponent:item.path] : volume;
        if (item.link) {
            item.link = [volume stringByAppendingPathComponent:item.link];
        }
    }
    return 0;
}

static int write_file(FILE *reader, DiskEntry *item, char *buffer, size_t capacity) {
    const char *path = (item.link ?: item.path).fileSystemRepresentation;
    int flags = item.link ? O_RDONLY : O_WRONLY | O_CREAT | O_EXCL;
    int fd = open(path, flags | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) {
        return errno;
    }
    int code = 0;
    for (uint64_t left = item.size; !code && left;) {
        size_t count = MIN(left, capacity);
        if (fread(buffer, 1, count, reader) != count) {
            code = EIO;
            break;
        }
        for (size_t offset = 0; offset < count;) {
            ssize_t n =
                item.link ? read(fd, buffer + capacity, count - offset) : write(fd, buffer + offset, count - offset);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n < 0 || !n || (item.link && memcmp(buffer + offset, buffer + capacity, n))) {
                code = n < 0 ? errno : EIO;
                break;
            }
            offset += n;
        }
        left -= count;
    }
    if (close(fd) && !code) {
        code = errno;
    }
    return code;
}

static int unpack(FILE *reader, NSArray<DiskEntry *> *entries, NSString *volume) {
    NSMutableArray<DiskEntry *> *directories = [NSMutableArray array];
    for (DiskEntry *item in entries) {
        if (item.path && S_ISDIR(item.mode)) {
            [directories addObject:item];
        }
    }
    [directories sortUsingComparator:^NSComparisonResult(DiskEntry *a, DiskEntry *b) {
        return [a.path compare:b.path options:NSLiteralSearch];
    }];
    for (DiskEntry *item in directories) {
        if (![item.path isEqual:volume] && mkdir(item.path.fileSystemRepresentation, 0700)) {
            return errno;
        }
    }
    const size_t capacity = 128 * 1024;
    NSMutableData *buffer = [NSMutableData dataWithLength:capacity * 2];
    for (DiskEntry *item in entries) {
        if (item.discard) {
            for (uint64_t left = item.size; left;) {
                size_t count = MIN(left, capacity);
                if (fread(buffer.mutableBytes, 1, count, reader) != count) {
                    return EIO;
                }
                left -= count;
            }
            continue;
        }
        if (!item.path || S_ISDIR(item.mode) || (item.alias && !item.attribute)) {
            continue;
        }
        if (S_ISREG(item.mode)) {
            int code = write_file(reader, item, buffer.mutableBytes, capacity);
            if (code) {
                return code;
            }
        } else {
            if (S_ISLNK(item.mode) && (!item.size || item.size > PATH_MAX)) {
                return EINVAL;
            }
            if (item.size > UINT32_MAX) {
                return EFBIG;
            }
            NSMutableData *data = [NSMutableData dataWithLength:item.size + S_ISLNK(item.mode)];
            if (fread(data.mutableBytes, 1, item.size, reader) != item.size) {
                return EIO;
            }
            if (S_ISLNK(item.mode)) {
                size_t length = strlen(data.bytes);
                if (!length || length + item.terminated != item.size) {
                    return EINVAL;
                }
            }
            item.value = data;
        }
    }
    if (getc(reader) != EOF || ferror(reader)) {
        return EIO;
    }
    for (DiskEntry *item in entries) {
        if (item.link && ![item.path isEqual:item.link] &&
            link(item.link.fileSystemRepresentation, item.path.fileSystemRepresentation)) {
            return errno;
        }
    }
    for (DiskEntry *item in entries) {
        if (S_ISLNK(item.mode) && symlink(item.value.bytes, item.path.fileSystemRepresentation)) {
            return errno;
        }
    }
    for (DiskEntry *item in entries) {
        if (!item.path || !item.attribute) {
            continue;
        }
        const char *path = item.path.fileSystemRepresentation;
        const char *name = item.attribute.UTF8String;
        if (item.alias) {
            NSMutableData *check = [NSMutableData dataWithLength:item.size];
            ssize_t size = getxattr(path, name, check.mutableBytes, check.length, 0, XATTR_NOFOLLOW);
            if (size < 0) {
                return errno;
            }
            if ((uint64_t)size != item.size || ![check isEqual:item.value]) {
                return EIO;
            }
        } else if (setxattr(path, name, item.value.bytes, item.size, 0, XATTR_NOFOLLOW)) {
            return errno;
        }
    }
    for (DiskEntry *item in entries) {
        if (item.path && !item.attribute && !item.link && !S_ISDIR(item.mode) &&
            fchmodat(AT_FDCWD, item.path.fileSystemRepresentation, item.mode & ALLPERMS, AT_SYMLINK_NOFOLLOW)) {
            return errno;
        }
    }
    if (chmod(volume.fileSystemRepresentation, 0755)) {
        return errno;
    }
    for (DiskEntry *item in entries) {
        int code = item.path && !item.attribute && !item.link && !S_ISDIR(item.mode) ? set_time(item) : 0;
        if (code) {
            return code;
        }
    }
    for (DiskEntry *item in directories.reverseObjectEnumerator) {
        if (chmod(item.path.fileSystemRepresentation, item.mode & ALLPERMS)) {
            return errno;
        }
        int code = set_time(item);
        if (code) {
            return code;
        }
    }
    return 0;
}

int image_extract(NSString *source, NSString *volume, NSError **error) {
    NSMutableArray *entries = [NSMutableArray array];
    __block uint64_t size = 0;
    int code = archive_tool(source, true, ^int(FILE *reader) {
        NSMutableArray *records = [NSMutableArray array];
        bool hfs = false;
        int result = read_listing(reader, records, &hfs);
        return result ?: disk_entries(records, hfs, volume, entries, &size);
    });
    if (code) {
        return code;
    }
    code = check_space(volume.stringByDeletingLastPathComponent, size, NULL, error);
    if (code) {
        return code;
    }
    if (mkdir(volume.fileSystemRepresentation, 0700)) {
        return errno;
    }
    code = archive_tool(source, false, ^int(FILE *reader) { return unpack(reader, entries, volume); });
    if (code) {
        [NSFileManager.defaultManager removeItemAtPath:volume error:NULL];
    }
    return code;
}
