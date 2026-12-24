// The capture of audio, which the host leaves to its media services. They know neither the devices of the container nor
// its permission to record. Devices for other media are those of the host.
#pragma once

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>

@interface SwiptermCaptureDevice : NSObject
@property(readonly) AudioObjectID object;
@property(readonly) NSString *uniqueID;
@property(readonly) AudioStreamBasicDescription streamDescription;
+ (NSArray<SwiptermCaptureDevice *> *)audioDevices;
@end

@interface SwiptermCaptureInput : NSObject
@property(nonatomic, readonly) NSArray *ports;
@end

@interface SwiptermCaptureDeviceInput : SwiptermCaptureInput
@property(nonatomic, readonly) SwiptermCaptureDevice *device;
@end

@interface SwiptermCaptureInputPort : NSObject
@property(nonatomic, readonly, weak) SwiptermCaptureInput *input;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@end

@class SwiptermCaptureConnection;

@interface SwiptermCaptureOutput : NSObject
@property(nonatomic, readonly) NSArray<SwiptermCaptureConnection *> *connections;
- (void)attachConnection:(SwiptermCaptureConnection *)connection;
- (void)detachConnection:(SwiptermCaptureConnection *)connection;
// What the samples of a connection are to be, nil for the format of the device.
@property(nonatomic, readonly) NSDictionary<NSString *, id> *sampleSettings;
- (void)receiveSamples:(CMSampleBufferRef)samples fromConnection:(SwiptermCaptureConnection *)connection;
// After the last samples.
- (void)connectionDidStop:(SwiptermCaptureConnection *)connection;
@end

@interface SwiptermCaptureConnection : NSObject
@property(nonatomic, readonly) NSArray<SwiptermCaptureInputPort *> *inputPorts;
@property(nonatomic, readonly, weak) SwiptermCaptureOutput *output;
@property(nonatomic, getter=isEnabled) BOOL enabled;
- (instancetype)initWithInputPorts:(NSArray<SwiptermCaptureInputPort *> *)ports output:(SwiptermCaptureOutput *)output;
- (OSStatus)start;
- (void)stop;
@end
