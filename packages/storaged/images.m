#import "storaged.h"
#import "swipterm.h"
#include <bitstring.h>
#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <spawn.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// The attached disk images by source.
static NSMutableDictionary *images;

// The runtime numbers its own mounts from 0x01000010.
enum : dev_t {
    device_base = 0x01008000,
    device_limit = 0x01010000,
    device_count = device_limit - device_base,
};
static dev_t next_device = device_base;

@interface DiskImage : NSObject
@property(copy) NSString *source;
@property(copy) NSString *volume;
// The record of the component that the image belongs to.
@property(copy) NSDictionary *component;
@property uid_t owner;
@property dev_t device;
@property bool temporary;
// Whether changes of the volume are written to the image when it is ejected, and since when there may be any.
@property bool writable;
@property struct timespec extracted;
@property bool hidden;
@property pid_t pid;
// What the image says about itself: size, content, kind, name, caseSensitive, journaled and writable.
@property(copy) NSDictionary *information;
// The mount point that was made for the volume.
@property(copy) NSString *created;
// The clients that keep the image attached. Unset if it stays attached until a request ejects it.
@property(strong) NSMutableSet<StorageClient *> *holders;
@end

@implementation DiskImage
@end

@implementation StorageClient
@end

static NSDictionary<NSNumber *, NSString *> *mounted_volumes(void) {
    NSMutableDictionary *volumes = [NSMutableDictionary dictionary];
    struct statfs *mounts = NULL;
    int count = getmntinfo_r_np(&mounts, MNT_NOWAIT);
    for (int i = 0; i < count; ++i) {
        volumes[@(mounts[i].f_fsid.val[0])] = @(mounts[i].f_mntonname);
    }
    free(mounts);
    return volumes;
}

static NSString *mount_point(dev_t device) {
    return mounted_volumes()[@(device)];
}

static int image_tool(const char *operation, NSString *image, NSString *path) {
    char *argv[] = {"/usr/libexec/swipterm-diskimage", (char *)operation, (char *)image.fileSystemRepresentation,
                    (char *)path.fileSystemRepresentation, NULL};
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t child;
    int code = posix_spawn(&child, argv[0], NULL, &attributes, argv, *_NSGetEnviron());
    posix_spawnattr_destroy(&attributes);
    if (code) {
        return code;
    }
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) {
            return errno;
        }
    }
    // The tool exits with an error number.
    return WIFEXITED(status) ? WEXITSTATUS(status) : EIO;
}

static int own_tree(NSString *volume, uid_t uid, gid_t gid) {
    char *paths[] = {(char *)volume.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!stream) {
        return errno;
    }
    int code = 0;
    for (FTSENT *entry; !code && (entry = fts_read(stream));) {
        if (entry->fts_info == FTS_DP) {
            continue;
        }
        if (entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS) {
            code = entry->fts_errno;
            continue;
        }
        mode_t mode = entry->fts_statp->st_mode;
        // A change of the owner clears these bits.
        if (lchown(entry->fts_path, uid, gid) ||
            (mode & (S_ISUID | S_ISGID) && lchmod(entry->fts_path, mode & ALLPERMS))) {
            code = errno;
        }
    }
    fts_close(stream);
    return code;
}

static struct timespec max_ctime(NSString *volume) {
    struct timespec latest = {};
    char *paths[] = {(char *)volume.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!stream) {
        clock_gettime(CLOCK_REALTIME, &latest);
        return latest;
    }
    for (FTSENT *entry; (entry = fts_read(stream));) {
        if (entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS) {
            continue;
        }
        struct timespec time = entry->fts_statp->st_ctimespec;
        if (time.tv_sec > latest.tv_sec || (time.tv_sec == latest.tv_sec && time.tv_nsec > latest.tv_nsec)) {
            latest = time;
        }
    }
    fts_close(stream);
    return latest;
}

static bool volume_changed(DiskImage *image) {
    char *paths[] = {(char *)image.volume.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!stream) {
        return true;
    }
    bool changed = false;
    struct timespec since = image.extracted;
    for (FTSENT *entry; !changed && (entry = fts_read(stream));) {
        struct timespec time = entry->fts_statp->st_ctimespec;
        changed = entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS ||
                  time.tv_sec > since.tv_sec || (time.tv_sec == since.tv_sec && time.tv_nsec > since.tv_nsec);
    }
    fts_close(stream);
    return changed;
}

