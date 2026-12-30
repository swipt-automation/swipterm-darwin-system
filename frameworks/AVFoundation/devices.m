#import "capture.h"

#include "audio_authorization.h"

static Class host_class(NSString *name) {
    return NSClassFromString(name);
}

static NSString *device_string(AudioObjectID object, AudioObjectPropertySelector selector) {
    CFStringRef value = nullptr;
    UInt32 size = sizeof(value);
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &value);
    return CFBridgingRelease(value);
}

static UInt32 device_number(AudioObjectID object, AudioObjectPropertySelector selector) {
    UInt32 value = 0;
    UInt32 size = sizeof(value);
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &value);
    return value;
}

@interface SwiptermCaptureDeviceFormat : NSObject
@property(nonatomic, readonly) AVMediaType mediaType;
@property(nonatomic, readonly) __attribute__((NSObject)) CMFormatDescriptionRef formatDescription;
@end

@implementation SwiptermCaptureDeviceFormat

- (instancetype)initWithDescription:(AudioStreamBasicDescription)description {
    self = [super init];
    _mediaType = AVMediaTypeAudio;
    CMAudioFormatDescriptionRef format = nullptr;
    CMAudioFormatDescriptionCreate(nullptr, &description, 0, nullptr, 0, nullptr, nullptr, &format);
    _formatDescription = format;
    return self;
}

- (void)dealloc {
    if (_formatDescription != nullptr) {
        CFRelease(_formatDescription);
    }
}

- (NSArray *)videoSupportedFrameRateRanges {
    return @[];
}

@end

@implementation SwiptermCaptureDevice {
    SwiptermCaptureDeviceFormat *_format;
}

- (instancetype)initWithObject:(AudioObjectID)object {
    self = [super init];
    _object = object;
    _uniqueID = device_string(object, kAudioDevicePropertyDeviceUID);
    AudioObjectPropertyAddress address = {kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput,
                                          kAudioObjectPropertyElementMain};
    UInt32 size = sizeof(_streamDescription);
    AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &_streamDescription);
    return _streamDescription.mChannelsPerFrame != 0 ? self : nil;
}

+ (NSArray<SwiptermCaptureDevice *> *)audioDevices {
    // As on macOS, a device is the same object for as long as it exists.
    static NSMutableDictionary<NSString *, SwiptermCaptureDevice *> *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ known = [NSMutableDictionary dictionary]; });
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    AudioObjectID objects[64];
    UInt32 size = sizeof(objects);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, objects) != noErr) {
        return @[];
    }
    NSMutableArray *devices = [NSMutableArray array];
    @synchronized(known) {
        for (UInt32 index = 0; index < size / sizeof(*objects); ++index) {
            SwiptermCaptureDevice *device = [[self alloc] initWithObject:objects[index]];
            if (device == nil) {
                continue;
            }
            SwiptermCaptureDevice *existing = known[device.uniqueID];
            if (existing.object != device.object) {
                known[device.uniqueID] = existing = device;
            }
            [devices addObject:existing];
        }
    }
    return devices;
}

+ (NSArray *)devices {
    return [self.audioDevices arrayByAddingObjectsFromArray:[self devicesWithMediaType:AVMediaTypeVideo]];
}

+ (NSArray *)devicesWithMediaType:(AVMediaType)type {
    return [type isEqual:AVMediaTypeAudio] ? self.audioDevices
                                           : [host_class(@"AVCaptureDevice") devicesWithMediaType:type] ?: @[];
}

