#import <Foundation/Foundation.h>
#import <DiskArbitration/DiskArbitration.h>
#include <sys/mount.h>
#import "storage.h"

#define KEY(name) SWIPTERM_EXPORT const CFStringRef kDADiskDescription##name##Key = CFSTR("DA" #name)
KEY(VolumeKind);
KEY(VolumeMountable);
KEY(VolumeName);
KEY(VolumeNetwork);
KEY(VolumePath);
KEY(VolumeType);
KEY(VolumeUUID);
KEY(MediaBlockSize);
KEY(MediaBSDMajor);
KEY(MediaBSDMinor);
KEY(MediaBSDName);
KEY(MediaBSDUnit);
KEY(MediaContent);
KEY(MediaEjectable);
KEY(MediaIcon);
KEY(MediaKind);
KEY(MediaLeaf);
KEY(MediaName);
KEY(MediaPath);
KEY(MediaRemovable);
KEY(MediaSize);
KEY(MediaType);
KEY(MediaUUID);
KEY(MediaWhole);
KEY(MediaWritable);
KEY(MediaEncrypted);
KEY(MediaEncryptionDetail);
KEY(DeviceGUID);
KEY(DeviceInternal);
KEY(DeviceModel);
KEY(DevicePath);
KEY(DeviceProtocol);
KEY(DeviceRevision);
KEY(DeviceUnit);
KEY(DeviceVendor);
KEY(DeviceTDMLocked);
KEY(BusName);
KEY(BusPath);
KEY(RepairRunning);
SWIPTERM_EXPORT const CFStringRef kDADiskDescriptionFSKitPrefix = CFSTR("FS");

#define DESCRIPTION(name) (__bridge NSString *)kDADiskDescription##name##Key

SWIPTERM_EXPORT CFDictionaryRef kDADiskDescriptionMatchMediaUnformatted;
SWIPTERM_EXPORT CFDictionaryRef kDADiskDescriptionMatchMediaWhole;
SWIPTERM_EXPORT CFDictionaryRef kDADiskDescriptionMatchVolumeMountable;
SWIPTERM_EXPORT CFDictionaryRef kDADiskDescriptionMatchVolumeUnrecognized;
SWIPTERM_EXPORT CFArrayRef kDADiskDescriptionWatchVolumeName;
SWIPTERM_EXPORT CFArrayRef kDADiskDescriptionWatchVolumePath;

__attribute__((constructor)) static void initialize(void) {
    kDADiskDescriptionMatchMediaUnformatted = CFBridgingRetain(
        @{DESCRIPTION(MediaContent) : @"",
          DESCRIPTION(MediaWhole) : @YES});
    kDADiskDescriptionMatchMediaWhole = CFBridgingRetain(@{DESCRIPTION(MediaWhole) : @YES});
    kDADiskDescriptionMatchVolumeMountable = CFBridgingRetain(@{DESCRIPTION(VolumeMountable) : @YES});
    kDADiskDescriptionMatchVolumeUnrecognized = CFBridgingRetain(
        @{DESCRIPTION(VolumeMountable) : @NO,
          DESCRIPTION(MediaLeaf) : @YES});
    kDADiskDescriptionWatchVolumeName = CFBridgingRetain(@[ DESCRIPTION(VolumeName) ]);
    kDADiskDescriptionWatchVolumePath = CFBridgingRetain(@[ DESCRIPTION(VolumePath) ]);
}

@interface SwiptermDisk : NSObject
@property(copy) NSString *bsdName;
// With the path of the volume as a string: a URL would follow what is mounted there.
@property(copy) NSDictionary *info;
- (NSDictionary *)volumeDescription;
@property(strong) id session;
@end
@implementation SwiptermDisk

- (NSDictionary *)volumeDescription {
    NSMutableDictionary *result = [_info mutableCopy];
    NSString *path = result[DESCRIPTION(VolumePath)];
    if (path) {
        result[DESCRIPTION(VolumePath)] = [NSURL fileURLWithPath:path isDirectory:YES];
    }
    return result;
}

@end

