#import "capture.h"

#include <sys/mount.h>

@implementation SwiptermCaptureOutput {
    NSMutableArray<SwiptermCaptureConnection *> *_connections;
}

- (instancetype)init {
    self = [super init];
    _connections = [NSMutableArray array];
    return self;
}

- (NSArray<SwiptermCaptureConnection *> *)connections {
    @synchronized(_connections) {
        return [_connections copy];
    }
}

- (void)attachConnection:(SwiptermCaptureConnection *)connection {
    @synchronized(_connections) {
        [_connections addObject:connection];
    }
}

- (void)detachConnection:(SwiptermCaptureConnection *)connection {
    @synchronized(_connections) {
        [_connections removeObject:connection];
    }
}

- (SwiptermCaptureConnection *)connectionWithMediaType:(AVMediaType)type {
    return [type isEqual:AVMediaTypeAudio] ? self.connections.firstObject : nil;
}

- (NSDictionary<NSString *, id> *)sampleSettings {
    return nil;
}

- (void)receiveSamples:(CMSampleBufferRef)samples fromConnection:(SwiptermCaptureConnection *)connection {
    (void)samples;
    (void)connection;
}

- (void)connectionDidStop:(SwiptermCaptureConnection *)connection {
    (void)connection;
}

@end

// MARK: - Data

@interface SwiptermCaptureAudioDataOutput : SwiptermCaptureOutput
@property(nonatomic, readonly, weak) id<AVCaptureAudioDataOutputSampleBufferDelegate> sampleBufferDelegate;
@property(nonatomic, readonly) dispatch_queue_t sampleBufferCallbackQueue;
@property(nonatomic, copy) NSDictionary<NSString *, id> *audioSettings;
@end

@implementation SwiptermCaptureAudioDataOutput