+ (id)defaultDeviceWithMediaType:(AVMediaType)type {
    if (![type isEqual:AVMediaTypeAudio]) {
        return [host_class(@"AVCaptureDevice") defaultDeviceWithMediaType:type];
    }
    AudioObjectID chosen = device_number(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
    for (SwiptermCaptureDevice *device in self.audioDevices) {
        if (device.object == chosen) {
            return device;
        }
    }
    return nil;
}

+ (id)defaultDeviceWithDeviceType:(AVCaptureDeviceType)deviceType
                        mediaType:(AVMediaType)type
                         position:(AVCaptureDevicePosition)position {
    return [type isEqual:AVMediaTypeAudio] ? [self defaultDeviceWithMediaType:type]
                                           : [host_class(@"AVCaptureDevice") defaultDeviceWithDeviceType:deviceType
                                                                                               mediaType:type
                                                                                                position:position];
}

+ (id)deviceWithUniqueID:(NSString *)uniqueID {
    for (SwiptermCaptureDevice *device in self.audioDevices) {
        if ([device.uniqueID isEqual:uniqueID]) {
            return device;
        }
    }
    return [host_class(@"AVCaptureDevice") deviceWithUniqueID:uniqueID];
}

+ (AVAuthorizationStatus)authorizationStatusForMediaType:(AVMediaType)type {
    return [type isEqual:AVMediaTypeAudio] ? (AVAuthorizationStatus)audio_authorization(false)
                                           : [host_class(@"AVCaptureDevice") authorizationStatusForMediaType:type];
}

+ (void)requestAccessForMediaType:(AVMediaType)type completionHandler:(void (^)(BOOL))handler {
    if (![type isEqual:AVMediaTypeAudio]) {
        [host_class(@"AVCaptureDevice") requestAccessForMediaType:type completionHandler:handler];
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                   ^{ handler(audio_authorization(true) == audio_authorized); });
}

- (NSString *)localizedName {
    return device_string(_object, kAudioObjectPropertyName);
}

- (NSString *)manufacturer {
    return device_string(_object, kAudioObjectPropertyManufacturer);
}

- (NSString *)modelID {
    return device_string(_object, kAudioDevicePropertyModelUID);
}

- (int32_t)transportType {
    return (int32_t)device_number(_object, kAudioDevicePropertyTransportType);
}

- (BOOL)hasMediaType:(AVMediaType)type {
    return [type isEqual:AVMediaTypeAudio];
}

- (BOOL)supportsAVCaptureSessionPreset:(AVCaptureSessionPreset)preset {
    return [@[ AVCaptureSessionPresetHigh, AVCaptureSessionPresetMedium, AVCaptureSessionPresetLow ]
        containsObject:preset];
}

- (AVCaptureDeviceType)deviceType {
    // macOS before 14 and iOS before 17 have only the older name.
    return &AVCaptureDeviceTypeMicrophone != nullptr ? AVCaptureDeviceTypeMicrophone
                                                     : AVCaptureDeviceTypeBuiltInMicrophone;
}

- (AVCaptureDevicePosition)position {
    return AVCaptureDevicePositionUnspecified;
}

- (BOOL)isConnected {
    return device_number(_object, kAudioDevicePropertyDeviceIsAlive) != 0;
}

- (BOOL)isSuspended {
    return NO;
}

- (BOOL)isInUseByAnotherApplication {
    pid_t owner = (pid_t)device_number(_object, kAudioDevicePropertyHogMode);
    return owner > 0 && owner != getpid();
}

- (NSArray *)linkedDevices {
    return @[];
}

- (NSArray *)formats {
    @synchronized(self) {
        if (_format == nil) {
            _format = [[SwiptermCaptureDeviceFormat alloc] initWithDescription:_streamDescription];
        }
        return @[ _format ];
    }
}

- (id)activeFormat {
    return self.formats.firstObject;
}

- (void)setActiveFormat:(id)format {
    (void)format;
}

- (NSArray *)inputSources {
    return @[];
}

- (id)activeInputSource {
    return nil;
}

- (void)setActiveInputSource:(id)source {
    (void)source;
}

- (BOOL)lockForConfiguration:(NSError **)error {
    (void)error;
    return YES;
}

- (void)unlockForConfiguration {
}

- (NSString *)description {
    return [NSString
        stringWithFormat:@"<AVCaptureHALDevice: %p [%@][%@]>", (__bridge void *)self, self.localizedName, _uniqueID];
}

@end

// MARK: -

@interface SwiptermCaptureDeviceDiscoverySession : NSObject
@property(nonatomic, readonly) NSArray *devices;
@end

@implementation SwiptermCaptureDeviceDiscoverySession

+ (instancetype)discoverySessionWithDeviceTypes:(NSArray<AVCaptureDeviceType> *)types
                                      mediaType:(AVMediaType)mediaType
                                       position:(AVCaptureDevicePosition)position {
    SwiptermCaptureDeviceDiscoverySession *session = [[self alloc] init];
    NSMutableArray *devices = [NSMutableArray array];
    BOOL wantsMicrophones =
        [types containsObject:AVCaptureDeviceTypeBuiltInMicrophone] ||
        (&AVCaptureDeviceTypeMicrophone != nullptr && [types containsObject:AVCaptureDeviceTypeMicrophone]);
    if (wantsMicrophones && (mediaType == nil || [mediaType isEqual:AVMediaTypeAudio])) {
        [devices addObjectsFromArray:SwiptermCaptureDevice.audioDevices];
    }
    if (![mediaType isEqual:AVMediaTypeAudio]) {
        AVCaptureDeviceDiscoverySession *host = [host_class(@"AVCaptureDeviceDiscoverySession")
            discoverySessionWithDeviceTypes:types
                                  mediaType:mediaType ?: AVMediaTypeVideo
                                   position:position];
        [devices addObjectsFromArray:host.devices ?: @[]];
    }
    session->_devices = devices;
    return session;
}

- (NSArray *)supportedMultiCamDeviceSets {
    return @[];
}

@end
