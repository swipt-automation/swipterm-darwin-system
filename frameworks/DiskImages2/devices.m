#import "storage.h"
#include <sys/mount.h>

@interface SwiptermAttachedDeviceInfo : NSObject
@property(copy) NSURL *imageURL;
@property(copy) NSString *BSDName;
@property(copy) NSString *mountPoint;
@end

@implementation SwiptermAttachedDeviceInfo

+ (NSArray *)newDevicesArrayWithError:(NSError **)error {
    NSArray *images = storage_request(@{@"operation" : @"images"}, nil, error);
    if (!images) {
        return nil;
    }
    NSMutableArray *devices = [NSMutableArray array];
    for (NSDictionary *image in images) {
        SwiptermAttachedDeviceInfo *device = [self new];
        device.BSDName = [NSString stringWithFormat:@"disk%@", image[@"device"]];
        device.mountPoint = image[@"mount"];
        device.imageURL = [NSURL fileURLWithPath:image[@"source"] isDirectory:NO];
        [devices addObject:device];
    }
    return devices;
}

- (NSArray *)copyEntitiesList {
    NSMutableDictionary *entity = [@{@"BSD Name" : _BSDName} mutableCopy];
    entity[@"Mount Point"] = _mountPoint;
    return @[ entity ];
}

@end
