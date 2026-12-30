#import <Foundation/Foundation.h>
#import "swipterm.h"

// Nothing assesses programs of the container before they run: every one is a developer tool, and every URL has the
// exception already.

SWIPTERM_EXPORT NSErrorDomain const EPErrorDomain = @"EPErrorDomain";

enum { EPErrorGeneric = 1 };
enum { EPDeveloperToolStatusAuthorized = 3 };

SWIPTERM_EXPORT
@interface EPDeveloperTool : NSObject
@property(readonly) NSInteger authorizationStatus;
@end

@implementation EPDeveloperTool

- (NSInteger)authorizationStatus {
    return EPDeveloperToolStatusAuthorized;
}

- (void)requestDeveloperToolAccessWithCompletionHandler:(void (^)(BOOL granted))handler {
    if (!handler) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ handler(YES); });
}

@end

SWIPTERM_EXPORT
@interface EPExecutionPolicy : NSObject
@end

@implementation EPExecutionPolicy

- (BOOL)addPolicyExceptionForURL:(NSURL *)url error:(NSError **)error {
    NSError *underlying;
    if (url.isFileURL && [url checkResourceIsReachableAndReturnError:&underlying]) {
        return YES;
    }
    if (error) {
        *error = [NSError errorWithDomain:EPErrorDomain
                                     code:EPErrorGeneric
                                 userInfo:underlying ? @{NSUnderlyingErrorKey : underlying} : nil];
    }
    return NO;
}

@end
