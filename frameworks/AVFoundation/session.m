#import "capture.h"

@implementation SwiptermCaptureInputPort

- (instancetype)initWithInput:(SwiptermCaptureInput *)input {
    self = [super init];
    _input = input;
    _enabled = YES;
    return self;
}

- (AVMediaType)mediaType {
    return AVMediaTypeAudio;
}

- (CMFormatDescriptionRef)formatDescription {
    return [[((SwiptermCaptureDeviceInput *)_input).device valueForKey:@"activeFormat"] formatDescription];
}

- (CMClockRef)clock {
    return CMClockGetHostTimeClock();
}

- (AVCaptureDeviceType)sourceDeviceType {
    return [((SwiptermCaptureDeviceInput *)_input).device valueForKey:@"deviceType"];
}

- (AVCaptureDevicePosition)sourceDevicePosition {
    return AVCaptureDevicePositionUnspecified;
}

@end

@implementation SwiptermCaptureInput

- (NSArray *)ports {
    return @[];
}

@end

@implementation SwiptermCaptureDeviceInput {
    NSArray *_ports;
}

+ (instancetype)deviceInputWithDevice:(id)device error:(NSError **)error {
    return [[self alloc] initWithDevice:device error:error];
}

- (instancetype)initWithDevice:(id)device error:(NSError **)error {
    self = [super init];
    if (![device isKindOfClass:SwiptermCaptureDevice.class]) {
        if (error != nil) {
            *error = [NSError errorWithDomain:AVFoundationErrorDomain
                                         code:AVErrorApplicationIsNotAuthorizedToUseDevice
                                     userInfo:@{AVErrorDeviceKey : device ?: NSNull.null}];
        }
        return nil;
    }
    _device = device;
    _ports = @[ [[SwiptermCaptureInputPort alloc] initWithInput:self] ];
    return self;
}

- (NSArray *)ports {
    return _ports;
}

- (NSArray *)portsWithMediaType:(AVMediaType)mediaType
               sourceDeviceType:(AVCaptureDeviceType)deviceType
           sourceDevicePosition:(AVCaptureDevicePosition)position {
    (void)deviceType;
    (void)position;
    return mediaType == nil || [mediaType isEqual:AVMediaTypeAudio] ? _ports : @[];
}

@end

// MARK: - Connections

@interface SwiptermCaptureAudioChannel : NSObject
@property(nonatomic) float averagePowerLevel;
@property(nonatomic) float peakHoldLevel;
@property(nonatomic) float volume;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@end

@implementation SwiptermCaptureAudioChannel

- (instancetype)init {
    self = [super init];
    _volume = 1;
    _enabled = YES;
    _averagePowerLevel = _peakHoldLevel = -120;
    return self;
}

@end

@implementation SwiptermCaptureConnection {
    AudioQueueRef _queue;
    dispatch_queue_t _delivery;
    CMAudioFormatDescriptionRef _format;
    AudioStreamBasicDescription _description;
    NSArray<SwiptermCaptureAudioChannel *> *_audioChannels;
}

+ (instancetype)connectionWithInputPorts:(NSArray *)ports output:(SwiptermCaptureOutput *)output {
    return [[self alloc] initWithInputPorts:ports output:output];
}

- (instancetype)initWithInputPorts:(NSArray<SwiptermCaptureInputPort *> *)ports output:(SwiptermCaptureOutput *)output {
    self = [super init];
    _inputPorts = [ports copy];
    _output = output;
    _enabled = YES;
    _delivery = dispatch_queue_create("AVCaptureConnection", DISPATCH_QUEUE_SERIAL);
    NSMutableArray *channels = [NSMutableArray array];
    for (UInt32 channel = 0; channel < self.device.streamDescription.mChannelsPerFrame; ++channel) {
        [channels addObject:[[SwiptermCaptureAudioChannel alloc] init]];
    }
    _audioChannels = channels;
    return self;
}

