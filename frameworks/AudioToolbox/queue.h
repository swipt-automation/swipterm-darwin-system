#pragma once

#include "swipterm.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>

enum { parameter_count = kAudioQueueParam_Pan + 1 };

// The most frames that pass through the stages of a queue at a time.
enum { stage_frames = 4096 };

typedef struct parameter_change {
    struct parameter_change *next;
    Float64 time;
    AudioQueueParameterEvent event;
} parameter_change;

typedef struct queue_buffer {
    // What the client has.
    AudioQueueBuffer buffer;
    struct queue_buffer *next;
    UInt32 enqueued;
} queue_buffer;

typedef struct queue_entry {
    struct queue_entry *next;
    // Null once the client has it back.
    AudioQueueBufferRef buffer;
    AudioStreamPacketDescription *packets;
    UInt32 packet_count;

    // Of output.
    UInt32 fed_packets;
    UInt64 frames;
    UInt32 trimmed_start;
    UInt32 trimmed_end;
    // Negative if it follows what precedes it.
    Float64 start;
    parameter_change *changes;
    bool begun;
    // Whether the decoder ends after it instead of continuing with the next one.
    bool flushes;

    // Of input.
    AudioTimeStamp time;
    UInt32 packet_capacity;
} queue_entry;

// Something to call the client with: a buffer, or else a property that has changed.
typedef struct queue_message {
    struct queue_message *next;
    AudioQueueBufferRef buffer;
    AudioTimeStamp time;
    UInt32 packet_count;
    AudioStreamPacketDescription *packets;
    AudioQueuePropertyID property;
} queue_message;

typedef struct queue_listener {
    struct queue_listener *next;
    AudioQueuePropertyID property;
    AudioQueuePropertyListenerProc proc;
    void *context;
} queue_listener;

struct OpaqueAudioQueueTimeline {
    AudioQueueTimelineRef next;
    bool discontinuous;
};

struct OpaqueAudioQueueProcessingTap {
    AudioQueueRef queue;
    AudioQueueProcessingTapCallback callback;
    void *context;
    AudioQueueProcessingTapFlags flags;
    atomic_bool busy;
    // Of the callback that executes.
    pthread_t thread;
    AudioQueueProcessingTapFlags position;
    Float64 source_time;
    UInt32 source_frames;
    const AudioBufferList *captured;
    UInt32 captured_offset;
    // For callbacks that ask for the source without providing buffers.
    AudioBufferList *buffers;
};

typedef enum { queue_stopped, queue_running, queue_paused } queue_state;

struct OpaqueAudioQueue {
    atomic_int references;
    bool input;
    AudioStreamBasicDescription format;
    // Of everything between the conversion and the device: 32-bit float, not interleaved.
    AudioStreamBasicDescription processing;

    AudioQueueOutputCallback output_callback;
    AudioQueueInputCallback input_callback;
    void *context;
    AudioQueueOutputCallbackBlock output_block;
    AudioQueueInputCallbackBlock input_block;
    CFRunLoopRef run_loop;
    CFRunLoopSourceRef run_loop_source;
    dispatch_queue_t callback_queue;
    dispatch_source_t work;

    // Guards everything up to `ring_lock`. The callbacks of the client run without it.
    pthread_mutex_t control;
    pthread_cond_t delivered;
    pthread_t deliverer;
    bool scheduled;
    queue_message *messages;
    queue_listener *listeners;
    queue_buffer *buffers;
    queue_entry *entries;
    _Atomic queue_state state;
    bool prepared;
    bool primed;
    bool stopping;
    bool resetting;
    bool disposed;
    bool disposes_when_stopped;
    OSStatus converter_error;
    void *cookie;
    UInt32 cookie_size;
    AudioChannelLayout *layout;
    UInt32 layout_size;
    AudioQueueChannelAssignment *assignments;
    UInt32 decode_frames;

    AudioConverterRef converter;
    // The first entry that the decoder has not got all of, and what has come out of the first entry.
    queue_entry *feed;
    UInt64 emitted;
    bool converter_ends;
    UInt32 packet_size;
    AudioBufferList *conversion;
    Float64 scheduled_end;

    CFStringRef device_uid;
    AudioUnit unit;
    AudioUnit effect;
    bool time_pitch;
    UInt32 time_pitch_algorithm;
    UInt32 time_pitch_bypass;
    // The gain of each source channel in each mixed channel, by source.
    Float32 *matrix;
    AudioBufferList *stage;
    // What the client of the offline render gets before its conversion, or what a tap makes of the input.
    AudioBufferList *mixed;
    AudioBufferList *captured;
    Float64 effect_time;
    // How long the device takes to play what it has got.
    UInt32 tail;

    bool offline;
    AudioStreamBasicDescription offline_format;
    AudioChannelLayout *offline_layout;
    AudioConverterRef offline_converter;

    // Guards the rest, which the thread of the device uses.
    os_unfair_lock ring_lock;
    Float32 *ring;
    UInt32 ring_capacity;
    // In frames of the queue's timeline.
    Float64 read;
    Float64 written;
    // When everything has played, or negative.
    Float64 end;
    UInt32 largest_cycle;
    Float64 anchor;
    UInt64 anchor_host;
    Float64 reported;
    UInt64 start_host;
    bool starts;
    parameter_change *changes;
    parameter_change *applied_changes;
    AudioQueueParameterValue parameters[parameter_count];
    Float32 gain;
    Float32 gain_step;
    UInt32 gain_frames;
    AudioQueueProcessingTapRef tap;
    AudioQueueTimelineRef timelines;
    UInt32 metering;
    AudioQueueLevelMeterState *levels;
};

// Both keep an input procedure from being called again. This one is not the end of the stream.
enum { converter_dry = 'dry ' };

static inline size_t queue_list_size(UInt32 buffers) {
    return offsetof(AudioBufferList, mBuffers) + buffers * sizeof(AudioBuffer);
}

AudioBufferList *queue_stage_new(UInt32 channels);
void queue_stage_free(AudioBufferList *stage);
// Refers to `frames` of a stage from `offset` on.
void queue_stage_slice(const AudioBufferList *stage, UInt32 offset, UInt32 frames, AudioBufferList *slice);
void queue_stage_silence(const AudioBufferList *stage, UInt32 offset, UInt32 frames);

Float64 queue_host_seconds(UInt64 host_time);
UInt64 queue_host_duration(Float64 seconds);

// The stages, on the thread of the device or that of the offline render.
OSStatus queue_render(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                      UInt32 frames, AudioBufferList *data);
OSStatus queue_capture(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                       UInt32 frames, AudioBufferList *data);
// Provides the source of a time/pitch processor.
OSStatus queue_render_source(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                             UInt32 frames, AudioBufferList *data);
void queue_mix(AudioQueueRef queue, UInt32 frames, AudioBufferList *data, UInt32 offset);
void queue_set_parameter(AudioQueueRef queue, AudioQueueParameterID parameter, AudioQueueParameterValue value);

// The conversions between the buffers of the client and the ring, with `control` held.
OSStatus queue_converter_new(AudioQueueRef queue);
void queue_decode(AudioQueueRef queue, UInt32 ahead);
void queue_encode(AudioQueueRef queue, bool ends);
// Gives the buffers that have not been used back to the client.
void queue_return_entries(AudioQueueRef queue);
void queue_post(AudioQueueRef queue, queue_message message);