// Removes the mount point that was made for a volume that is no longer mounted.
static void remove_mount_point(DiskImage *image) {
    if (image.created && !mount_point(image.device)) {
        rmdir(image.created.fileSystemRepresentation);
        image.created = nil;
    }
}

// Makes a mount point for a volume called `name`, whose user is `uid`.
static NSString *make_mount_point(NSString *name, uid_t uid, NSError **error) {
    name = [name stringByReplacingOccurrencesOfString:@"/" withString:@":"];
    if (!name.length || [name isEqual:@"."] || [name isEqual:@".."]) {
        name = @"untitled";
    }
    for (int i = 0;; ++i) {
        NSString *path = [@"/Volumes" stringByAppendingPathComponent:i ? [NSString stringWithFormat:@"%@ %d", name, i]
                                                                       : name];
        if (!mkdir(path.fileSystemRepresentation, 0755)) {
            lchown(path.fileSystemRepresentation, uid, (gid_t)-1);
            return path;
        }
        if (errno != EEXIST) {
            return failure(error, errno);
        }
    }
}

bool images_start(NSError **error) {
    images = [NSMutableDictionary dictionary];
    // What an earlier instance attached is gone with it.
    NSDictionary<NSNumber *, NSString *> *volumes = mounted_volumes();
    NSArray<NSNumber *> *ordered = [volumes.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        NSUInteger left = volumes[a].length, right = volumes[b].length;
        return left > right ? NSOrderedAscending : left < right ? NSOrderedDescending : NSOrderedSame;
    }];
    for (NSNumber *device in ordered) {
        dev_t id = (dev_t)device.intValue;
        if (id >= device_base && id < device_limit &&
            unmount([volumes[device] fileSystemRepresentation], MNT_FORCE)) {
            failure(error, errno);
            return false;
        }
    }
    return remove_if_present(CRYPTEX_MOUNTS, error) && remove_if_present(IMAGE_STATE, error) &&
           [NSFileManager.defaultManager createDirectoryAtPath:IMAGE_STATE
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:error];
}

bool image_attached(NSString *source) {
    @synchronized(images) {
        return images[source] != nil;
    }
}

static DiskImage *attach(NSString *source, NSString *volume, uid_t owner, NSError **error) {
    bitstr_t bit_decl(used, device_count) = {};
    for (DiskImage *image in images.objectEnumerator) {
        dev_t device = image.device;
        bit_set(used, device - device_base);
    }
    for (dev_t attempt = 0; attempt < device_count; ++attempt) {
        dev_t device = next_device++;
        if (next_device >= device_limit) {
            next_device = device_base;
        }
        if (bit_test(used, device - device_base)) {
            continue;
        }
        DiskImage *image = [DiskImage new];
        image.source = source;
        image.volume = volume;
        image.owner = owner;
        image.device = device;
        return image;
    }
    return failure(error, ENOSPC);
}

static id mount_image(DiskImage *image, NSString *path, int flags, NSError **error) {
    if (swipterm_mount(image.volume.fileSystemRepresentation, path.fileSystemRepresentation, image.owner,
                       image.device, flags)) {
        return failure(error, errno);
    }
    image.hidden = (flags & MNT_DONTBROWSE) != 0;
    return mount_point(image.device);
}

id image_mount(NSString *source, NSString *volume, NSDictionary *component, uid_t uid, NSError **error) {
    @synchronized(images) {
        DiskImage *image = images[source];
        if (image && ![image.volume isEqual:volume]) {
            return failure(error, EBUSY);
        }
        NSString *current = image ? mount_point(image.device) : nil;
        if (current) {
            return current;
        }
        if (!image) {
            image = attach(source, volume, uid, error);
            if (!image) {
                return nil;
            }
            image.component = component;
        }
        NSString *path = [NSString stringWithFormat:@"%@/%@-v%@.%@", CRYPTEX_MOUNTS, component[@"bundle"],
                                                    component[@"version"], [NSUUID.UUID.UUIDString substringToIndex:6]];
        id mounted = mount_image(image, path, MNT_RDONLY | MNT_DONTBROWSE, error);
        if (mounted) {
            images[source] = image;
        }
        return mounted;
    }
}

