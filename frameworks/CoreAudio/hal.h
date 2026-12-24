// The audio devices of a container. Its processes cannot use the audio hardware themselves, so that what the
// hardware abstraction layer of macOS does in coreaudiod happens in the app.
#pragma once

#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <pthread.h>
#include <stdatomic.h>

#include "audio_aggregate.h"
#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

enum { object_plugin = 32, object_process = 33, object_microphone = 40, object_speaker = 48, object_aggregates = 56 };

// The objects of a device, relative to its identifier.
typedef enum {
    role_device,
    role_input,
    role_output,
    role_volume,
    role_microphone,
    role_speaker,
    role_count = 8,
} object_role;

enum { minimum_frames = 15, maximum_frames = 4096, input_channels = 1, output_channels = 2 };

typedef struct ioproc ioproc;
typedef struct io_session io_session;

typedef struct device {
    struct device *next;
    AudioObjectID id;
    CFStringRef uid;
    CFStringRef name;
    CFDictionaryRef composition;
    bool captures;
    bool plays;
    voice_processing voice;
    bool unlisted;

    // Under hal_lock.
    Float64 rate;
    UInt32 frames;
    pid_t hog;
    float input_latency;
    float output_latency;

    // Serializes what starts and ends sessions.
    pthread_mutex_t control;
    pthread_mutex_t lock;
    pthread_cond_t idle;
    // Under lock.
    ioproc *procs;
    unsigned plain_starts;
    io_session *session;
    UInt64 anchor_host;
    Float64 anchor_sample;
} device;

extern pthread_mutex_t hal_lock;
// Whether the devices give this process silence, and whether they play it.
extern atomic_bool input_muted;
extern atomic_bool output_audible;

device *device_find(AudioObjectID id, object_role *role);
device *device_list(void);
device *device_create(CFDictionaryRef composition);
OSStatus device_destroy(AudioObjectID id);
// Applies the parts that are not 0.
OSStatus device_configure(device *device, Float64 rate, UInt32 frames);
bool device_running(device *device);
// Ends all I/O of the device.
void device_close(device *device);
bool device_stream_used(device *device, const void *proc, bool input, UInt32 *used);
OSStatus device_use_stream(device *device, const void *proc, bool input, bool used);

typedef struct {
    UInt32 size;
    bool settable;
    OSStatus status;
    // What the data refers to, for the caller to release.
    CFTypeRef object;
    _Alignas(16) uint8_t data[1024];
} reply;

// Whether the object has the property. `value` is the buffer of a caller that wants its value, whose content some
// properties translate.
bool object_read(AudioObjectID id, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                 const void *qualifier, const void *value, reply *reply);
OSStatus object_write(AudioObjectID id, const AudioObjectPropertyAddress *address, UInt32 size, const void *data);
void object_changed(AudioObjectID id, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope);