- (void)setSampleBufferDelegate:(id<AVCaptureAudioDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue {
    @synchronized(self) {
        _sampleBufferDelegate = delegate;
        _sampleBufferCallbackQueue = queue;
    }
}

- (NSDictionary<NSString *, id> *)sampleSettings {
    return self.audioSettings;
}

- (NSDictionary *)recommendedAudioSettingsForAssetWriterWithOutputFileType:(AVFileType)type {
    (void)type;
    return @{
        AVFormatIDKey : @(kAudioFormatMPEG4AAC),
        AVSampleRateKey : @48000,
        AVNumberOfChannelsKey : @1,
        AVEncoderBitRateKey : @96000,
    };
}

- (void)receiveSamples:(CMSampleBufferRef)samples fromConnection:(SwiptermCaptureConnection *)connection {
    id<AVCaptureAudioDataOutputSampleBufferDelegate> delegate;
    dispatch_queue_t queue;
    @synchronized(self) {
        delegate = _sampleBufferDelegate;
        queue = _sampleBufferCallbackQueue;
    }
    if (queue == nil || ![delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
        return;
    }
    CFRetain(samples);
    dispatch_async(queue, ^{
        [delegate captureOutput:(AVCaptureOutput *)self
            didOutputSampleBuffer:samples
                   fromConnection:(AVCaptureConnection *)connection];
        CFRelease(samples);
    });
}

@end

// MARK: - Files

@interface SwiptermCaptureFileOutput : SwiptermCaptureOutput
@property(nonatomic, weak) id<AVCaptureFileOutputDelegate> delegate;
@property(nonatomic, readonly) NSURL *outputFileURL;
@property(nonatomic) CMTime maxRecordedDuration;
@property(nonatomic) int64_t maxRecordedFileSize;
@property(nonatomic) int64_t minFreeDiskSpaceLimit;
@property(nonatomic, copy) NSDictionary<NSString *, id> *audioSettings;
@property(nonatomic, copy) NSArray<AVMetadataItem *> *metadata;
@property(nonatomic, readonly) CMTime fragmentInterval;
@property(nonatomic, readonly, getter=isDiskFull) BOOL diskFull;
@end

@implementation SwiptermCaptureFileOutput {
    id<AVCaptureFileOutputRecordingDelegate> _recordingDelegate;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_writerInput;
    CMTime _recordedDuration;
    CMTime _pausedDuration;
    CMTime _pauseStart;
    BOOL _paused;
}

- (instancetype)init {
    self = [super init];
    _maxRecordedDuration = kCMTimeInvalid;
    _pauseStart = kCMTimeInvalid;
    return self;
}

- (CMTime)fragmentInterval {
    return kCMTimeInvalid;
}

- (BOOL)isDiskFull {
    struct statfs volume;
    NSURL *directory = _outputFileURL.URLByDeletingLastPathComponent;
    return _minFreeDiskSpaceLimit > 0 && directory != nil && statfs(directory.fileSystemRepresentation, &volume) == 0 &&
           (int64_t)(volume.f_bavail * volume.f_bsize) < _minFreeDiskSpaceLimit;
}

- (NSDictionary *)writerSettingsForType:(AVFileType)type {
    if (_audioSettings.count != 0) {
        return _audioSettings;
    }
    BOOL encodes = [@[ AVFileTypeAppleM4A, AVFileTypeQuickTimeMovie, AVFileTypeMPEG4 ] containsObject:type];
    if (encodes) {
        return @{AVFormatIDKey : @(kAudioFormatMPEG4AAC), AVSampleRateKey : @48000, AVNumberOfChannelsKey : @1};
    }
    return @{
        AVFormatIDKey : @(kAudioFormatLinearPCM),
        AVSampleRateKey : @48000,
        AVNumberOfChannelsKey : @1,
        AVLinearPCMBitDepthKey : @16,
        AVLinearPCMIsFloatKey : @NO,
        AVLinearPCMIsBigEndianKey : @([@[ AVFileTypeAIFF, AVFileTypeAIFC ] containsObject:type]),
        AVLinearPCMIsNonInterleaved : @NO,
    };
}

- (void)recordToURL:(NSURL *)url type:(AVFileType)type delegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate {
    if (self.connections.count == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"*** -[AVCaptureFileOutput startRecording] No active/enabled connections"];
    }
    NSError *error;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:type error:&error];
    AVAssetWriterInput *input;
    if (writer != nil) {
        input = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio
                                               outputSettings:[self writerSettingsForType:type]];
        input.expectsMediaDataInRealTime = YES;
        writer.metadata = _metadata ?: @[];
        writer.movieFragmentInterval = self.fragmentInterval;
        [writer addInput:input];
        error = [writer startWriting] ? nil : writer.error;
    }
    @synchronized(self) {
        _outputFileURL = url;
        _recordingDelegate = delegate;
        _writer = error == nil ? writer : nil;
        _writerInput = input;
        _recordedDuration = _pausedDuration = kCMTimeZero;
        _pauseStart = kCMTimeInvalid;
        _paused = NO;
    }
    if (error != nil) {
        [self finishWithError:error];
    }
}

- (void)finishWithError:(NSError *)error {
    id<AVCaptureFileOutputRecordingDelegate> delegate;
    NSURL *url;
    @synchronized(self) {
        delegate = _recordingDelegate;
        url = _outputFileURL;
        _recordingDelegate = nil;
        _outputFileURL = nil;
    }
    [delegate captureOutput:(AVCaptureFileOutput *)self
        didFinishRecordingToOutputFileAtURL:url
                            fromConnections:(NSArray *)self.connections
                                      error:error];
}

- (void)endRecordingWithError:(NSError *)reason {
    AVAssetWriter *writer;
    AVAssetWriterInput *input;
    @synchronized(self) {
        writer = _writer;
        input = _writerInput;
        _writer = nil;
        _writerInput = nil;
    }
    if (writer == nil) {
        return;
    }
    [input markAsFinished];
    [writer finishWritingWithCompletionHandler:^{
        [self finishWithError:writer.status == AVAssetWriterStatusCompleted ? reason : writer.error];
    }];
}

- (void)stopRecording {
    [self endRecordingWithError:nil];
}

- (void)connectionDidStop:(SwiptermCaptureConnection *)connection {
    (void)connection;
    [self endRecordingWithError:nil];
}

- (BOOL)isRecording {
    @synchronized(self) {
        return _writer != nil;
    }
}

- (BOOL)isRecordingPaused {
    @synchronized(self) {
        return _writer != nil && _paused;
    }
}