- (void)dealloc {
    [self stop];
    if (_format != nullptr) {
        CFRelease(_format);
    }
}

- (SwiptermCaptureDevice *)device {
    return ((SwiptermCaptureDeviceInput *)_inputPorts.firstObject.input).device;
}

- (NSArray *)audioChannels {
    AudioQueueLevelMeterState levels[_audioChannels.count];
    UInt32 size = sizeof(levels);
    @synchronized(self) {
        if (_queue != nullptr && _description.mChannelsPerFrame == _audioChannels.count &&
            AudioQueueGetProperty(_queue, kAudioQueueProperty_CurrentLevelMeterDB, levels, &size) == noErr) {
            for (NSUInteger index = 0; index < _audioChannels.count; ++index) {
                _audioChannels[index].averagePowerLevel = levels[index].mAveragePower;
                _audioChannels[index].peakHoldLevel = levels[index].mPeakPower;
            }
        }
    }
    return _audioChannels;
}

- (BOOL)isActive {
    @synchronized(self) {
        return _queue != nullptr;
    }
}

- (id)videoPreviewLayer {
    return nil;
}

- (BOOL)isVideoMirroringSupported {
    return NO;
}

- (BOOL)isVideoOrientationSupported {
    return NO;
}

- (BOOL)isVideoStabilizationSupported {
    return NO;
}

- (void)applyChannelsToBuffer:(AudioQueueBufferRef)buffer {
    if (_description.mFormatID != kAudioFormatLinearPCM || _description.mBytesPerFrame == 0 ||
        _description.mChannelsPerFrame != _audioChannels.count || _audioChannels.count == 0) {
        return;
    }
    UInt32 frames = buffer->mAudioDataByteSize / _description.mBytesPerFrame;
    UInt32 size = _description.mBytesPerFrame / _description.mChannelsPerFrame;
    AudioFormatFlags kind = _description.mFormatFlags &
                            (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian);
    for (NSUInteger channel = 0; channel < _audioChannels.count; ++channel) {
        float gain = _audioChannels[channel].enabled ? _audioChannels[channel].volume : 0;
        uint8_t *sample = (uint8_t *)buffer->mAudioData + channel * size;
        for (UInt32 frame = 0; gain != 1 && frame < frames; ++frame, sample += _description.mBytesPerFrame) {
            if (gain == 0) {
                memset(sample, 0, size);
            } else if ((kind & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian)) == kAudioFormatFlagIsFloat &&
                       size == sizeof(float)) {
                float value;
                memcpy(&value, sample, sizeof(value));
                value *= gain;
                memcpy(sample, &value, sizeof(value));
            } else if (kind == kAudioFormatFlagIsSignedInteger && size == sizeof(int16_t)) {
                int16_t value;
                memcpy(&value, sample, sizeof(value));
                double scaled = value * (double)gain;
                value = scaled >= INT16_MAX ? INT16_MAX : scaled <= INT16_MIN ? INT16_MIN : (int16_t)scaled;
                memcpy(sample, &value, sizeof(value));
            } else if (kind == kAudioFormatFlagIsSignedInteger && size == sizeof(int32_t)) {
                int32_t value;
                memcpy(&value, sample, sizeof(value));
                double scaled = value * (double)gain;
                value = scaled >= INT32_MAX ? INT32_MAX : scaled <= INT32_MIN ? INT32_MIN : (int32_t)scaled;
                memcpy(sample, &value, sizeof(value));
            }
        }
    }
}