// Use the guest's getfsstat so the device names, paths, and flags belong to
// this container even when two containers share the physical storage.
static NSDictionary<NSString *, SwiptermDisk *> *volumes(void) {
    int count = getfsstat(nullptr, 0, MNT_NOWAIT);
    if (count < 0) {
        return nil;
    }
    struct statfs *mounts = calloc((size_t)count + 8, sizeof(*mounts));
    if (!mounts) {
        return nil;
    }
    count = getfsstat(mounts, (int)((count + 8) * sizeof(*mounts)), MNT_NOWAIT);
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (int i = 0; i < count; i++) {
        const struct statfs *mount = &mounts[i];
        NSString *path = @(mount->f_mntonname);
        NSString *kind = @(mount->f_fstypename);
        SwiptermDisk *disk = [SwiptermDisk new];
        disk.bsdName = [NSString stringWithFormat:@"disk%u", (unsigned)mount->f_fsid.val[0]];
        disk.info = @{
            DESCRIPTION(MediaLeaf) : @YES,
            DESCRIPTION(MediaBSDName) : disk.bsdName,
            DESCRIPTION(VolumeKind) : kind,
            DESCRIPTION(VolumeType) : kind.uppercaseString,
            DESCRIPTION(VolumeMountable) : @YES,
            DESCRIPTION(VolumeName) : [path isEqual:@"/"] ? @"Macintosh HD" : path.lastPathComponent,
            DESCRIPTION(VolumeNetwork) : @(!(mount->f_flags & MNT_LOCAL)),
            DESCRIPTION(MediaWritable) : @(!(mount->f_flags & MNT_RDONLY)),
            DESCRIPTION(VolumePath) : path,
        };
        result[disk.bsdName] = disk;
    }
    free(mounts);
    return count < 0 ? nil : result;
}

typedef NS_ENUM(int, Event) { Appeared, Disappeared, Changed, Approval, Idle };
@interface SwiptermDiskObserver : NSObject
@property Event event;
@property void *callback;
@property void *context;
@property(copy) NSDictionary *match;
@property(copy) NSArray *watch;
@property BOOL initialized;
@end
@implementation SwiptermDiskObserver
@end

@interface SwiptermDiskSession : NSObject
@property(strong) NSMutableArray<SwiptermDiskObserver *> *observers;
@property(copy) NSDictionary<NSString *, SwiptermDisk *> *previous;
@property(strong) dispatch_queue_t queue;
@property(strong) dispatch_source_t timer;
@property(strong) id runLoop;
@property(nonatomic) CFRunLoopTimerRef runLoopTimer;
@property(copy) NSString *mode;
- (void)unschedule;
@end

@implementation SwiptermDiskSession

- (instancetype)init {
    if ((self = [super init])) {
        _observers = [NSMutableArray array];
    }
    return self;
}

- (void)scan {
    NSDictionary *current = volumes();
    if (!current) {
        return;
    }
    @synchronized(self) {
        NSDictionary *old = self.previous;
        self.previous = current;
        for (SwiptermDiskObserver *entry in [self.observers copy]) {
            BOOL initial = !entry.initialized;
            entry.initialized = YES;
            if (entry.event == Idle) {
                if (initial) {
                    ((void (*)(void *))entry.callback)(entry.context);
                }
                continue;
            }
            if (entry.event == Approval) {
                continue;
            }
            NSDictionary *source = entry.event == Disappeared ? old : current;
            for (NSString *key in source) {
                SwiptermDisk *disk = source[key];
                BOOL matches = YES;
                NSDictionary *description = entry.match.count ? [disk volumeDescription] : nil;
                for (NSString *field in entry.match) {
                    if (![entry.match[field] isEqual:description[field]]) {
                        matches = NO;
                    }
                }
                if (!matches) {
                    continue;
                }
                DADiskRef ref = (__bridge DADiskRef)disk;
                if (entry.event == Appeared && (initial || !old[key])) {
                    ((DADiskAppearedCallback)entry.callback)(ref, entry.context);
                } else if (entry.event == Disappeared && !current[key]) {
                    ((DADiskDisappearedCallback)entry.callback)(ref, entry.context);
                } else if (entry.event == Changed && old[key]) {
                    SwiptermDisk *before = old[key];
                    NSMutableArray *changes = [NSMutableArray array];
                    for (NSString *field in entry.watch ?: disk.info.allKeys) {
                        if (![disk.info[field] isEqual:before.info[field]]) {
                            [changes addObject:field];
                        }
                    }
                    if (changes.count) {
                        ((DADiskDescriptionChangedCallback)entry.callback)(ref, (__bridge CFArrayRef)changes,
                                                                           entry.context);
                    }
                }
            }
        }
    }
}

- (void)perform:(void (^)(void))block {
    @synchronized(self) {
        if (_queue) {
            dispatch_async(_queue, block);
        } else if (_runLoop) {
            CFRunLoopPerformBlock((__bridge CFRunLoopRef)_runLoop, (__bridge CFStringRef)_mode, block);
            CFRunLoopWakeUp((__bridge CFRunLoopRef)_runLoop);
        }
    }
}

- (void)unschedule {
    if (_timer) {
        dispatch_source_cancel(_timer);
    }
    _timer = nil;
    _queue = nil;
    if (_runLoopTimer) {
        CFRunLoopTimerInvalidate(_runLoopTimer);
        CFRelease(_runLoopTimer);
        _runLoopTimer = NULL;
    }
    _runLoop = nil;
    _mode = nil;
}