- (void)setPaused:(BOOL)paused {
    id<AVCaptureFileOutputRecordingDelegate> delegate;
    NSURL *url;
    @synchronized(self) {
        if (_writer == nil || _paused == paused) {
            return;
        }
        _paused = paused;
        delegate = _recordingDelegate;
        url = _outputFileURL;
    }
    SEL selector = paused ? @selector(captureOutput:didPauseRecordingToOutputFileAtURL:fromConnections:)
                          : @selector(captureOutput:didResumeRecordingToOutputFileAtURL:fromConnections:);
    if ([delegate respondsToSelector:selector]) {
        if (paused) {
            [delegate captureOutput:(AVCaptureFileOutput *)self
                didPauseRecordingToOutputFileAtURL:url
                                   fromConnections:(NSArray *)self.connections];
        } else {
            [delegate captureOutput:(AVCaptureFileOutput *)self
                didResumeRecordingToOutputFileAtURL:url
                                    fromConnections:(NSArray *)self.connections];
        }
    }
}

- (void)pauseRecording {
    [self setPaused:YES];
}

- (void)resumeRecording {
    [self setPaused:NO];
}

- (CMTime)recordedDuration {
    @synchronized(self) {
        return _recordedDuration;
    }
}

- (int64_t)recordedFileSize {
    NSNumber *size;
    NSURL *url = self.outputFileURL;
    [url removeCachedResourceValueForKey:NSURLFileSizeKey];
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    return size.longLongValue;
}

- (void)receiveSamples:(CMSampleBufferRef)samples fromConnection:(SwiptermCaptureConnection *)connection {
    id<AVCaptureFileOutputDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
        [delegate captureOutput:(AVCaptureFileOutput *)self
            didOutputSampleBuffer:samples
                   fromConnection:(AVCaptureConnection *)connection];
    }
    NSError *reason = nil;
    BOOL starts = NO;
    id<AVCaptureFileOutputRecordingDelegate> recordingDelegate = nil;
    NSURL *url = nil;
    @synchronized(self) {
        if (_writer == nil) {
            return;
        }
        CMTime time = CMSampleBufferGetPresentationTimeStamp(samples);
        if (_paused) {
            _pauseStart = CMTIME_IS_VALID(_pauseStart) ? _pauseStart : time;
            return;
        }
        if (CMTIME_IS_VALID(_pauseStart)) {
            _pausedDuration = CMTimeAdd(_pausedDuration, CMTimeSubtract(time, _pauseStart));
            _pauseStart = kCMTimeInvalid;
        }
        time = CMTimeSubtract(time, _pausedDuration);
        starts = CMTIME_COMPARE_INLINE(_recordedDuration, ==, kCMTimeZero);
        if (starts) {
            recordingDelegate = _recordingDelegate;
            url = _outputFileURL;
            [_writer startSessionAtSourceTime:time];
        }
        CMSampleBufferRef timed = nullptr;
        CMSampleTimingInfo timing = {
            .duration = CMTimeMake(1, (int32_t)CMAudioFormatDescriptionGetStreamBasicDescription(
                                          CMSampleBufferGetFormatDescription(samples))
                                          ->mSampleRate),
            .presentationTimeStamp = time,
            .decodeTimeStamp = kCMTimeInvalid,
        };
        CMSampleBufferCreateCopyWithNewTiming(nullptr, samples, 1, &timing, &timed);
        if (timed != nullptr) {
            if (_writerInput.readyForMoreMediaData && ![_writerInput appendSampleBuffer:timed]) {
                reason = _writer.error;
            }
            CFRelease(timed);
        }
        _recordedDuration = CMTimeAdd(_recordedDuration, CMSampleBufferGetDuration(samples));
        NSInteger code = 0;
        if (CMTIME_IS_NUMERIC(_maxRecordedDuration) && CMTimeCompare(_recordedDuration, _maxRecordedDuration) >= 0) {
            code = AVErrorMaximumDurationReached;
        } else if (_maxRecordedFileSize > 0 && self.recordedFileSize >= _maxRecordedFileSize) {
            code = AVErrorMaximumFileSizeReached;
        } else if (self.diskFull) {
            code = AVErrorDiskFull;
        }
        if (code != 0) {
            reason = [NSError errorWithDomain:AVFoundationErrorDomain
                                         code:code
                                     userInfo:@{AVErrorRecordingSuccessfullyFinishedKey : @YES}];
        }
    }
    if (starts && [recordingDelegate respondsToSelector:@selector(captureOutput:
                                                            didStartRecordingToOutputFileAtURL:fromConnections:)]) {
        [recordingDelegate captureOutput:(AVCaptureFileOutput *)self
            didStartRecordingToOutputFileAtURL:url
                               fromConnections:(NSArray *)self.connections];
    }
    if (reason != nil) {
        [self endRecordingWithError:reason];
    }
}

