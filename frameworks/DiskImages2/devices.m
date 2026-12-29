#import "storage.h"
#include <sys/mount.h>

@interface SwiptermAttachedDeviceInfo : NSObject
@property(copy) NSURL *imageURL;
@property(copy) NSString *BSDName;
@property(copy) NSString *mountPoint;
@end

@implementation SwiptermAttachedDeviceInfo

- (instancetype)initWithImage:(NSDictionary *)image {
    if ((self = [super init])) {
        _BSDName = [NSString stringWithFormat:@"disk%@", image[@"device"]];
        _mountPoint = image[@"mount"];
        _imageURL = [NSURL fileURLWithPath:image[@"source"] isDirectory:NO];
    }
    return self;
}

- (instancetype)initWithBSDName:(NSString *)name error:(NSError **)error {
    for (NSDictionary *image in storage_request(@{@"operation" : @"images"}, nil, error)) {
        if ([[NSString stringWithFormat:@"disk%@", image[@"device"]] isEqual:name.lastPathComponent]) {
            return [self initWithImage:image];
        }
    }
    if (error && !*error) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOENT userInfo:nil];
    }
    return nil;
}

+ (NSArray *)newDevicesArrayWithError:(NSError **)error {
    NSArray *images = storage_request(@{@"operation" : @"images"}, nil, error);
    if (!images) {
        return nil;
    }
    NSMutableArray *devices = [NSMutableArray array];
    for (NSDictionary *image in images) {
        [devices addObject:[[self alloc] initWithImage:image]];
    }
    return devices;
}

- (NSArray *)copyEntitiesList {
    NSMutableDictionary *entity = [@{@"BSD Name" : _BSDName} mutableCopy];
    entity[@"Mount Point"] = _mountPoint;
    return @[ entity ];
}

@end
