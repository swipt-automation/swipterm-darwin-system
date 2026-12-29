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
// Whether the image stays attached only until the process exits.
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

@implementation SKDiskImage

- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
    if (![url checkResourceIsReachableAndReturnError:error]) {
        return nil;
    }
    if ((self = [super init])) {
        _imageURL = url;
    }
    return self;
}

- (BOOL)isAttached {
    return find_image(@"source", _imageURL.path) != nil;
}

- (SKDisk *)attachWithParams:(SKDiskImageAttachParams *)params error:(NSError **)error {
    NSString *source = _imageURL.path;
    if (!storage_request(@{@"operation" : @"attach", @"source" : source, @"managed" : @(params.isManagedAttach)}, nil,
                         error)) {
        return nil;
    }
    NSString *mountPoint = params.mountParams.mountPoint.path;
    if (mountPoint && ![image_at_path(mountPoint)[@"source"] isEqual:source] &&
        !storage_request(@{@"operation" : @"mount", @"source" : source, @"mount" : mountPoint}, nil, error)) {
        return nil;
    }
    return [[SKDisk alloc] initWithImage:find_image(@"source", source)];
}

- (BOOL)ejectWithError:(NSError **)error {
    return eject(_imageURL.path, error);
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
