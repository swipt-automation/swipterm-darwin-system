#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#include <mach/mach_time.h>
#include <os/lock.h>

// The recorder of the host records in its audio services, which do not know the permission of the container.
@interface SwiptermAudioRecorder : NSObject
@property(readonly) NSURL *url;
@property(readonly) NSDictionary<NSString *, id> *settings;
@property(readonly) AVAudioFormat *format;
@property(weak) id<AVAudioRecorderDelegate> delegate;
@property(getter=isMeteringEnabled, nonatomic) BOOL meteringEnabled;
@end

@implementation SwiptermAudioRecorder {
    AudioFileTypeID _fileType;
    AVAudioFormat *_captureFormat;
    AudioQueueRef _queue;
    dispatch_queue_t _writer;
    dispatch_source_t _limit;
    ExtAudioFileRef _file;
    AudioQueueLevelMeterState *_levels;
    os_unfair_lock _lock;
    SInt64 _writtenFrames;
    BOOL _recording;
    BOOL _failed;
}

static NSError *error_with(OSStatus status) {
    return [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
}

static AudioFileTypeID type_of_extension(NSString *extension) {
    AudioFileTypeID types[8] = {};
    UInt32 size = sizeof(types);
    CFStringRef value = (__bridge CFStringRef)extension;
    OSStatus status =
        AudioFileGetGlobalInfo(kAudioFileGlobalInfo_TypesForExtension, sizeof(value), &value, &size, types);
    return status == noErr && size >= sizeof(*types) ? types[0] : kAudioFileCAFType;
}

- (instancetype)initWithURL:(NSURL *)url settings:(NSDictionary<NSString *, id> *)settings error:(NSError **)error {
    NSMutableDictionary *complete = [@{
        AVFormatIDKey : @(kAudioFormatLinearPCM),
        AVSampleRateKey : @44100,
        AVNumberOfChannelsKey : @2,
        AVLinearPCMBitDepthKey : @16,
        AVLinearPCMIsFloatKey : @NO,
        AVLinearPCMIsBigEndianKey : @NO,
        AVLinearPCMIsNonInterleaved : @NO,
    } mutableCopy];
    [complete addEntriesFromDictionary:settings ?: @{}];
    return [self initWithURL:url
                    settings:complete
                      format:[[AVAudioFormat alloc] initWithSettings:complete]
                       error:error];
}

- (instancetype)initWithURL:(NSURL *)url format:(AVAudioFormat *)format error:(NSError **)error {
    return [self initWithURL:url settings:format.settings format:format error:error];
}

- (instancetype)initWithURL:(NSURL *)url
                   settings:(NSDictionary<NSString *, id> *)settings
                     format:(AVAudioFormat *)format
                      error:(NSError **)error {
    self = [super init];
    _url = [url copy];
    _settings = [settings copy];
    _format = format;
    _lock = OS_UNFAIR_LOCK_INIT;
    NSNumber *type = settings[AVAudioFileTypeKey];
    _fileType = type != nil ? type.unsignedIntValue : type_of_extension(url.pathExtension);
    OSStatus status = format == nil ? kAudioFormatUnsupportedDataFormatError : noErr;
    if (status == noErr) {
        _captureFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                          sampleRate:format.sampleRate
                                                            channels:format.channelCount
                                                         interleaved:YES];
        _levels = calloc(format.channelCount, sizeof(*_levels));
        _writer = dispatch_queue_create("AVAudioRecorder", DISPATCH_QUEUE_SERIAL);
        status = [self createQueue];
    }
    if (status != noErr) {
        if (error != nil) {
            *error = error_with(status);
        }
        return nil;
    }
    return self;
}

- (void)dealloc {
    if (_limit != nil) {
        dispatch_source_cancel(_limit);
    }
    if (_queue != nullptr) {
        AudioQueueDispose(_queue, true);
    }
    if (_file != nullptr) {
        ExtAudioFileDispose(_file);
    }
    free(_levels);
}