- (void)dealloc {
    [self unschedule];
}

@end

SWIPTERM_EXPORT DASessionRef DASessionCreate(CFAllocatorRef allocator) {
    (void)allocator;
    return (__bridge_retained DASessionRef)[SwiptermDiskSession new];
}

SWIPTERM_EXPORT void DASessionSetDispatchQueue(DASessionRef session, dispatch_queue_t queue) {
    SwiptermDiskSession *s = (__bridge SwiptermDiskSession *)session;
    @synchronized(s) {
        [s unschedule];
        if (!queue) {
            return;
        }
        s.queue = queue;
        s.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        __weak SwiptermDiskSession *weak = s;
        dispatch_source_set_event_handler(s.timer, ^{ [weak scan]; });
        dispatch_source_set_timer(s.timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 8);
        dispatch_resume(s.timer);
    }
}

SWIPTERM_EXPORT void DASessionScheduleWithRunLoop(DASessionRef session, CFRunLoopRef loop, CFStringRef mode) {
    SwiptermDiskSession *s = (__bridge SwiptermDiskSession *)session;
    @synchronized(s) {
        [s unschedule];
        s.mode = (__bridge NSString *)mode;
        s.runLoop = (__bridge id)loop;
        // A scheduled session keeps an otherwise empty worker run loop alive between events.
        __weak SwiptermDiskSession *weak = s;
        s.runLoopTimer =
            CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent(), 1, 0, 0, ^(CFRunLoopTimerRef timer) {
                (void)timer;
                [weak scan];
            });
        CFRunLoopAddTimer(loop, s.runLoopTimer, mode);
    }
}

SWIPTERM_EXPORT void DASessionUnscheduleFromRunLoop(DASessionRef session, CFRunLoopRef loop, CFStringRef mode) {
    SwiptermDiskSession *s = (__bridge SwiptermDiskSession *)session;
    @synchronized(s) {
        if (s.runLoop == (__bridge id)loop && [s.mode isEqual:(__bridge NSString *)mode]) {
            [s unschedule];
        }
    }
}

SWIPTERM_EXPORT DADiskRef DADiskCreateFromBSDName(CFAllocatorRef allocator, DASessionRef session, const char *name) {
    (void)allocator;
    NSString *bsd = @(name).lastPathComponent;
    SwiptermDisk *disk = volumes()[bsd];
    if (!disk) {
        for (NSDictionary *image in storage_request(@{@"operation" : @"images"}, nil, NULL)) {
            if (![[NSString stringWithFormat:@"disk%@", image[@"device"]] isEqual:bsd]) {
                continue;
            }
            disk = [SwiptermDisk new];
            disk.bsdName = bsd;
            disk.info = @{
                DESCRIPTION(MediaLeaf) : @YES,
                DESCRIPTION(MediaBSDName) : bsd,
                DESCRIPTION(VolumeMountable) : @YES,
                DESCRIPTION(VolumeNetwork) : @NO,
                DESCRIPTION(MediaWritable) : @NO
            };
            break;
        }
    }
    disk.session = (__bridge id)session;
    return (__bridge_retained DADiskRef)disk;
}

SWIPTERM_EXPORT DADiskRef DADiskCreateFromVolumePath(CFAllocatorRef allocator, DASessionRef session, CFURLRef path) {
    (void)allocator;
    struct statfs info;
    if (statfs(((__bridge NSURL *)path).fileSystemRepresentation, &info)) {
        return nullptr;
    }
    SwiptermDisk *disk = volumes()[[NSString stringWithFormat:@"disk%u", (unsigned)info.f_fsid.val[0]]];
    disk.session = (__bridge id)session;
    return (__bridge_retained DADiskRef)disk;
}

SWIPTERM_EXPORT const char *DADiskGetBSDName(DADiskRef disk) {
    return ((__bridge SwiptermDisk *)disk).bsdName.UTF8String;
}

SWIPTERM_EXPORT CFDictionaryRef DADiskCopyDescription(DADiskRef disk) {
    return (__bridge_retained CFDictionaryRef)[(__bridge SwiptermDisk *)disk volumeDescription];
}

SWIPTERM_EXPORT DADissenterRef DADissenterCreate(CFAllocatorRef allocator, DAReturn status, CFStringRef string) {
    (void)allocator;
    return (__bridge_retained DADissenterRef) @{@"status" : @(status), @"string" : (__bridge NSString *)string ?: @""};
}

SWIPTERM_EXPORT DAReturn DADissenterGetStatus(DADissenterRef dissenter) {
    return [((__bridge NSDictionary *)dissenter)[@"status"] intValue];
}

