#import <AVFAudio/AVFAudio.h>
#import <CoreAudio/CoreAudio.h>
#import <objc/runtime.h>

#include "audio_authorization.h"

@interface SwiptermAudioApplication : NSObject
@property(readonly, nonatomic, getter=isInputMuted) BOOL inputMuted;
@property(readonly) AVAudioApplicationRecordPermission recordPermission;
@end

@implementation SwiptermAudioApplication {
    BOOL (^_handler)(BOOL);
}

static const AudioObjectPropertyAddress input_mute = {
    kAudioHardwarePropertyProcessInputMute,
    kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain,
};

+ (instancetype)sharedInstance {
    static SwiptermAudioApplication *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (AVAudioApplicationRecordPermission)recordPermission {
    switch (audio_authorization(false)) {
    case audio_authorized:
        return AVAudioApplicationRecordPermissionGranted;
    case audio_undetermined:
        return AVAudioApplicationRecordPermissionUndetermined;
    default:
        return AVAudioApplicationRecordPermissionDenied;
    }
}

+ (void)requestRecordPermissionWithCompletionHandler:(void (^)(BOOL granted))handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                   ^{ handler(audio_authorization(true) == audio_authorized); });
}

- (BOOL)isInputMuted {
    UInt32 muted = false;
    UInt32 size = sizeof(muted);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &input_mute, 0, nullptr, &size, &muted);
    return muted;
}

- (BOOL)setInputMuted:(BOOL)muted error:(NSError **)error {
    BOOL (^handler)(BOOL);
    @synchronized(self) {
        handler = _handler;
    }
    UInt32 value = muted;
    OSStatus status = handler != nil && !handler(muted) ? kAudioHardwareIllegalOperationError : noErr;
    status =
        status ?: AudioObjectSetPropertyData(kAudioObjectSystemObject, &input_mute, 0, nullptr, sizeof(value), &value);
    if (status != noErr) {
        if (error != nil) {
            *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        }
        return NO;
    }
    // Hosts before iOS 17 have neither.
    if (&AVAudioApplicationInputMuteStateChangeNotification != nullptr) {
        [NSNotificationCenter.defaultCenter postNotificationName:AVAudioApplicationInputMuteStateChangeNotification
                                                          object:self
                                                        userInfo:@{AVAudioApplicationMuteStateKey : @(muted)}];
    }
    return YES;
}

- (BOOL)setInputMuteStateChangeHandler:(BOOL (^)(BOOL))handler error:(NSError **)error {
    (void)error;
    @synchronized(self) {
        _handler = [handler copy];
    }
    return YES;
}

@end
