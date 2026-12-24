#import <AVFAudio/AVFAudio.h>

// The app routes the audio of its container, so there is nothing to arbitrate.
@interface SwiptermAudioRoutingArbiter : NSObject
@end

@implementation SwiptermAudioRoutingArbiter

+ (instancetype)sharedRoutingArbiter {
    static SwiptermAudioRoutingArbiter *arbiter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ arbiter = [[self alloc] init]; });
    return arbiter;
}

- (void)beginArbitrationWithCategory:(AVAudioRoutingArbitrationCategory)category
                   completionHandler:(void (^)(BOOL, NSError *))handler {
    (void)category;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ handler(NO, nil); });
}

- (void)leaveArbitration {
}

@end
