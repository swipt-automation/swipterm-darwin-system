#import "storaged.h"
#import "swipterm.h"
#include <errno.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

NSMutableDictionary *images;

// The runtime numbers its own mounts from 0x01000010.
static const dev_t device_base = 0x01008000;
static dev_t next_device = device_base;

@interface DiskImage : NSObject
@property(copy) NSString *source;
@property(copy) NSString *volume;
@property uid_t owner;
@property dev_t device;
@property bool temporary;
@end

@implementation DiskImage
@end

static NSDictionary<NSNumber *, NSString *> *mounted_volumes(void) {
    NSMutableDictionary *volumes = [NSMutableDictionary dictionary];
    struct statfs *mounts;
    int count = getmntinfo_r_np(&mounts, MNT_NOWAIT);
    for (int i = 0; i < count; ++i) {
        volumes[@(mounts[i].f_fsid.val[0])] = @(mounts[i].f_mntonname);
    }
    if (count) {
        free(mounts);
    }
    return volumes;
}

static NSString *mount_point(dev_t device) {
    return mounted_volumes()[@(device)];
}

bool images_start(NSError **error) {
    images = [NSMutableDictionary dictionary];
    // What an earlier instance attached is gone with it.
    NSDictionary *volumes = mounted_volumes();
    for (NSNumber *device in volumes) {
        if (device.intValue >= device_base && unmount([volumes[device] fileSystemRepresentation], MNT_FORCE)) {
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

bool image_attached(NSString *volume) {
    for (DiskImage *image in images.allValues) {
        if ([volume isEqual:image.volume]) {
            return true;
        }
    }
    return false;
}

static DiskImage *attach(NSString *source, NSString *volume, uid_t owner) {
    DiskImage *image = [DiskImage new];
    image.source = source;
    image.volume = volume;
    image.owner = owner;
    image.device = next_device++;
    return image;
}

static id mount_image(DiskImage *image, NSString *path, NSError **error) {
    if (swipterm_mount(image.volume.fileSystemRepresentation, path.fileSystemRepresentation, image.owner,
                       image.device)) {
        return failure(error, errno);
    }
    return mount_point(image.device);
}

id image_mount(NSString *source, NSString *volume, NSString *path, uid_t uid, NSError **error) {
    DiskImage *image = images[source];
    if (image && ![image.volume isEqual:volume]) {
        return failure(error, EBUSY);
    }
    NSString *current = image ? mount_point(image.device) : nil;
    if (current) {
        return current;
    }
    if (!image) {
        image = attach(source, volume, uid);
    }
    id mounted = mount_image(image, path, error);
    if (mounted) {
        images[source] = image;
    }
    return mounted;
}

static DiskImage *attach_file(NSString *source, uid_t uid, NSError **error) {
    struct stat info;
    if (stat(source.fileSystemRepresentation, &info)) {
        return failure(error, errno);
    }
    if (!S_ISREG(info.st_mode)) {
        return failure(error, EINVAL);
    }
    if (uid && !(info.st_mode & (uid == info.st_uid ? S_IRUSR : S_IROTH))) {
        return failure(error, EACCES);
    }
    NSString *volume = [IMAGE_STATE stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int code = image_extract(source, volume, nil, error);
    if (code) {
        return *error ? nil : failure(error, code);
    }
    DiskImage *image = attach(source, volume, uid);
    image.temporary = true;
    return image;
}

id image_request(NSDictionary *request, uid_t uid, NSError **error) {
    NSString *op = request[@"operation"];
    if ([op isEqual:@"images"]) {
        NSMutableArray *result = [NSMutableArray array];
        for (DiskImage *image in images.allValues) {
            NSMutableDictionary *entry = [@{@"source" : image.source, @"device" : @(image.device)} mutableCopy];
            entry[@"mount"] = mount_point(image.device);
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
        if (!image) {
            image = attach_file(source, uid, error);
            if (!image) {
                return nil;
            }
            images[source] = image;
        }
        return @(image.device);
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
        NSString *path = request[@"mount"];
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
        return mount_image(image, path, error);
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
        if ([op isEqual:@"unmount"]) {
            return @YES;
        }
        current = nil;
    }
    if ([op isEqual:@"eject"]) {
        if (current) {
            return failure(error, EBUSY);
        }
        if (image.temporary && ![NSFileManager.defaultManager removeItemAtPath:image.volume error:error]) {
            return nil;
        }
        [images removeObjectForKey:source];
        return @YES;
    }
    return failure(error, ENOTSUP);
}