- (OSStatus)createQueue {
    __weak SwiptermAudioRecorder *weakSelf = self;
    OSStatus status = AudioQueueNewInputWithDispatchQueue(&_queue, _captureFormat.streamDescription, 0, _writer,
                                                          ^(AudioQueueRef queue, AudioQueueBufferRef buffer,
                                                            const AudioTimeStamp *time, UInt32 packets,
                                                            const AudioStreamPacketDescription *descriptions) {
                                                              (void)time;
                                                              (void)descriptions;
                                                              [weakSelf writeBuffer:buffer frames:packets];
                                                              AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
                                                          });
    UInt32 size = (UInt32)(_captureFormat.sampleRate / 20) * _captureFormat.streamDescription->mBytesPerFrame;
    for (int index = 0; status == noErr && index < 4; ++index) {
        AudioQueueBufferRef buffer;
        status = AudioQueueAllocateBuffer(_queue, size, &buffer);
        status = status ?: AudioQueueEnqueueBuffer(_queue, buffer, 0, nullptr);
    }
    return status;
}

static void set_encoder(ExtAudioFileRef file, AudioConverterPropertyID property, NSNumber *value) {
    AudioConverterRef converter = nullptr;
    UInt32 size = sizeof(converter);
    ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter);
    if (value != nil && converter != nullptr) {
        UInt32 number = value.unsignedIntValue;
        AudioConverterSetProperty(converter, property, sizeof(number), &number);
        CFArrayRef configuration = nullptr;
        ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig, sizeof(configuration), &configuration);
    }
}

- (OSStatus)createFile {
    NSDictionary *strategies = @{
        AVAudioBitRateStrategy_Constant : @(kAudioCodecBitRateControlMode_Constant),
        AVAudioBitRateStrategy_LongTermAverage : @(kAudioCodecBitRateControlMode_LongTermAverage),
        AVAudioBitRateStrategy_VariableConstrained : @(kAudioCodecBitRateControlMode_VariableConstrained),
        AVAudioBitRateStrategy_Variable : @(kAudioCodecBitRateControlMode_Variable),
    };
    const AudioStreamBasicDescription *client = _captureFormat.streamDescription;
    OSStatus status = ExtAudioFileCreateWithURL((__bridge CFURLRef)_url, _fileType, _format.streamDescription,
                                                _format.channelLayout.layout, kAudioFileFlags_EraseFile, &_file);
    status = status ?: ExtAudioFileSetProperty(_file, kExtAudioFileProperty_ClientDataFormat, sizeof(*client), client);
    if (status != noErr) {
        return status;
    }
    NSNumber *rate = _settings[AVEncoderBitRateKey];
    if (rate == nil && _settings[AVEncoderBitRatePerChannelKey] != nil) {
        rate = @([_settings[AVEncoderBitRatePerChannelKey] unsignedIntValue] * _format.channelCount);
    }
    NSString *strategy = _settings[AVEncoderBitRateStrategyKey];
    set_encoder(_file, kAudioCodecPropertyBitRateControlMode, strategy != nil ? strategies[strategy] : nil);
    set_encoder(_file, kAudioConverterCodecQuality, _settings[AVEncoderAudioQualityKey]);
    set_encoder(_file, kAudioCodecPropertySoundQualityForVBR, _settings[AVEncoderAudioQualityForVBRKey]);
    set_encoder(_file, kAudioConverterEncodeBitRate, rate);
    set_encoder(_file, kAudioConverterPropertyBitDepthHint, _settings[AVEncoderBitDepthHintKey]);
    return noErr;
}

- (void)writeBuffer:(AudioQueueBufferRef)buffer frames:(UInt32)frames {
    if (frames == 0 || _file == nullptr || _failed) {
        return;
    }
    AudioBufferList data = {
        .mNumberBuffers = 1,
        .mBuffers = {{_captureFormat.channelCount, buffer->mAudioDataByteSize, buffer->mAudioData}},
    };
    OSStatus status = ExtAudioFileWrite(_file, frames, &data);
    if (status == noErr) {
        os_unfair_lock_lock(&_lock);
        _writtenFrames += frames;
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _failed = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        id<AVAudioRecorderDelegate> delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(audioRecorderEncodeErrorDidOccur:error:)]) {
            [delegate audioRecorderEncodeErrorDidOccur:(AVAudioRecorder *)self error:error_with(status)];
        }
    });
}