- (void)deliver:(AudioQueueBufferRef)buffer
           time:(const AudioTimeStamp *)time
        packets:(UInt32)count
    description:(const AudioStreamPacketDescription *)packets {
    if (count == 0 || !_enabled || !_inputPorts.firstObject.enabled) {
        return;
    }
    [self applyChannelsToBuffer:buffer];
    CMBlockBufferRef data = nullptr;
    CMSampleBufferRef samples = nullptr;
    OSStatus status =
        CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, buffer->mAudioDataByteSize, nullptr, nullptr, 0,
                                           buffer->mAudioDataByteSize, kCMBlockBufferAssureMemoryNowFlag, &data);
    status = status ?: CMBlockBufferReplaceDataBytes(buffer->mAudioData, data, 0, buffer->mAudioDataByteSize);
    status = status
                 ?: CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        nullptr, data, _format, count, CMClockMakeHostTimeFromSystemUnits(time->mHostTime), packets,
                        &samples);
    if (status == noErr) {
        [_output receiveSamples:samples fromConnection:self];
        CFRelease(samples);
    }
    if (data != nullptr) {
        CFRelease(data);
    }
}

- (OSStatus)start {
    SwiptermCaptureDevice *device = self.device;
    _description = device.streamDescription;
    NSDictionary *settings = _output.sampleSettings;
    if (settings.count != 0) {
        NSMutableDictionary *complete = [@{
            AVFormatIDKey : @(kAudioFormatLinearPCM),
            AVSampleRateKey : @(_description.mSampleRate),
            AVNumberOfChannelsKey : @(_description.mChannelsPerFrame),
            AVLinearPCMBitDepthKey : @16,
            AVLinearPCMIsFloatKey : @NO,
            AVLinearPCMIsBigEndianKey : @NO,
            AVLinearPCMIsNonInterleaved : @NO,
        } mutableCopy];
        [complete addEntriesFromDictionary:settings];
        AVAudioFormat *format = [[AVAudioFormat alloc] initWithSettings:complete];
        if (format == nil) {
            return kAudioFormatUnsupportedDataFormatError;
        }
        _description = *format.streamDescription;
        if (_description.mFormatID == kAudioFormatLinearPCM &&
            _description.mFormatFlags & kAudioFormatFlagIsNonInterleaved) {
            _description.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved;
            _description.mBytesPerFrame *= _description.mChannelsPerFrame;
            _description.mBytesPerPacket = _description.mBytesPerFrame;
        }
    }
    AudioQueueRef queue = nullptr;
    __weak SwiptermCaptureConnection *weakSelf = self;
    OSStatus status = AudioQueueNewInputWithDispatchQueue(
        &queue, &_description, 0, _delivery,
        ^(AudioQueueRef source, AudioQueueBufferRef buffer, const AudioTimeStamp *time, UInt32 packets,
          const AudioStreamPacketDescription *descriptions) {
            [weakSelf deliver:buffer time:time packets:packets description:descriptions];
            AudioQueueEnqueueBuffer(source, buffer, 0, nullptr);
        });
    if (status != noErr) {
        return status;
    }
    CFStringRef uid = (__bridge CFStringRef)device.uniqueID;
    UInt32 metering = true;
    AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
    AudioQueueSetProperty(queue, kAudioQueueProperty_EnableLevelMetering, &metering, sizeof(metering));
    // As many frames as the capture of macOS puts in a buffer.
    UInt32 size = 512 * _description.mBytesPerFrame;
    if (size == 0) {
        UInt32 length = sizeof(size);
        AudioQueueGetProperty(queue, kAudioQueueProperty_MaximumOutputPacketSize, &size, &length);
    }
    for (int index = 0; status == noErr && index < 8; ++index) {
        AudioQueueBufferRef buffer;
        status = AudioQueueAllocateBuffer(queue, size, &buffer);
        status = status ?: AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
    }
    status = status ?: AudioQueueStart(queue, nullptr);
    if (status == noErr) {
        // The encoder knows its cookie and the rest of the format by now.
        UInt32 length = sizeof(_description);
        AudioQueueGetProperty(queue, kAudioQueueProperty_StreamDescription, &_description, &length);
        UInt32 cookie_size = 0;
        NSMutableData *cookie = nil;
        if (_description.mFormatID != kAudioFormatLinearPCM &&
            AudioQueueGetPropertySize(queue, kAudioQueueProperty_MagicCookie, &cookie_size) == noErr) {
            cookie = [NSMutableData dataWithLength:cookie_size];
            AudioQueueGetProperty(queue, kAudioQueueProperty_MagicCookie, cookie.mutableBytes, &cookie_size);
        }
        CMAudioFormatDescriptionRef format = nullptr;
        status = CMAudioFormatDescriptionCreate(nullptr, &_description, 0, nullptr, cookie.length, cookie.bytes,
                                                nullptr, &format);
        dispatch_sync(_delivery, ^{
            if (self->_format != nullptr) {
                CFRelease(self->_format);
            }
            self->_format = format;
        });
    }
    if (status != noErr) {
        AudioQueueDispose(queue, true);
        return status;
    }
    @synchronized(self) {
        _queue = queue;
    }
    return noErr;
}

