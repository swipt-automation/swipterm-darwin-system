#import "storage.h"
#include <sys/mount.h>

SWIPTERM_EXPORT
@interface SKMountParams : NSObject
@property BOOL recursive;
@property BOOL force;
@property BOOL raidTraverse;
@property BOOL readOnly;
@property BOOL noBrowse;
@property(copy) NSURL *mountPoint;
@property(strong) NSSet<NSString *> *allParams;
@end

@implementation SKMountParams
@end

SWIPTERM_EXPORT
@interface SKDiskImageAttachParams : NSObject
@property BOOL is4KBlockSize;
@property BOOL emulateExternalDisk;
@property NSInteger policy;
@property(strong) SKMountParams *mountParams;
@property BOOL readOnly;
@property BOOL stdinPassPhrase;
// Whether the image stays attached only as long as the SKDiskImage.
@property BOOL isManagedAttach;
@end

@implementation SKDiskImageAttachParams

- (instancetype)init {
    if ((self = [super init])) {
        _mountParams = [SKMountParams new];
    }
    return self;
}

@end

SWIPTERM_EXPORT
@interface SKDisk : NSObject
@property(strong) NSString *diskIdentifier;
@property(strong) NSString *mountPoint;
@property BOOL isDiskImage;
@end

@implementation SKDisk

- (instancetype)initWithImage:(NSDictionary *)image {
    if ((self = [super init])) {
        _diskIdentifier = [NSString stringWithFormat:@"disk%@", image[@"device"]];
        _mountPoint = image[@"mount"];
        _isDiskImage = YES;
    }
    return self;
}

@end

// Returns the attached image with a value under the key.
static NSDictionary *find_image(NSString *key, NSString *value) {
    for (NSDictionary *image in storage_request(@{@"operation" : @"images"}, nil, nil)) {
        if ([image[key] isEqual:value]) {
            return image;
        }
    }
    return nil;
}

static NSDictionary *image_at_path(NSString *path) {
    struct statfs volume;
    return statfs(path.fileSystemRepresentation, &volume) == 0 ? find_image(@"mount", @(volume.f_mntonname)) : nil;
}

static BOOL eject(NSString *source, NSError **error) {
    return [storage_request(
        @{@"operation" : @"eject",
          @"source" : source,
          @"unmount" : @YES,
          @"force" : @YES},
        nil, error) boolValue];
}

SWIPTERM_EXPORT
@interface SKDiskImage : NSObject
@property(strong, readonly) NSURL *imageURL;
@property(readonly) BOOL isAttached;
@end

static NSString *resolve_path(NSString *path) {
    char buffer[PATH_MAX];
    return realpath(path.fileSystemRepresentation, buffer) ? @(buffer) : path.stringByStandardizingPath;
}

@implementation SKDiskImage {
    NSString *_source;
    dispatch_queue_t _queue;
    // storaged keeps a managed image attached while this is open.
    xpc_connection_t _handle;
}

- (void)dealloc {
    if (_handle) {
        storage_send(_handle, _queue, @{@"operation" : @"release", @"source" : _source}, nil);
        xpc_connection_cancel(_handle);
    }
}

- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
    if (![url checkResourceIsReachableAndReturnError:error]) {
        return nil;
    }
    if ((self = [super init])) {
        _imageURL = url;
        _source = resolve_path(url.path);
        _queue = dispatch_queue_create("io.swipt.storaged", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)isAttached {
    return find_image(@"source", _source) != nil;
}

- (SKDisk *)attachWithParams:(SKDiskImageAttachParams *)params error:(NSError **)error {
    BOOL alreadyAttached = find_image(@"source", _source) != nil;
    NSDictionary *request = @{
        @"operation" : @"attach",
        @"source" : _source,
        @"managed" : @(params.isManagedAttach),
        @"writable" : @(!params.readOnly),
    };
    BOOL opened = NO;
    if (params.isManagedAttach && !_handle) {
        _handle = storage_connect(_queue, nil);
        opened = YES;
    }
    if (!(params.isManagedAttach ? storage_send(_handle, _queue, request, error)
                                 : storage_request(request, nil, error))) {
        if (opened) {
            xpc_connection_cancel(_handle);
            _handle = nil;
        }
        return nil;
    }
    NSString *mountPoint = params.mountParams.mountPoint.path;
    // An image that is mounted already stays where it is.
    if (mountPoint && !find_image(@"source", _source)[@"mount"]) {
        NSMutableDictionary *mountRequest = [@{
            @"operation" : @"mount",
            @"source" : _source,
            @"mount" : resolve_path(mountPoint),
            @"nobrowse" : @(params.mountParams.noBrowse),
        } mutableCopy];
        if (params.readOnly || params.mountParams.readOnly) {
            mountRequest[@"readonly"] = @YES;
        }
        if (!storage_request(mountRequest, nil, error)) {
            if (params.isManagedAttach) {
                storage_send(_handle, _queue, @{@"operation" : @"release", @"source" : _source}, nil);
            } else if (!alreadyAttached) {
                storage_request(@{@"operation" : @"eject", @"source" : _source}, nil, nil);
            }
            return nil;
        }
    }
    NSDictionary *image = find_image(@"source", _source);
    if (!image) {
        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENODEV userInfo:nil];
        }
        return nil;
    }
    return [[SKDisk alloc] initWithImage:image];
}

- (BOOL)ejectWithError:(NSError **)error {
    return eject(_source, error);
}

@end

SWIPTERM_EXPORT
@interface SKManager : NSObject
@end

@implementation SKManager

+ (instancetype)sharedManager {
    static SKManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [self new]; });
    return manager;
}

+ (instancetype)syncSharedManager {
    return [self sharedManager];
}

// Finds only disk images.
- (SKDisk *)diskForPath:(NSString *)path {
    NSDictionary *image = image_at_path(path);
    return image ? [[SKDisk alloc] initWithImage:image] : nil;
}

@end
