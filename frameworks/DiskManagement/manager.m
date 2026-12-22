#import <DiskArbitration/DiskArbitration.h>
#import <Foundation/Foundation.h>
#import "storage.h"
#include <Security/Authorization.h>
#include <libproc.h>
#include <unistd.h>

// On macOS 26C60 DMNSError returns nil for every disk status.
SWIPTERM_EXPORT NSError *DMNSError(int) {
    return nil;
}

SWIPTERM_EXPORT
@interface DMManager : NSObject
+ (instancetype)sharedManagerForThread;
@property(nonatomic) DASessionRef defaultDASession;
@property(nonatomic, weak) id delegate;
@property(nonatomic, weak) id clientDelegate;
- (DADiskRef)copyDiskForMountPoint:(NSString *)path error:(int *)error CF_RETURNS_RETAINED;
@end

@implementation DMManager {
    id _session;
}

+ (instancetype)sharedManagerForThread {
    NSMutableDictionary *dictionary = NSThread.currentThread.threadDictionary;
    NSString *key = NSStringFromClass(self);
    id manager = dictionary[key];
    if (!manager) {
        dictionary[key] = manager = [self new];
    }
    return manager;
}

- (void)setDefaultDASession:(DASessionRef)session {
    _session = (__bridge id)session;
}

- (DASessionRef)defaultDASession {
    return (__bridge DASessionRef)_session;
}

- (DADiskRef)copyDiskForMountPoint:(NSString *)path error:(int *)error {
    id session = _session ?: CFBridgingRelease(DASessionCreate(NULL));
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    DADiskRef disk = DADiskCreateFromVolumePath(NULL, (__bridge DASessionRef)session, (__bridge CFURLRef)url);
    // Disk Arbitration also accepts a directory inside a volume. DiskManagement requires the mount point.
    int status = disk ? 0 : -69878;
    if (disk) {
        NSDictionary *description = CFBridgingRelease(DADiskCopyDescription(disk));
        NSURL *mount = description[(__bridge NSString *)kDADiskDescriptionVolumePathKey];
        if (![mount.path.stringByStandardizingPath isEqualToString:url.path.stringByStandardizingPath]) {
            CFRelease(disk);
            disk = NULL;
            status = -69854;
        }
    }
    if (error) {
        *error = status;
    }
    return disk;
}

static NSDictionary *attachedImage(NSString *device, NSString *mount, NSError **error) {
    NSArray *images = storage_request(@{@"operation" : @"images"}, nil, error);
    for (NSDictionary *image in images) {
        if (device && ![[NSString stringWithFormat:@"disk%@", image[@"device"]] isEqual:device]) {
            continue;
        }
        if (mount && ![image[@"mount"] isEqual:mount]) {
            continue;
        }
        return image;
    }
    if (images) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENODEV userInfo:nil];
    }
    return nil;
}

static BOOL diskResult(NSDictionary **out, NSString *action, NSString *target, int code, pid_t pid) {
    if (out) {
        NSMutableDictionary *result = [@{@"Action" : action, @"Target" : target} mutableCopy];
        if ([action isEqual:@"Eject"]) {
            if (code == EBUSY) {
                result[@"Action"] = @"Unmount";
                result[@"Error"] = @(-69888);
            } else {
                result[@"Error"] = @(code);
            }
        }
        if (!code) {
            result[@"Dissenter"] = @0;
        } else if (pid) {
            result[@"Dissenter"] = @1;
            result[@"DissenterPID"] = @(pid);
            struct proc_bsdshortinfo info;
            if (pid == getpid()) {
                result[@"DissenterPPID"] = @(getppid());
            } else if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)) {
                result[@"DissenterPPID"] = @(info.pbsi_ppid);
            }
            result[@"DissenterStatus"] = code == ENOENT ? @((int)kDAReturnBadArgument) : @(unix_err(code));
        } else if (!result[@"Error"]) {
            result[@"Error"] = @(code);
        }
        *out = result;
    }
    return !code;
}

- (BOOL)mountDisk:(DADiskRef)disk
        entireDisk:(BOOL)entire
            atPath:(NSString *)path
          readOnly:(BOOL)readOnly
    otherArguments:(NSArray *)arguments
           timeout:(double)timeout
         errorDict:(NSDictionary **)error {
    NSString *device = @(DADiskGetBSDName(disk));
    if (entire || !readOnly || arguments.count) {
        return diskResult(error, @"Mount", device, ENOTSUP, 0);
    }
    if (!path.isAbsolutePath || !isfinite(timeout) || timeout <= 0) {
        return diskResult(error, @"Mount", device, EINVAL, 0);
    }
    NSTimeInterval deadline = NSDate.timeIntervalSinceReferenceDate + timeout;
    NSError *issue = nil;
    NSDictionary *image = attachedImage(device, nil, &issue);
    if ([image[@"mount"] isEqual:path]) {
        if (error) {
            *error = @{@"Action" : @"Mount", @"Target" : device};
        }
        return YES;
    }
    id mounted = image ? storage_request(@{
        @"operation" : @"mount",
        @"source" : image[@"source"],
        @"device" : image[@"device"],
        @"mount" : path,
        @"deadline" : @(deadline)
    },
                                         nil, &issue)
                       : nil;
    int code = mounted ? 0 : (int)issue.code ?: EIO;
    return diskResult(error, @"Mount", device, code, code == ENOENT ? getpid() : 0);
}

- (BOOL)unmountVolumePath:(NSURL *)url force:(BOOL)force errorDict:(NSDictionary **)error {
    NSError *issue = nil;
    NSString *path = url.path.stringByStandardizingPath;
    NSString *target = url.absoluteString;
    if (!url.isFileURL || !path.isAbsolutePath) {
        return diskResult(error, @"Unmount", target, EINVAL, 0);
    }
    NSDictionary *image = attachedImage(nil, path, &issue);
    id result = image ? storage_request(@{
        @"operation" : @"unmount",
        @"source" : image[@"source"],
        @"device" : image[@"device"],
        @"mount" : path,
        @"force" : @(force)
    },
                                        nil, &issue)
                      : nil;
    int code = issue ? (int)issue.code : result ? 0 : EIO;
    return diskResult(error, @"Unmount", target, code, code == EBUSY ? [result[@"busy"] intValue] : 0);
}

- (BOOL)ejectDisk:(DADiskRef)disk errorDict:(NSDictionary **)error {
    NSString *device = @(DADiskGetBSDName(disk));
    AuthorizationRef auth = NULL;
    if (AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment, kAuthorizationFlagDefaults, &auth)) {
        return diskResult(error, @"Eject", device, -69812, 0);
    }
    NSError *issue = nil;
    NSDictionary *image = attachedImage(device, nil, &issue);
    id result = image ? storage_request(@{
        @"operation" : @"eject",
        @"source" : image[@"source"],
        @"device" : image[@"device"],
        @"unmount" : @YES
    },
                                        nil, &issue)
                      : nil;
    AuthorizationFree(auth, kAuthorizationFlagDefaults);
    int code = issue ? (int)issue.code : result ? 0 : EIO;
    return diskResult(error, @"Eject", device, code, code == EBUSY ? [result[@"busy"] intValue] : 0);
}

@end