- (void)stop {
    AudioQueueRef queue;
    @synchronized(self) {
        queue = _queue;
        _queue = nullptr;
    }
    if (queue == nullptr) {
        return;
    }
    AudioQueueStop(queue, true);
    dispatch_sync(_delivery, ^{});
    AudioQueueDispose(queue, true);
    [_output connectionDidStop:self];
}

@end

// MARK: - Sessions

@interface SwiptermCaptureSession : NSObject
@property(nonatomic, copy) AVCaptureSessionPreset sessionPreset;
@property(nonatomic, readonly, getter=isRunning) BOOL running;
@end

@implementation SwiptermCaptureSession {
    NSMutableArray<SwiptermCaptureInput *> *_inputs;
    NSMutableArray<SwiptermCaptureOutput *> *_outputs;
    NSMutableArray<SwiptermCaptureConnection *> *_connections;
    NSMutableSet<SwiptermCaptureConnection *> *_started;
    unsigned _configurations;
}

- (instancetype)init {
    self = [super init];
    _sessionPreset = AVCaptureSessionPresetHigh;
    _inputs = [NSMutableArray array];
    _outputs = [NSMutableArray array];
    _connections = [NSMutableArray array];
    _started = [NSMutableSet set];
    return self;
}

- (void)dealloc {
    for (SwiptermCaptureConnection *connection in _started) {
        [connection stop];
    }
}

- (BOOL)canSetSessionPreset:(AVCaptureSessionPreset)preset {
    return [@[ AVCaptureSessionPresetHigh, AVCaptureSessionPresetMedium, AVCaptureSessionPresetLow ]
        containsObject:preset];
}

- (NSArray *)inputs {
    @synchronized(self) {
        return [_inputs copy];
    }
}

- (NSArray *)outputs {
    @synchronized(self) {
        return [_outputs copy];
    }
}

- (NSArray *)connections {
    @synchronized(self) {
        return [_connections copy];
    }
}

// Has the connections run that belong to the configuration if the session does.
- (void)update {
    @synchronized(self) {
        if (_configurations != 0) {
            return;
        }
        for (SwiptermCaptureConnection *connection in _started.allObjects) {
            if (!_running || ![_connections containsObject:connection]) {
                [connection stop];
                [_started removeObject:connection];
            }
        }
        for (SwiptermCaptureConnection *connection in _running ? [_connections copy] : @[]) {
            if ([_started containsObject:connection]) {
                continue;
            }
            OSStatus status = [connection start];
            if (status == noErr) {
                [_started addObject:connection];
                continue;
            }
            NSError *cause = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
            NSError *error = [NSError errorWithDomain:AVFoundationErrorDomain
                                                 code:AVErrorUnknown
                                             userInfo:@{NSUnderlyingErrorKey : cause}];
            [NSNotificationCenter.defaultCenter postNotificationName:AVCaptureSessionRuntimeErrorNotification
                                                              object:self
                                                            userInfo:@{AVCaptureSessionErrorKey : error}];
        }
    }
}

- (BOOL)canAddInput:(id)input {
    return [input isKindOfClass:SwiptermCaptureDeviceInput.class] && ![self.inputs containsObject:input];
}