@end

@interface SwiptermCaptureMovieFileOutput : SwiptermCaptureFileOutput
@property(nonatomic) CMTime movieFragmentInterval;
@end

@implementation SwiptermCaptureMovieFileOutput

- (instancetype)init {
    self = [super init];
    _movieFragmentInterval = CMTimeMake(10, 1);
    return self;
}

- (CMTime)fragmentInterval {
    return _movieFragmentInterval;
}

- (void)startRecordingToOutputFileURL:(NSURL *)url
                    recordingDelegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate {
    [self recordToURL:url type:AVFileTypeQuickTimeMovie delegate:delegate];
}

- (NSDictionary *)outputSettingsForConnection:(id)connection {
    (void)connection;
    return self.audioSettings;
}

- (void)setOutputSettings:(NSDictionary<NSString *, id> *)settings forConnection:(id)connection {
    (void)connection;
    self.audioSettings = settings;
}

@end

@interface SwiptermCaptureAudioFileOutput : SwiptermCaptureFileOutput
@end

@implementation SwiptermCaptureAudioFileOutput

+ (NSArray<AVFileType> *)availableOutputFileTypes {
    return @[ AVFileTypeAppleM4A, AVFileTypeCoreAudioFormat, AVFileTypeWAVE, AVFileTypeAIFF, AVFileTypeAIFC ];
}

- (void)startRecordingToOutputFileURL:(NSURL *)url
                       outputFileType:(AVFileType)type
                    recordingDelegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate {
    [self recordToURL:url type:type delegate:delegate];
}

@end

// MARK: - Preview

@interface SwiptermCaptureAudioPreviewOutput : SwiptermCaptureOutput
@property(nonatomic, copy) NSString *outputDeviceUniqueID;
@property(nonatomic) float volume;
@end

@implementation SwiptermCaptureAudioPreviewOutput {
    AudioQueueRef _player;
}

- (void)dealloc {
    if (_player != nullptr) {
        AudioQueueDispose(_player, true);
    }
}

- (void)setVolume:(float)volume {
    @synchronized(self) {
        _volume = volume;
        if (_player != nullptr) {
            AudioQueueSetParameter(_player, kAudioQueueParam_Volume, volume);
        }
    }
}

static void free_played(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    (void)context;
    AudioQueueFreeBuffer(queue, buffer);
}

- (void)receiveSamples:(CMSampleBufferRef)samples fromConnection:(SwiptermCaptureConnection *)connection {
    (void)connection;
    @synchronized(self) {
        if (_player == nullptr) {
            const AudioStreamBasicDescription *format =
                CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(samples));
            if (AudioQueueNewOutput(format, free_played, nullptr, nullptr, nullptr, 0, &_player) != noErr) {
                return;
            }
            CFStringRef uid = (__bridge CFStringRef)_outputDeviceUniqueID;
            AudioQueueSetProperty(_player, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
            AudioQueueSetParameter(_player, kAudioQueueParam_Volume, _volume);
        }
        CMBlockBufferRef data = CMSampleBufferGetDataBuffer(samples);
        size_t size = CMBlockBufferGetDataLength(data);
        AudioQueueBufferRef buffer;
        if (AudioQueueAllocateBuffer(_player, (UInt32)size, &buffer) == noErr) {
            CMBlockBufferCopyDataBytes(data, 0, size, buffer->mAudioData);
            buffer->mAudioDataByteSize = (UInt32)size;
            AudioQueueEnqueueBuffer(_player, buffer, 0, nullptr);
            AudioQueueStart(_player, nullptr);
        }
    }
}

- (void)connectionDidStop:(SwiptermCaptureConnection *)connection {
    (void)connection;
    @synchronized(self) {
        if (_player != nullptr) {
            AudioQueueDispose(_player, true);
            _player = nullptr;
        }
    }
}

@end
