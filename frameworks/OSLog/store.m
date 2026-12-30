#import <Foundation/Foundation.h>

// Of the host, whose header would declare the method as its own.
@interface OSLogStore : NSObject
@end

// The log of the device is not the container's, and logd only gives it to processes with an entitlement: the answer is
// the one of macOS to a process that may not read it.
@implementation OSLogStore (SwiptermMacOS)

+ (instancetype)localStoreAndReturnError:(NSError **)error {
    enum { ERROR_NOT_ENTITLED = 9 };
    if (error) {
        *error = [NSError errorWithDomain:@"OSLogErrorDomain"
                                     code:ERROR_NOT_ENTITLED
                                 userInfo:@{
                                     NSLocalizedDescriptionKey : @"Client lacks entitlement to perform operation"
                                 }];
    }
    return nil;
}

@end