- (void)require:(BOOL)possible action:(NSString *)action {
    if (!possible) {
        [NSException raise:NSInvalidArgumentException format:@"*** -[AVCaptureSession %@] is not possible", action];
    }
}

- (void)connectInput:(SwiptermCaptureInput *)input output:(SwiptermCaptureOutput *)output {
    if (input.ports.count != 0) {
        [self addConnection:[[SwiptermCaptureConnection alloc] initWithInputPorts:input.ports output:output]];
    }
}

- (void)addInputWithNoConnections:(SwiptermCaptureInput *)input {
    @synchronized(self) {
        [self require:[self canAddInput:input] action:@"addInput:"];
        [_inputs addObject:input];
    }
}

- (void)addInput:(SwiptermCaptureInput *)input {
    @synchronized(self) {
        [self addInputWithNoConnections:input];
        for (SwiptermCaptureOutput *output in _outputs) {
            if (output.connections.count == 0) {
                [self connectInput:input output:output];
            }
        }
    }
}

- (void)removeInput:(SwiptermCaptureInput *)input {
    @synchronized(self) {
        for (SwiptermCaptureConnection *connection in self.connections) {
            if (connection.inputPorts.firstObject.input == input) {
                [self removeConnection:connection];
            }
        }
        [_inputs removeObject:input];
    }
}

- (BOOL)canAddOutput:(id)output {
    return [output isKindOfClass:SwiptermCaptureOutput.class] && ![self.outputs containsObject:output];
}

- (void)addOutputWithNoConnections:(SwiptermCaptureOutput *)output {
    @synchronized(self) {
        [self require:[self canAddOutput:output] action:@"addOutput:"];
        [_outputs addObject:output];
    }
}

- (void)addOutput:(SwiptermCaptureOutput *)output {
    @synchronized(self) {
        [self addOutputWithNoConnections:output];
        if (_inputs.count != 0) {
            [self connectInput:_inputs.firstObject output:output];
        }
    }
}

- (void)removeOutput:(SwiptermCaptureOutput *)output {
    @synchronized(self) {
        for (SwiptermCaptureConnection *connection in output.connections) {
            [self removeConnection:connection];
        }
        [_outputs removeObject:output];
    }
}

- (BOOL)canAddConnection:(id)connection {
    return [connection isKindOfClass:SwiptermCaptureConnection.class] && ![self.connections containsObject:connection];
}

- (void)addConnection:(SwiptermCaptureConnection *)connection {
    @synchronized(self) {
        [self require:[self canAddConnection:connection] action:@"addConnection:"];
        [_connections addObject:connection];
        [connection.output attachConnection:connection];
        [self update];
    }
}

- (void)removeConnection:(SwiptermCaptureConnection *)connection {
    @synchronized(self) {
        [_connections removeObject:connection];
        [self update];
        [connection.output detachConnection:connection];
    }
}

- (void)beginConfiguration {
    @synchronized(self) {
        ++_configurations;
    }
}

- (void)commitConfiguration {
    @synchronized(self) {
        if (_configurations != 0) {
            --_configurations;
        }
        [self update];
    }
}

- (void)setRunning:(BOOL)running {
    @synchronized(self) {
        if (_running == running) {
            return;
        }
        [self willChangeValueForKey:@"running"];
        _running = running;
        [self update];
        [self didChangeValueForKey:@"running"];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:running ? AVCaptureSessionDidStartRunningNotification
                                                                     : AVCaptureSessionDidStopRunningNotification
                                                      object:self];
}

- (void)startRunning {
    [self setRunning:YES];
}

- (void)stopRunning {
    [self setRunning:NO];
}

- (BOOL)isInterrupted {
    return NO;
}

- (CMClockRef)synchronizationClock {
    return CMClockGetHostTimeClock();
}

- (CMClockRef)masterClock {
    return CMClockGetHostTimeClock();
}

- (float)hardwareCost {
    return 0;
}

@end