- (BOOL)prepareToRecord {
    if (_file != nullptr) {
        return YES;
    }
    _failed = NO;
    os_unfair_lock_lock(&_lock);
    _writtenFrames = 0;
    os_unfair_lock_unlock(&_lock);
    return [self createFile] == noErr;
}

- (BOOL)record {
    return [self recordAtHostTime:0 duration:0];
}

- (BOOL)recordAtTime:(NSTimeInterval)time {
    return [self recordAtHostTime:time duration:0];
}

- (BOOL)recordForDuration:(NSTimeInterval)duration {
    return [self recordAtHostTime:0 duration:duration];
}

- (BOOL)recordAtTime:(NSTimeInterval)time forDuration:(NSTimeInterval)duration {
    return [self recordAtHostTime:time duration:duration];
}

- (BOOL)recordAtHostTime:(NSTimeInterval)time duration:(NSTimeInterval)duration {
    if (_recording) {
        return YES;
    }
    if (![self prepareToRecord]) {
        return NO;
    }
    AudioTimeStamp start = {
        .mHostTime = [AVAudioTime hostTimeForSeconds:time],
        .mFlags = kAudioTimeStampHostTimeValid,
    };
    if (AudioQueueStart(_queue, time > 0 ? &start : nullptr) != noErr) {
        return NO;
    }
    _recording = YES;
    if (duration > 0) {
        NSTimeInterval delay = time > 0 ? MAX(time - self.deviceCurrentTime, 0) : 0;
        _limit = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(_limit,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)((delay + duration) * NSEC_PER_SEC)),
                                  DISPATCH_TIME_FOREVER, 0);
        __weak SwiptermAudioRecorder *weakSelf = self;
        dispatch_source_set_event_handler(_limit, ^{ [weakSelf stop]; });
        dispatch_activate(_limit);
    }
    return YES;
}

- (void)endLimit {
    if (_limit != nil) {
        dispatch_source_cancel(_limit);
        _limit = nil;
    }
}

- (void)pause {
    if (_recording) {
        [self endLimit];
        AudioQueuePause(_queue);
        _recording = NO;
    }
}

- (void)stop {
    if (_file == nullptr) {
        return;
    }
    [self endLimit];
    AudioQueueStop(_queue, true);
    _recording = NO;
    __block BOOL successful;
    // The last buffers arrive on this queue.
    dispatch_sync(_writer, ^{
        successful = ExtAudioFileDispose(self->_file) == noErr && !self->_failed;
        self->_file = nullptr;
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        id<AVAudioRecorderDelegate> delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(audioRecorderDidFinishRecording:successfully:)]) {
            [delegate audioRecorderDidFinishRecording:(AVAudioRecorder *)self successfully:successful];
        }
    });
}

- (BOOL)deleteRecording {
    if (_recording || _file != nullptr) {
        [self stop];
    }
    return [NSFileManager.defaultManager removeItemAtURL:_url error:nil];
}

- (BOOL)isRecording {
    return _recording;
}

- (NSTimeInterval)currentTime {
    if (!_recording) {
        return 0;
    }
    AudioTimeStamp time;
    return AudioQueueGetCurrentTime(_queue, nullptr, &time, nullptr) == noErr
               ? MAX(time.mSampleTime, 0) / _captureFormat.sampleRate
               : 0;
}

- (NSTimeInterval)deviceCurrentTime {
    return [AVAudioTime secondsForHostTime:mach_absolute_time()];
}

// MARK: - Levels

- (void)setMeteringEnabled:(BOOL)enabled {
    _meteringEnabled = enabled;
    UInt32 value = enabled;
    AudioQueueSetProperty(_queue, kAudioQueueProperty_EnableLevelMetering, &value, sizeof(value));
}

- (void)updateMeters {
    if (_meteringEnabled) {
        UInt32 size = _format.channelCount * sizeof(*_levels);
        AudioQueueGetProperty(_queue, kAudioQueueProperty_CurrentLevelMeterDB, _levels, &size);
    }
}

- (float)peakPowerForChannel:(NSUInteger)channel {
    return _meteringEnabled && channel < _format.channelCount ? _levels[channel].mPeakPower : -160;
}

- (float)averagePowerForChannel:(NSUInteger)channel {
    return _meteringEnabled && channel < _format.channelCount ? _levels[channel].mAveragePower : -160;
}

@end