// Sparse images are not known to the tool that extracts images.
static bool is_sparse(NSString *file) {
    char magic[4];
    int fd = open(file.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    bool sparse = fd >= 0 && read(fd, magic, 4) == 4 && !memcmp(magic, "sprs", 4);
    if (fd >= 0) {
        close(fd);
    }
    return sparse;
}

static DiskImage *attach_file(NSString *source, uid_t uid, bool writable, NSError **error) {
    struct stat info;
    bool bundle = !stat(source.fileSystemRepresentation, &info) && S_ISDIR(info.st_mode);
    int code = check_readable(bundle ? [source stringByAppendingPathComponent:@"Info.plist"] : source, uid, &info);
    if (code) {
        return failure(error, code);
    }
    NSString *volume = [IMAGE_STATE stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    DiskImage *image = attach(source, volume, uid, error);
    if (!image) {
        return nil;
    }
    NSString *report = [volume stringByAppendingPathExtension:@"plist"];
    code = image_tool("probe", source, report);
    NSDictionary *information = code ? nil : [NSDictionary dictionaryWithContentsOfFile:report];
    unlink(report.fileSystemRepresentation);
    // As on macOS, an image that cannot be written to is attached read-only.
    writable = writable && [information[@"writable"] boolValue] &&
               (!uid || info.st_mode & (uid == info.st_uid ? S_IWUSR : S_IWOTH));
    if (bundle || is_sparse(source)) {
        NSString *raw = [volume stringByAppendingPathExtension:@"dmg"];
        code = code ?: image_tool("raw", source, raw) ?: image_extract(raw, volume, error);
        unlink(raw.fileSystemRepresentation);
    } else {
        code = code ?: image_extract(source, volume, error);
    }
    if (!code && writable) {
        code = own_tree(volume, uid, info.st_gid);
        if (code) {
            [NSFileManager.defaultManager removeItemAtPath:volume error:NULL];
        }
    }
    if (code) {
        return *error ? nil : failure(error, code);
    }
    image.temporary = true;
    image.writable = writable;
    image.information = information;
    image.extracted = writable ? max_ctime(volume) : (struct timespec){};
    return image;
}

static bool detach(DiskImage *image, NSError **error) {
    remove_mount_point(image);
    if (image.writable && volume_changed(image)) {
        int code = image_tool("update", image.source, image.volume);
        if (code) {
            failure(error, code);
            return false;
        }
        image.writable = false;
    }
    if (image.temporary && ![NSFileManager.defaultManager removeItemAtPath:image.volume error:error]) {
        return false;
    }
    [images removeObjectForKey:image.source];
    return true;
}

static void release_image(DiskImage *image, StorageClient *client) {
    if (![image.holders containsObject:client]) {
        return;
    }
    [image.holders removeObject:client];
    if (image.holders.count) {
        return;
    }
    NSString *path = mount_point(image.device);
    NSError *error = nil;
    if (path && swipterm_unmount(path.fileSystemRepresentation, MNT_FORCE, NULL)) {
        failure(&error, errno);
    } else {
        detach(image, &error);
    }
    if (error) {
        NSLog(@"eject %@: %@", image.source, error);
    }
}

void images_close(StorageClient *client) {
    @synchronized(images) {
        client.closed = true;
        for (DiskImage *image in images.allValues) {
            release_image(image, client);
        }
    }
}

static id perform(NSDictionary *request, uid_t uid, StorageClient *client, NSError **error) {
    NSString *op = request[@"operation"];
    // A volume may have been unmounted without a request.
    for (DiskImage *image in images.allValues) {
        remove_mount_point(image);
    }
    if ([op isEqual:@"images"]) {
        NSMutableArray *result = [NSMutableArray array];
        for (DiskImage *image in images.allValues) {
            NSMutableDictionary *entry = [@{@"source" : image.source, @"device" : @(image.device)} mutableCopy];
            NSString *mount = mount_point(image.device);
            [entry addEntriesFromDictionary:image.information];
            entry[@"mount"] = mount;
            entry[@"owner"] = @(image.owner);
            entry[@"writable"] = image.writable ? @YES : @NO;
            entry[@"nobrowse"] = mount && image.hidden ? @YES : @NO;
            entry[@"pid"] = @(image.pid);
            entry[@"bundle"] = image.component[@"bundle"];
            entry[@"version"] = image.component[@"version"];
            [result addObject:entry];
        }
        return result;
    }
    NSString *source = request[@"source"];
    if (![source isKindOfClass:NSString.class] || !source.isAbsolutePath) {
        return failure(error, EINVAL);
    }
    DiskImage *image = images[source];
    if ([op isEqual:@"attach"]) {
        bool managed = [request[@"managed"] boolValue];
        if (managed && client.closed) {
            return failure(error, ECONNABORTED);
        }
        if (!image) {
            image = attach_file(source, uid, [request[@"writable"] boolValue], error);
            if (!image) {
                return nil;
            }
            image.pid = client.pid;
            image.holders = managed ? [NSMutableSet set] : nil;
            images[source] = image;
        }
        if (!managed) {
            image.holders = nil;
        } else {
            [image.holders addObject:client];
        }
        return @(image.device);
    }
    if ([op isEqual:@"release"]) {
        if (image) {
            release_image(image, client);
        }
        return @YES;
    }
    if (!image || (request[@"device"] && ![request[@"device"] isEqual:@(image.device)])) {
        return failure(error, ENODEV);
    }
    if (uid && uid != image.owner) {
        return failure(error, EPERM);
    }
    NSString *current = mount_point(image.device);
    if ([op isEqual:@"mount"]) {
        if (request[@"deadline"] && [request[@"deadline"] doubleValue] <= NSDate.timeIntervalSinceReferenceDate) {
            return failure(error, ETIMEDOUT);
        }
        if (current) {
            return failure(error, EBUSY);
        }
        bool readonly = !image.writable;
        if (request[@"readonly"]) {
            readonly = [request[@"readonly"] boolValue];
            if (!readonly && !image.writable) {
                return failure(error, EROFS);
            }
        }
        int flags = (readonly ? MNT_RDONLY : 0) | ([request[@"nobrowse"] boolValue] ? MNT_DONTBROWSE : 0);
        NSString *path = request[@"mount"], *name = request[@"name"];
        if (!path) {
            // Without a path the volume is mounted where Finder would.
            name = [name isKindOfClass:NSString.class] ? name : image.information[@"name"];
            name = name.length ? name : @"untitled";
            path = make_mount_point(name, uid ?: image.owner, error);
            if (!path) {
                return nil;
            }
            image.created = path;
        } else {
            if (![path isKindOfClass:NSString.class] || !path.isAbsolutePath) {
                return failure(error, EINVAL);
            }
            struct stat info;
            if (lstat(path.fileSystemRepresentation, &info)) {
                return failure(error, errno);
            }
            if (!S_ISDIR(info.st_mode)) {
                return failure(error, ENOTDIR);
            }
            if (uid && uid != info.st_uid) {
                return failure(error, EPERM);
            }
            // The client has made the mount point for this volume.
            if ([request[@"remove"] boolValue]) {
                image.created = path;
            }
        }
        id mounted = mount_image(image, path, flags, error);
        if (!mounted) {
            remove_mount_point(image);
        }
        return mounted;
    }
    if ([op isEqual:@"unmount"] || ([op isEqual:@"eject"] && current && [request[@"unmount"] boolValue])) {
        if (!current || (request[@"mount"] && ![current isEqual:request[@"mount"]])) {
            return failure(error, EINVAL);
        }
        pid_t busy = 0;
        if (swipterm_unmount(current.fileSystemRepresentation, [request[@"force"] boolValue] ? MNT_FORCE : 0, &busy)) {
            failure(error, errno);
            return busy ? @{@"busy" : @(busy)} : nil;
        }
        remove_mount_point(image);
        if ([op isEqual:@"unmount"]) {
            return @YES;
        }
        current = nil;
    }
    if ([op isEqual:@"eject"]) {
        if (current) {
            return failure(error, EBUSY);
        }
        return detach(image, error) ? @YES : nil;
    }
    return failure(error, ENOTSUP);
}

id image_request(NSDictionary *request, uid_t uid, StorageClient *client, NSError **error) {
    @synchronized(images) {
        return perform(request, uid, client, error);
    }
}
