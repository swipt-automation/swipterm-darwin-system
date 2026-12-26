#import "storaged.h"
#import "swipterm.h"
#include <errno.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

// The attached disk images by source.
static NSMutableDictionary *images;

// The runtime numbers its own mounts from 0x01000010.
static const dev_t device_base = 0x01008000;
static dev_t next_device = device_base;

@interface DiskImage : NSObject
@property(copy) NSString *source;
@property(copy) NSString *volume;
// The record of the component that the image belongs to.
@property(copy) NSDictionary *component;
@property uid_t owner;
@property dev_t device;
@property bool temporary;
// The processes that keep the image attached. Unset if it stays attached until a request ejects it.
@property(strong) NSMutableSet<NSNumber *> *holders;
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

bool image_attached(NSString *source) {
    @synchronized(images) {
        return images[source] != nil;
    }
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
            image = attach(source, volume, uid);
            image.component = component;
        }
        NSString *path = [NSString stringWithFormat:@"%@/%@-v%@.%@", CRYPTEX_MOUNTS, component[@"bundle"],
                                                    component[@"version"], [NSUUID.UUID.UUIDString substringToIndex:6]];
        id mounted = mount_image(image, path, error);
        if (mounted) {
            images[source] = image;
        }
        return mounted;
    }
}

static DiskImage *attach_file(NSString *source, uid_t uid, NSError **error) {
    struct stat info;
    int code = check_readable(source, uid, &info);
    if (code) {
        return failure(error, code);
    }
    NSString *volume = [IMAGE_STATE stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    code = image_extract(source, volume, error);
    if (code) {
        return *error ? nil : failure(error, code);
    }
    DiskImage *image = attach(source, volume, uid);
    image.temporary = true;
    return image;
}

static bool detach(DiskImage *image, NSError **error) {
    if (image.temporary && ![NSFileManager.defaultManager removeItemAtPath:image.volume error:error]) {
        return false;
    }
    [images removeObjectForKey:image.source];
    return true;
}

static void release_image(DiskImage *image, pid_t pid) {
    @synchronized(images) {
        [image.holders removeObject:@(pid)];
        if (!image.holders || image.holders.count || images[image.source] != image) {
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
}

static void hold_image(DiskImage *image, pid_t pid) {
    if ([image.holders containsObject:@(pid)]) {
        return;
    }
    [image.holders addObject:@(pid)];
    dispatch_source_t exit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT,
                                                    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_event_handler(exit, ^{
        dispatch_source_cancel(exit);
        release_image(image, pid);
    });
    dispatch_activate(exit);
}

static id perform(NSDictionary *request, uid_t uid, pid_t pid, NSError **error) {
    NSString *op = request[@"operation"];
    if ([op isEqual:@"images"]) {
        NSMutableArray *result = [NSMutableArray array];
        for (DiskImage *image in images.allValues) {
            NSMutableDictionary *entry = [@{@"source" : image.source, @"device" : @(image.device)} mutableCopy];
            entry[@"mount"] = mount_point(image.device);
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
        if (!image) {
            image = attach_file(source, uid, error);
            if (!image) {
                return nil;
            }
            image.holders = managed ? [NSMutableSet set] : nil;
            images[source] = image;
        }
        if (!managed) {
            image.holders = nil;
        } else if (image.holders) {
            hold_image(image, pid);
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
        return detach(image, error) ? @YES : nil;
    }
    return failure(error, ENOTSUP);
}

id image_request(NSDictionary *request, uid_t uid, pid_t pid, NSError **error) {
    @synchronized(images) {
        return perform(request, uid, pid, error);
    }
}