SWIPTERM_EXPORT CFStringRef DADissenterGetStatusString(DADissenterRef dissenter) {
    return (__bridge CFStringRef)((__bridge NSDictionary *)dissenter)[@"string"];
}

static void observe(DASessionRef session, Event event, CFDictionaryRef match, CFArrayRef watch, void *callback,
                    void *context) {
    SwiptermDiskSession *s = (__bridge SwiptermDiskSession *)session;
    SwiptermDiskObserver *entry = [SwiptermDiskObserver new];
    entry.event = event;
    entry.match = (__bridge NSDictionary *)match;
    entry.watch = (__bridge NSArray *)watch;
    entry.callback = callback;
    entry.context = context;
    @synchronized(s) {
        [s.observers addObject:entry];
    }
}

SWIPTERM_EXPORT void DARegisterDiskAppearedCallback(DASessionRef s, CFDictionaryRef m, DADiskAppearedCallback fn,
                                                    void *ctx) {
    observe(s, Appeared, m, nullptr, fn, ctx);
}

SWIPTERM_EXPORT void DARegisterDiskDisappearedCallback(DASessionRef s, CFDictionaryRef m, DADiskDisappearedCallback fn,
                                                       void *ctx) {
    observe(s, Disappeared, m, nullptr, fn, ctx);
}

SWIPTERM_EXPORT void DARegisterDiskDescriptionChangedCallback(DASessionRef s, CFDictionaryRef m, CFArrayRef w,
                                                              DADiskDescriptionChangedCallback fn, void *ctx) {
    observe(s, Changed, m, w, fn, ctx);
}

SWIPTERM_EXPORT void DARegisterDiskUnmountApprovalCallback(DASessionRef s, CFDictionaryRef m,
                                                           DADiskUnmountApprovalCallback fn, void *ctx) {
    observe(s, Approval, m, nullptr, fn, ctx);
}

SWIPTERM_EXPORT void DARegisterIdleCallback(DASessionRef s, void (*fn)(void *), void *ctx) {
    observe(s, Idle, nullptr, nullptr, fn, ctx);
}

SWIPTERM_EXPORT void DAUnregisterCallback(DASessionRef session, void *callback, void *context) {
    SwiptermDiskSession *s = (__bridge SwiptermDiskSession *)session;
    @synchronized(s) {
        for (SwiptermDiskObserver *entry in [s.observers copy]) {
            if (entry.callback == callback && entry.context == context) {
                [s.observers removeObject:entry];
            }
        }
    }
}

SWIPTERM_EXPORT void DAUnregisterApprovalCallback(DASessionRef session, void *callback, void *context) {
    DAUnregisterCallback(session, callback, context);
}

static DAReturn disk_status(NSError *error) {
    if (![error.domain isEqual:NSPOSIXErrorDomain]) {
        return kDAReturnError;
    }
    switch (error.code) {
    case EBUSY:
        return kDAReturnBusy;
    case EPERM:
        return kDAReturnNotPermitted;
    case EINVAL:
        return kDAReturnNotMounted;
    case ENODEV:
        return kDAReturnNotFound;
    default:
        return unix_err((int)error.code);
    }
}

// The container's own volumes stay mounted; only those of attached images can go.
static void request_disk(DADiskRef ref, NSDictionary *operation, void (*callback)(DADiskRef, DADissenterRef, void *),
                         void *context) {
    SwiptermDisk *disk = (__bridge SwiptermDisk *)ref;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *error = nil;
        NSDictionary *image = storage_image(disk.bsdName, nil, &error);
        if (image) {
            NSMutableDictionary *request = [operation mutableCopy];
            request[@"source"] = image[@"source"];
            request[@"device"] = image[@"device"];
            storage_request(request, nil, &error);
        }
        if (!callback) {
            return;
        }
        id dissenter = error ? CFBridgingRelease(DADissenterCreate(nullptr, disk_status(error),
                                                                   (__bridge CFStringRef)error.localizedDescription))
                             : nil;
        [(SwiptermDiskSession *)disk.session
            perform:^{ callback((__bridge DADiskRef)disk, (__bridge DADissenterRef)dissenter, context); }];
    });
}

SWIPTERM_EXPORT void DADiskUnmount(DADiskRef disk, DADiskUnmountOptions options, DADiskUnmountCallback callback,
                                   void *context) {
    BOOL force = (options & kDADiskUnmountOptionForce) != 0;
    request_disk(disk, @{@"operation" : @"unmount", @"force" : @(force)}, callback, context);
}

SWIPTERM_EXPORT void DADiskEject(DADiskRef disk, DADiskEjectOptions options, DADiskEjectCallback callback,
                                 void *context) {
    (void)options;
    request_disk(disk, @{@"operation" : @"eject"}, callback, context);
}
