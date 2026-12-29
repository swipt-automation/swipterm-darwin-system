#include "queue.h"

#include <Block.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Audio queues on the output unit of the container. Those of the host play and record in its audio services, which know
// neither the devices of the container nor its permission to record.

// The events of `work`.
enum { work_cycle = 1, work_running_changed = 2, work_discontinuity = 4 };

static void queue_retain(AudioQueueRef queue) {
    atomic_fetch_add(&queue->references, 1);
}

static void queue_release(AudioQueueRef queue) {
    if (atomic_fetch_sub(&queue->references, 1) != 1) {
        return;
    }
    while (queue->messages != nullptr) {
        queue_message *message = queue->messages;
        queue->messages = message->next;
        free(message->packets);
        free(message);
    }
    while (queue->listeners != nullptr) {
        queue_listener *listener = queue->listeners;
        queue->listeners = listener->next;
        free(listener);
    }
    while (queue->buffers != nullptr) {
        queue_buffer *buffer = queue->buffers;
        queue->buffers = buffer->next;
        free(buffer->buffer.mAudioData);
        free(buffer->buffer.mPacketDescriptions);
        free(buffer);
    }
    while (queue->timelines != nullptr) {
        AudioQueueTimelineRef timeline = queue->timelines;
        queue->timelines = timeline->next;
        free(timeline);
    }
    if (queue->converter != nullptr) {
        AudioConverterDispose(queue->converter);
    }
    queue_stage_free(queue->conversion);
    if (queue->output_block != nullptr) {
        Block_release(queue->output_block);
    }
    if (queue->input_block != nullptr) {
        Block_release(queue->input_block);
    }
    if (queue->run_loop != nullptr) {
        CFRelease(queue->run_loop);
        CFRelease(queue->run_loop_source);
    }
    if (queue->callback_queue != nullptr) {
        dispatch_release(queue->callback_queue);
    }
    dispatch_release(queue->work);
    if (queue->device_uid != nullptr) {
        CFRelease(queue->device_uid);
    }
    for (UInt32 channel = 0; queue->assignments != nullptr && channel < queue->format.mChannelsPerFrame; ++channel) {
        CFRelease(queue->assignments[channel].mDeviceUID);
    }
    free(queue->assignments);
    free(queue->cookie);
    free(queue->layout);
    free(queue->offline_layout);
    free(queue->levels);
    pthread_mutex_destroy(&queue->control);
    pthread_cond_destroy(&queue->delivered);
    free(queue);
}

static void changes_free(parameter_change *changes) {
    while (changes != nullptr) {
        parameter_change *change = changes;
        changes = change->next;
        free(change);
    }
}

// MARK: - Callbacks

void queue_post(AudioQueueRef queue, queue_message message) {
    queue_message *copy = malloc(sizeof(*copy));
    *copy = message;
    copy->next = nullptr;
    queue_message **last = &queue->messages;
    while (*last != nullptr) {
        last = &(*last)->next;
    }
    *last = copy;
}

static void message_deliver(AudioQueueRef queue, const queue_message *message) {
    if (message->buffer == nullptr) {
        queue_listener matching[32];
        size_t count = 0;
        pthread_mutex_lock(&queue->control);
        for (queue_listener *listener = queue->listeners; listener != nullptr && count < 32;
             listener = listener->next) {
            if (listener->property == message->property) {
                matching[count++] = *listener;
            }
        }
        pthread_mutex_unlock(&queue->control);
        for (size_t index = 0; index < count; ++index) {
            matching[index].proc(matching[index].context, queue, message->property);
        }
    } else if (queue->output_block != nullptr) {
        queue->output_block(queue, message->buffer);
    } else if (queue->input_block != nullptr) {
        queue->input_block(queue, message->buffer, &message->time, message->packet_count, message->packets);
    } else if (queue->input) {
        queue->input_callback(queue->context, queue, message->buffer, &message->time, message->packet_count,
                              message->packets);
    } else {
        queue->output_callback(queue->context, queue, message->buffer);
    }
}

// Calls the client one message at a time. What arrives while a thread delivers is left to it.
static void deliver(AudioQueueRef queue) {
    pthread_mutex_lock(&queue->control);
    if (queue->deliverer != nullptr) {
        pthread_mutex_unlock(&queue->control);
        return;
    }
    queue->deliverer = pthread_self();
    while (queue->messages != nullptr && !queue->disposed) {
        queue_message *message = queue->messages;
        queue->messages = message->next;
        pthread_mutex_unlock(&queue->control);
        message_deliver(queue, message);
        free(message->packets);
        free(message);
        pthread_mutex_lock(&queue->control);
    }
    queue->deliverer = nullptr;
    pthread_cond_broadcast(&queue->delivered);
    bool disposes = queue->disposes_when_stopped && queue->state == queue_stopped && !queue->disposed;
    pthread_mutex_unlock(&queue->control);
    if (disposes) {
        AudioQueueDispose(queue, true);
    }
}

static void deliver_scheduled(void *context) {
    AudioQueueRef queue = context;
    pthread_mutex_lock(&queue->control);
    queue->scheduled = false;
    pthread_mutex_unlock(&queue->control);
    deliver(queue);
    queue_release(queue);
}

static void deliver_run_loop(void *context) {
    deliver(context);
}

static const void *source_retain(const void *context) {
    queue_retain((AudioQueueRef)context);
    return context;
}

static void source_release(const void *context) {
    queue_release((AudioQueueRef)context);
}

// Ends what has been done with `control` held. `here` has the client called before this returns if the callbacks belong
// to no other thread.
static void unlock_and_deliver(AudioQueueRef queue, bool here) {
    bool pending = (queue->messages != nullptr || queue->disposes_when_stopped) && !queue->disposed;
    bool delivers =
        here && (queue->run_loop != nullptr ? queue->run_loop == CFRunLoopGetCurrent()
                                            : queue->output_block == nullptr && queue->input_block == nullptr);
    bool dispatches = pending && !delivers && queue->run_loop == nullptr && !queue->scheduled;
    if (dispatches) {
        queue->scheduled = true;
        queue_retain(queue);
    }
    pthread_mutex_unlock(&queue->control);
    if (pending && delivers) {
        deliver(queue);
    } else if (dispatches) {
        dispatch_async_f(queue->callback_queue, queue, deliver_scheduled);
    } else if (pending && queue->run_loop != nullptr) {
        CFRunLoopSourceSignal(queue->run_loop_source);
        CFRunLoopWakeUp(queue->run_loop);
    }
}

// MARK: - Devices

static AudioObjectID device_find(CFStringRef uid) {
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(uid), &uid, &size, &device);
    return device;
}

static AudioObjectID queue_device(AudioQueueRef queue) {
    if (queue->device_uid != nullptr) {
        return device_find(queue->device_uid);
    }
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectPropertyAddress address = {
        queue->input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device);
    return device;
}

static AudioObjectPropertyScope queue_scope(AudioQueueRef queue) {
    return queue->input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
}

static AudioStreamBasicDescription device_format(AudioQueueRef queue) {
    AudioStreamBasicDescription format = {};
    UInt32 size = sizeof(format);
    AudioObjectPropertyAddress address = {kAudioDevicePropertyStreamFormat, queue_scope(queue),
                                          kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(queue_device(queue), &address, 0, nullptr, &size, &format);
    return format;
}

static UInt32 device_frames(AudioQueueRef queue, AudioObjectPropertySelector selector) {
    UInt32 frames = 0;
    UInt32 size = sizeof(frames);
    AudioObjectPropertyAddress address = {selector, queue_scope(queue), kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(queue_device(queue), &address, 0, nullptr, &size, &frames);
    return frames;
}

// MARK: - Preparation

static AudioChannelLayoutTag default_layout(UInt32 channels) {
    static const AudioChannelLayoutTag tags[] = {
        kAudioChannelLayoutTag_Unknown,    kAudioChannelLayoutTag_Mono,         kAudioChannelLayoutTag_Stereo,
        kAudioChannelLayoutTag_MPEG_3_0_A, kAudioChannelLayoutTag_Quadraphonic, kAudioChannelLayoutTag_MPEG_5_0_A,
        kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_MPEG_6_1_A,   kAudioChannelLayoutTag_MPEG_7_1_A,
    };
    return channels < sizeof(tags) / sizeof(*tags) ? tags[channels] : kAudioChannelLayoutTag_DiscreteInOrder | channels;
}

static void matrix_make(AudioQueueRef queue, UInt32 mixed) {
    UInt32 channels = queue->processing.mChannelsPerFrame;
    queue->matrix = calloc((size_t)channels * mixed, sizeof(*queue->matrix));
    if (channels <= mixed) {
        for (UInt32 output = 0; output < mixed; ++output) {
            UInt32 input = channels == 1 ? 0 : output;
            if (input < channels) {
                queue->matrix[input * mixed + output] = 1;
            }
        }
        return;
    }
    AudioChannelLayout source = {.mChannelLayoutTag = default_layout(channels)};
    AudioChannelLayout target = {.mChannelLayoutTag = default_layout(mixed)};
    const AudioChannelLayout *layouts[] = {queue->layout != nullptr ? queue->layout : &source, &target};
    UInt32 size = (UInt32)((size_t)channels * mixed * sizeof(*queue->matrix));
    if (AudioFormatGetProperty(kAudioFormatProperty_MatrixMixMap, sizeof(layouts), layouts, &size, queue->matrix) !=
        noErr) {
        memset(queue->matrix, 0, (size_t)channels * mixed * sizeof(*queue->matrix));
        for (UInt32 channel = 0; channel < mixed; ++channel) {
            queue->matrix[channel * mixed + channel] = 1;
        }
    }
    Float32 loudest = 1;
    for (UInt32 output = 0; output < mixed; ++output) {
        Float32 sum = 0;
        for (UInt32 input = 0; input < channels; ++input) {
            sum += fabsf(queue->matrix[input * mixed + output]);
        }
        loudest = fmaxf(loudest, sum);
    }
    for (UInt32 index = 0; index < channels * mixed; ++index) {
        queue->matrix[index] /= loudest;
    }
}

static AudioStreamBasicDescription processing_format(Float64 rate, UInt32 channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 8 * sizeof(Float32),
    };
}

static OSStatus unit_new(const AudioComponentDescription *description, AudioUnit *unit) {
    AudioComponent component = AudioComponentFindNext(nullptr, description);
    return component != nullptr ? AudioComponentInstanceNew(component, unit) : kAudioQueueErr_CannotStart;
}

static OSStatus unit_set(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element,
                         const void *data, size_t size) {
    return AudioUnitSetProperty(unit, property, scope, element, data, (UInt32)size);
}

static OSStatus effect_prepare(AudioQueueRef queue) {
    AudioComponentDescription description = {
        .componentType = kAudioUnitType_FormatConverter,
        .componentSubType = queue->time_pitch_algorithm == kAudioQueueTimePitchAlgorithm_Varispeed
                                ? kAudioUnitSubType_Varispeed
                            : queue->time_pitch_algorithm == kAudioQueueTimePitchAlgorithm_TimeDomain
                                ? kAudioUnitSubType_AUiPodTimeOther
                                : kAudioUnitSubType_NewTimePitch,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    OSStatus status = unit_new(&description, &queue->effect);
    if (status != noErr) {
        return status;
    }
    AURenderCallbackStruct source = {queue_render_source, queue};
    UInt32 maximum = stage_frames;
    AudioUnit effect = queue->effect;
    const AudioStreamBasicDescription *format = &queue->processing;
    status = unit_set(effect, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format, sizeof(*format));
    status =
        status ?: unit_set(effect, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, format, sizeof(*format));
    status = status
                 ?: unit_set(effect, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximum,
                             sizeof(maximum));
    status = status
                 ?: unit_set(effect, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &source,
                             sizeof(source));
    status = status ?: AudioUnitInitialize(effect);
    if (status == noErr) {
        unit_set(effect, kAudioUnitProperty_BypassEffect, kAudioUnitScope_Global, 0, &queue->time_pitch_bypass,
                 sizeof(queue->time_pitch_bypass));
        queue->effect_time = 0;
        queue_set_parameter(queue, kAudioQueueParam_PlayRate, queue->parameters[kAudioQueueParam_PlayRate]);
        queue_set_parameter(queue, kAudioQueueParam_Pitch, queue->parameters[kAudioQueueParam_Pitch]);
    }
    return status;
}

static void unit_changed(void *context, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                         AudioUnitElement element) {
    (void)unit;
    (void)scope;
    (void)element;
    AudioQueueRef queue = context;
    dispatch_source_merge_data(queue->work, property == kAudioOutputUnitProperty_IsRunning ? work_running_changed
                                                                                           : work_discontinuity);
}

static OSStatus assign_channels(AudioQueueRef queue, UInt32 device_channels) {
    UInt32 channels = queue->processing.mChannelsPerFrame;
    UInt32 count = queue->input ? channels : device_channels;
    SInt32 map[count];
    for (UInt32 index = 0; index < count; ++index) {
        map[index] = -1;
    }
    for (UInt32 channel = 0; channel < channels; ++channel) {
        SInt32 assigned = (SInt32)queue->assignments[channel].mChannelNumber - 1;
        if (queue->input) {
            map[channel] = assigned;
        } else if (assigned >= 0 && assigned < (SInt32)count) {
            map[assigned] = (SInt32)channel;
        }
    }
    return unit_set(queue->unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, queue->input ? 1 : 0, map,
                    count * sizeof(*map));
}

static OSStatus unit_prepare(AudioQueueRef queue, UInt32 mixed, UInt32 device_channels) {
    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    OSStatus status = unit_new(&description, &queue->unit);
    if (status != noErr) {
        return status;
    }
    AudioUnit unit = queue->unit;
    AudioObjectID device = queue_device(queue);
    UInt32 maximum = stage_frames;
    AURenderCallbackStruct callback = {queue->input ? queue_capture : queue_render, queue};
    if (queue->input) {
        status =
            unit_set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &(UInt32){1}, sizeof(UInt32));
        status = status
                     ?: unit_set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &(UInt32){0},
                                 sizeof(UInt32));
    }
    status = status
                 ?: unit_set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                             sizeof(device));
    AudioStreamBasicDescription format = processing_format(queue->format.mSampleRate, mixed);
    status = status
                 ?: unit_set(unit, kAudioUnitProperty_StreamFormat,
                             queue->input ? kAudioUnitScope_Output : kAudioUnitScope_Input, queue->input ? 1 : 0,
                             &format, sizeof(format));
    status = status
                 ?: unit_set(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximum,
                             sizeof(maximum));
    status =
        status
            ?: unit_set(unit,
                        queue->input ? kAudioOutputUnitProperty_SetInputCallback : kAudioUnitProperty_SetRenderCallback,
                        queue->input ? kAudioUnitScope_Global : kAudioUnitScope_Input, 0, &callback, sizeof(callback));
    if (status == noErr && queue->assignments != nullptr) {
        status = assign_channels(queue, device_channels);
    }
    status = status ?: AudioUnitAddPropertyListener(unit, kAudioOutputUnitProperty_IsRunning, unit_changed, queue);
    status = status ?: AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, unit_changed, queue);
    return status ?: AudioUnitInitialize(unit);
}

static void queue_unprepare(AudioQueueRef queue) {
    if (queue->unit != nullptr) {
        AudioOutputUnitStop(queue->unit);
        AudioUnitUninitialize(queue->unit);
        AudioComponentInstanceDispose(queue->unit);
        queue->unit = nullptr;
    }
    if (queue->effect != nullptr) {
        AudioUnitUninitialize(queue->effect);
        AudioComponentInstanceDispose(queue->effect);
        queue->effect = nullptr;
    }
    if (queue->offline_converter != nullptr) {
        AudioConverterDispose(queue->offline_converter);
        queue->offline_converter = nullptr;
    }
    queue_stage_free(queue->stage);
    queue_stage_free(queue->mixed);
    free(queue->captured);
    free(queue->matrix);
    free(queue->ring);
    queue->stage = nullptr;
    queue->mixed = nullptr;
    queue->captured = nullptr;
    queue->matrix = nullptr;
    queue->ring = nullptr;
    queue->prepared = false;
}

static OSStatus queue_prepare(AudioQueueRef queue) {
    if (queue->prepared) {
        return noErr;
    }
    UInt32 channels = queue->processing.mChannelsPerFrame;
    Float64 rate = queue->format.mSampleRate;
    AudioStreamBasicDescription destination = queue->offline ? queue->offline_format : device_format(queue);
    if (destination.mChannelsPerFrame == 0) {
        return kAudioQueueErr_InvalidDevice;
    }
    UInt32 mixed = channels;
    if (!queue->input && queue->assignments == nullptr) {
        mixed = channels == 1 && destination.mChannelsPerFrame >= 2 ? 2
                : channels > destination.mChannelsPerFrame          ? destination.mChannelsPerFrame
                                                                    : channels;
    }
    queue->stage = queue_stage_new(channels);
    queue->mixed = queue_stage_new(mixed);
    queue->captured = calloc(1, queue_list_size(channels));
    queue->ring_capacity = (UInt32)fmax(fmax(rate, 4 * stage_frames), queue->decode_frames);
    queue->ring = calloc((size_t)channels * queue->ring_capacity, sizeof(*queue->ring));
    OSStatus status = noErr;
    if (!queue->input) {
        matrix_make(queue, mixed);
        if (queue->time_pitch) {
            status = effect_prepare(queue);
        }
    }
    if (queue->offline) {
        queue->tail = 0;
        queue->largest_cycle = stage_frames;
        AudioStreamBasicDescription format = processing_format(rate, mixed);
        status = status ?: AudioConverterNew(&format, &queue->offline_format, &queue->offline_converter);
    } else {
        status = status ?: unit_prepare(queue, mixed, destination.mChannelsPerFrame);
        Float64 ratio = rate / destination.mSampleRate;
        UInt32 cycle = device_frames(queue, kAudioDevicePropertyBufferFrameSize);
        UInt32 latency = device_frames(queue, kAudioDevicePropertyLatency) +
                         device_frames(queue, kAudioDevicePropertySafetyOffset) + cycle;
        queue->largest_cycle = (UInt32)(cycle * ratio) + 1;
        queue->tail = (UInt32)(latency * ratio);
    }
    if (status != noErr) {
        queue_unprepare(queue);
        return status;
    }
    queue->prepared = true;
    return noErr;
}

// How much is decoded before it plays.
static UInt32 decode_target(AudioQueueRef queue) {
    os_unfair_lock_lock(&queue->ring_lock);
    UInt32 needed = 2 * queue->largest_cycle * (queue->effect != nullptr ? 2 : 1);
    os_unfair_lock_unlock(&queue->ring_lock);
    UInt32 wanted = queue->decode_frames != 0                          ? queue->decode_frames
                    : queue->format.mFormatID == kAudioFormatLinearPCM ? 0
                                                                       : 2 * stage_frames;
    return wanted > needed ? wanted : needed;
}

// MARK: - States

static void timeline_reset(AudioQueueRef queue) {
    os_unfair_lock_lock(&queue->ring_lock);
    parameter_change *changes = queue->changes;
    queue->changes = nullptr;
    queue->read = 0;
    queue->written = 0;
    queue->end = -1;
    queue->anchor = 0;
    queue->anchor_host = 0;
    queue->reported = -INFINITY;
    queue->starts = true;
    memset(queue->levels, 0, queue->processing.mChannelsPerFrame * sizeof(*queue->levels));
    os_unfair_lock_unlock(&queue->ring_lock);
    changes_free(changes);
    queue->scheduled_end = 0;
}

static void queue_finish(AudioQueueRef queue) {
    if (queue->unit != nullptr) {
        AudioOutputUnitStop(queue->unit);
    }
    if (queue->input && queue->prepared) {
        queue_encode(queue, true);
    }
    queue_return_entries(queue);
    AudioConverterReset(queue->converter);
    if (queue->effect != nullptr) {
        AudioUnitReset(queue->effect, kAudioUnitScope_Global, 0);
    }
    queue->converter_ends = false;
    queue->stopping = false;
    queue->primed = false;
    timeline_reset(queue);
    if (queue->state != queue_stopped) {
        queue->state = queue_stopped;
        queue_post(queue, (queue_message){.property = kAudioQueueProperty_IsRunning});
    }
}

static bool played_to_end(AudioQueueRef queue) {
    os_unfair_lock_lock(&queue->ring_lock);
    bool ended = queue->end >= 0 && queue->read >= queue->end;
    os_unfair_lock_unlock(&queue->ring_lock);
    return ended;
}

static bool unit_running(AudioQueueRef queue) {
    UInt32 running = false;
    UInt32 size = sizeof(running);
    AudioUnitGetProperty(queue->unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size);
    return running;
}

static void queue_work(void *context) {
    AudioQueueRef queue = context;
    uintptr_t events = dispatch_source_get_data(queue->work);
    pthread_mutex_lock(&queue->control);
    if (queue->disposed) {
        pthread_mutex_unlock(&queue->control);
        return;
    }
    os_unfair_lock_lock(&queue->ring_lock);
    parameter_change *applied = queue->applied_changes;
    queue->applied_changes = nullptr;
    for (AudioQueueTimelineRef timeline = queue->timelines; events & work_discontinuity && timeline != nullptr;
         timeline = timeline->next) {
        timeline->discontinuous = true;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    changes_free(applied);
    if (queue->state == queue_running && !queue->offline) {
        if (events & work_running_changed && !unit_running(queue)) {
            queue_finish(queue);
        } else if (queue->input) {
            queue_encode(queue, false);
        } else {
            queue_decode(queue, decode_target(queue));
            if (played_to_end(queue)) {
                queue_finish(queue);
            }
        }
    }
    unlock_and_deliver(queue, false);
}

static void work_cancelled(void *context) {
    queue_release(context);
}

SWIPTERM_EXPORT OSStatus AudioQueuePrime(AudioQueueRef queue, UInt32 frames, UInt32 *prepared) {
    pthread_mutex_lock(&queue->control);
    if (queue->input) {
        pthread_mutex_unlock(&queue->control);
        return kAudioQueueErr_InvalidQueueType;
    }
    OSStatus status = queue_prepare(queue);
    if (status == noErr) {
        UInt32 target = decode_target(queue);
        queue_decode(queue, frames > target ? frames : target);
        queue->primed = true;
        if (prepared != nullptr) {
            os_unfair_lock_lock(&queue->ring_lock);
            *prepared = (UInt32)fmax(0, queue->written - queue->read);
            os_unfair_lock_unlock(&queue->ring_lock);
        }
    }
    unlock_and_deliver(queue, false);
    return status;
}

static UInt64 start_host_time(AudioQueueRef queue, const AudioTimeStamp *time) {
    if (time == nullptr) {
        return 0;
    }
    if (time->mFlags & kAudioTimeStampHostTimeValid) {
        return time->mHostTime;
    }
    AudioTimeStamp translated = {.mFlags = kAudioTimeStampHostTimeValid};
    return time->mFlags & kAudioTimeStampSampleTimeValid &&
                   AudioDeviceTranslateTime(queue_device(queue), time, &translated) == noErr
               ? translated.mHostTime
               : 0;
}

SWIPTERM_EXPORT OSStatus AudioQueueStart(AudioQueueRef queue, const AudioTimeStamp *time) {
    pthread_mutex_lock(&queue->control);
    if (queue->disposed || queue->disposes_when_stopped) {
        pthread_mutex_unlock(&queue->control);
        return kAudioQueueErr_DisposalPending;
    }
    if (queue->state == queue_running) {
        os_unfair_lock_lock(&queue->ring_lock);
        queue->stopping = false;
        queue->end = -1;
        os_unfair_lock_unlock(&queue->ring_lock);
        pthread_mutex_unlock(&queue->control);
        return noErr;
    }
    OSStatus status = queue_prepare(queue);
    if (status == noErr) {
        if (!queue->input) {
            queue_decode(queue, decode_target(queue));
        }
        UInt64 start = start_host_time(queue, time);
        os_unfair_lock_lock(&queue->ring_lock);
        queue->start_host = start;
        queue->anchor_host = 0;
        queue->starts = true;
        os_unfair_lock_unlock(&queue->ring_lock);
        status = queue->unit != nullptr ? AudioOutputUnitStart(queue->unit) : noErr;
    }
    if (status == noErr) {
        bool stopped = queue->state == queue_stopped;
        queue->state = queue_running;
        if (stopped) {
            queue_post(queue, (queue_message){.property = kAudioQueueProperty_IsRunning});
        }
        dispatch_source_merge_data(queue->work, work_cycle);
    }
    unlock_and_deliver(queue, false);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueStop(AudioQueueRef queue, Boolean immediate) {
    pthread_mutex_lock(&queue->control);
    if (!immediate && !queue->input && queue->state == queue_running) {
        queue->stopping = true;
        dispatch_source_merge_data(queue->work, work_cycle);
        pthread_mutex_unlock(&queue->control);
        return noErr;
    }
    queue_finish(queue);
    queue->resetting = immediate;
    unlock_and_deliver(queue, immediate);
    if (immediate) {
        pthread_mutex_lock(&queue->control);
        queue->resetting = false;
        pthread_mutex_unlock(&queue->control);
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueuePause(AudioQueueRef queue) {
    pthread_mutex_lock(&queue->control);
    OSStatus status = noErr;
    if (queue->state == queue_running) {
        status = queue->unit != nullptr ? AudioOutputUnitStop(queue->unit) : noErr;
        queue->state = queue_paused;
        if (queue->input) {
            queue_encode(queue, false);
        }
    }
    unlock_and_deliver(queue, false);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueFlush(AudioQueueRef queue) {
    pthread_mutex_lock(&queue->control);
    if (queue->input) {
        if (queue->prepared) {
            queue_encode(queue, true);
        }
    } else if (queue->entries != nullptr) {
        queue_entry *last = queue->entries;
        while (last->next != nullptr) {
            last = last->next;
        }
        last->flushes = true;
        if (queue->feed == nullptr) {
            queue->converter_ends = true;
        }
        dispatch_source_merge_data(queue->work, work_cycle);
    }
    unlock_and_deliver(queue, false);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueReset(AudioQueueRef queue) {
    pthread_mutex_lock(&queue->control);
    queue_return_entries(queue);
    AudioConverterReset(queue->converter);
    queue->converter_ends = false;
    queue->scheduled_end = 0;
    os_unfair_lock_lock(&queue->ring_lock);
    parameter_change *changes = queue->changes;
    queue->changes = nullptr;
    if (queue->input) {
        queue->read = queue->written;
    } else {
        queue->written = queue->read;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    changes_free(changes);
    queue->resetting = true;
    unlock_and_deliver(queue, true);
    pthread_mutex_lock(&queue->control);
    queue->resetting = false;
    pthread_mutex_unlock(&queue->control);
    return noErr;
}

// MARK: - Life

static OSStatus queue_new(const AudioStreamBasicDescription *format, bool input, UInt32 flags, AudioQueueRef *created) {
    bool interleaved = format->mChannelsPerFrame <= 1 || !(format->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    if (flags != 0 || format->mChannelsPerFrame == 0) {
        return kAudio_ParamError;
    }
    if (format->mFormatID == kAudioFormatLinearPCM && !interleaved) {
        return kAudioFormatUnsupportedDataFormatError;
    }
    AudioQueueRef queue = calloc(1, sizeof(*queue));
    queue->references = 1;
    queue->input = input;
    queue->format = *format;
    if (format->mFormatID == kAudioFormatLinearPCM) {
        queue->format.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved;
    } else {
        UInt32 size = sizeof(queue->format);
        AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, &queue->format);
    }
    pthread_mutex_init(&queue->control, nullptr);
    pthread_cond_init(&queue->delivered, nullptr);
    if (input && queue->format.mSampleRate == 0) {
        queue->format.mSampleRate = device_format(queue).mSampleRate;
    }
    queue->processing = processing_format(queue->format.mSampleRate, queue->format.mChannelsPerFrame);
    queue->time_pitch_algorithm = kAudioQueueTimePitchAlgorithm_Spectral;
    queue->parameters[kAudioQueueParam_Volume] = 1;
    queue->parameters[kAudioQueueParam_PlayRate] = 1;
    queue->gain = 1;
    queue->levels = calloc(queue->format.mChannelsPerFrame, sizeof(*queue->levels));
    timeline_reset(queue);
    dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_t target = dispatch_queue_create("com.apple.audio.AudioQueue.conversion", attributes);
    queue->work = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, target);
    dispatch_release(target);
    queue_retain(queue);
    dispatch_set_context(queue->work, queue);
    dispatch_source_set_event_handler_f(queue->work, queue_work);
    dispatch_source_set_cancel_handler_f(queue->work, work_cancelled);
    dispatch_activate(queue->work);
    OSStatus status = queue_converter_new(queue);
    if (status != noErr) {
        dispatch_source_cancel(queue->work);
        queue_release(queue);
        return status;
    }
    *created = queue;
    return noErr;
}

static void callbacks_use_run_loop(AudioQueueRef queue, CFRunLoopRef run_loop, CFStringRef mode) {
    if (run_loop == nullptr) {
        dispatch_queue_attr_t attributes =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        queue->callback_queue = dispatch_queue_create("com.apple.audio.AudioQueue.callbacks", attributes);
        return;
    }
    queue->run_loop = (CFRunLoopRef)CFRetain(run_loop);
    CFRunLoopSourceContext context = {
        .info = queue,
        .retain = source_retain,
        .release = source_release,
        .perform = deliver_run_loop,
    };
    queue->run_loop_source = CFRunLoopSourceCreate(nullptr, 0, &context);
    CFRunLoopAddSource(run_loop, queue->run_loop_source, mode != nullptr ? mode : kCFRunLoopCommonModes);
}

SWIPTERM_EXPORT OSStatus AudioQueueNewOutput(const AudioStreamBasicDescription *format,
                                             AudioQueueOutputCallback callback, void *context, CFRunLoopRef run_loop,
                                             CFStringRef mode, UInt32 flags, AudioQueueRef *created) {
    OSStatus status = callback != nullptr ? queue_new(format, false, flags, created) : kAudio_ParamError;
    if (status == noErr) {
        (*created)->output_callback = callback;
        (*created)->context = context;
        callbacks_use_run_loop(*created, run_loop, mode);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueNewInput(const AudioStreamBasicDescription *format, AudioQueueInputCallback callback,
                                            void *context, CFRunLoopRef run_loop, CFStringRef mode, UInt32 flags,
                                            AudioQueueRef *created) {
    OSStatus status = callback != nullptr ? queue_new(format, true, flags, created) : kAudio_ParamError;
    if (status == noErr) {
        (*created)->input_callback = callback;
        (*created)->context = context;
        callbacks_use_run_loop(*created, run_loop, mode);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueNewOutputWithDispatchQueue(AudioQueueRef *created,
                                                              const AudioStreamBasicDescription *format, UInt32 flags,
                                                              dispatch_queue_t callback_queue,
                                                              AudioQueueOutputCallbackBlock block) {
    OSStatus status = block != nullptr ? queue_new(format, false, flags, created) : kAudio_ParamError;
    if (status == noErr) {
        (*created)->output_block = Block_copy(block);
        (*created)->callback_queue = callback_queue;
        dispatch_retain(callback_queue);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueNewInputWithDispatchQueue(AudioQueueRef *created,
                                                             const AudioStreamBasicDescription *format, UInt32 flags,
                                                             dispatch_queue_t callback_queue,
                                                             AudioQueueInputCallbackBlock block) {
    OSStatus status = block != nullptr ? queue_new(format, true, flags, created) : kAudio_ParamError;
    if (status == noErr) {
        (*created)->input_block = Block_copy(block);
        (*created)->callback_queue = callback_queue;
        dispatch_retain(callback_queue);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueDispose(AudioQueueRef queue, Boolean immediate) {
    pthread_mutex_lock(&queue->control);
    if (queue->disposed) {
        pthread_mutex_unlock(&queue->control);
        return kAudioQueueErr_DisposalPending;
    }
    if (!immediate && queue->state != queue_stopped) {
        queue->disposes_when_stopped = true;
        pthread_mutex_unlock(&queue->control);
        return AudioQueueStop(queue, false);
    }
    queue->disposed = true;
    queue_unprepare(queue);
    queue_return_entries(queue);
    changes_free(queue->changes);
    changes_free(queue->applied_changes);
    queue->changes = nullptr;
    queue->applied_changes = nullptr;
    while (queue->deliverer != nullptr && !pthread_equal(queue->deliverer, pthread_self())) {
        pthread_cond_wait(&queue->delivered, &queue->control);
    }
    pthread_mutex_unlock(&queue->control);
    if (queue->run_loop_source != nullptr) {
        CFRunLoopSourceInvalidate(queue->run_loop_source);
    }
    dispatch_source_cancel(queue->work);
    queue_release(queue);
    return noErr;
}

// MARK: - Buffers

SWIPTERM_EXPORT OSStatus AudioQueueAllocateBufferWithPacketDescriptions(AudioQueueRef queue, UInt32 size,
                                                                        UInt32 packets, AudioQueueBufferRef *created) {
    AudioQueueBuffer contents = {
        .mAudioDataBytesCapacity = size,
        .mAudioData = calloc(1, size != 0 ? size : 1),
        .mPacketDescriptionCapacity = packets,
        .mPacketDescriptions = packets != 0 ? calloc(packets, sizeof(AudioStreamPacketDescription)) : nullptr,
    };
    queue_buffer *buffer = calloc(1, sizeof(*buffer));
    if (contents.mAudioData == nullptr || buffer == nullptr) {
        free(contents.mAudioData);
        free(contents.mPacketDescriptions);
        free(buffer);
        return kAudio_MemFullError;
    }
    memcpy(&buffer->buffer, &contents, sizeof(contents));
    pthread_mutex_lock(&queue->control);
    buffer->next = queue->buffers;
    queue->buffers = buffer;
    pthread_mutex_unlock(&queue->control);
    *created = &buffer->buffer;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueAllocateBuffer(AudioQueueRef queue, UInt32 size, AudioQueueBufferRef *created) {
    return AudioQueueAllocateBufferWithPacketDescriptions(queue, size, 0, created);
}

static queue_buffer **buffer_find(AudioQueueRef queue, AudioQueueBufferRef wanted) {
    for (queue_buffer **buffer = &queue->buffers; *buffer != nullptr; buffer = &(*buffer)->next) {
        if (&(*buffer)->buffer == wanted) {
            return buffer;
        }
    }
    return nullptr;
}

SWIPTERM_EXPORT OSStatus AudioQueueFreeBuffer(AudioQueueRef queue, AudioQueueBufferRef buffer) {
    pthread_mutex_lock(&queue->control);
    queue_buffer **found = buffer_find(queue, buffer);
    OSStatus status = found == nullptr          ? kAudioQueueErr_InvalidBuffer
                      : (*found)->enqueued != 0 ? kAudioQueueErr_BufferInQueue
                                                : noErr;
    if (status == noErr) {
        queue_buffer *freed = *found;
        *found = freed->next;
        free(freed->buffer.mAudioData);
        free(freed->buffer.mPacketDescriptions);
        free(freed);
    }
    pthread_mutex_unlock(&queue->control);
    return status;
}

static OSStatus entry_describe(AudioQueueRef queue, queue_entry *entry, UInt32 count,
                               const AudioStreamPacketDescription *packets) {
    const AudioStreamBasicDescription *format = &queue->format;
    if (format->mBytesPerPacket != 0) {
        entry->packet_count = entry->buffer->mAudioDataByteSize / format->mBytesPerPacket;
        entry->frames = (UInt64)entry->packet_count * format->mFramesPerPacket;
        return entry->packet_count != 0 ? noErr : kAudioQueueErr_BufferEmpty;
    }
    if (count == 0 || packets == nullptr) {
        count = entry->buffer->mPacketDescriptionCount;
        packets = entry->buffer->mPacketDescriptions;
    }
    if (count == 0 || packets == nullptr) {
        return kAudio_ParamError;
    }
    entry->packet_count = count;
    entry->packets = malloc(count * sizeof(*packets));
    memcpy(entry->packets, packets, count * sizeof(*packets));
    for (UInt32 index = 0; index < count; ++index) {
        entry->frames += packets[index].mVariableFramesInPacket != 0 ? packets[index].mVariableFramesInPacket
                                                                     : format->mFramesPerPacket;
    }
    return noErr;
}

// Returns when an entry plays that follows what is scheduled.
static Float64 entry_schedule(AudioQueueRef queue, queue_entry *entry, const AudioTimeStamp *time) {
    os_unfair_lock_lock(&queue->ring_lock);
    Float64 start = fmax(queue->scheduled_end, queue->read);
    Float64 wanted = -1;
    if (time != nullptr && time->mFlags & kAudioTimeStampSampleTimeValid) {
        wanted = time->mSampleTime;
    } else if (time != nullptr && time->mFlags & kAudioTimeStampHostTimeValid && queue->anchor_host != 0) {
        wanted = queue->anchor + queue_host_seconds(time->mHostTime - queue->anchor_host) * queue->format.mSampleRate;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    entry->start = wanted;
    start = fmax(start, wanted);
    UInt64 trimmed = (UInt64)entry->trimmed_start + entry->trimmed_end;
    queue->scheduled_end = start + (entry->frames > trimmed ? (Float64)(entry->frames - trimmed) : 0);
    return start;
}

SWIPTERM_EXPORT OSStatus AudioQueueEnqueueBufferWithParameters(
    AudioQueueRef queue, AudioQueueBufferRef buffer, UInt32 packet_count, const AudioStreamPacketDescription *packets,
    UInt32 trimmed_start, UInt32 trimmed_end, UInt32 parameter_count, const AudioQueueParameterEvent *parameters,
    const AudioTimeStamp *time, AudioTimeStamp *actual_time) {
    pthread_mutex_lock(&queue->control);
    queue_buffer **found = buffer_find(queue, buffer);
    OSStatus status = queue->disposed                                    ? kAudioQueueErr_DisposalPending
                      : queue->resetting || queue->stopping              ? kAudioQueueErr_EnqueueDuringReset
                      : found == nullptr                                 ? kAudioQueueErr_InvalidBuffer
                      : queue->input && (*found)->enqueued != 0          ? kAudioQueueErr_BufferEnqueuedTwice
                      : !queue->input && buffer->mAudioDataByteSize == 0 ? kAudioQueueErr_BufferEmpty
                                                                         : noErr;
    queue_entry *entry = nullptr;
    if (status == noErr) {
        entry = calloc(1, sizeof(*entry));
        entry->buffer = buffer;
        entry->trimmed_start = trimmed_start;
        entry->trimmed_end = trimmed_end;
        status = queue->input ? noErr : entry_describe(queue, entry, packet_count, packets);
    }
    if (status != noErr) {
        pthread_mutex_unlock(&queue->control);
        free(entry);
        return status;
    }
    if (queue->input) {
        buffer->mAudioDataByteSize = 0;
    } else {
        Float64 start = entry_schedule(queue, entry, time);
        if (actual_time != nullptr) {
            *actual_time = (AudioTimeStamp){.mSampleTime = start, .mFlags = kAudioTimeStampSampleTimeValid};
        }
        parameter_change **change = &entry->changes;
        for (UInt32 index = 0; index < parameter_count; ++index) {
            *change = calloc(1, sizeof(**change));
            (*change)->event = parameters[index];
            change = &(*change)->next;
        }
    }
    ++(*found)->enqueued;
    queue_entry **last = &queue->entries;
    while (*last != nullptr) {
        last = &(*last)->next;
    }
    *last = entry;
    if (queue->feed == nullptr) {
        queue->feed = entry;
    }
    if (queue->state == queue_running) {
        dispatch_source_merge_data(queue->work, work_cycle);
    }
    pthread_mutex_unlock(&queue->control);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueEnqueueBuffer(AudioQueueRef queue, AudioQueueBufferRef buffer, UInt32 packet_count,
                                                 const AudioStreamPacketDescription *packets) {
    return AudioQueueEnqueueBufferWithParameters(queue, buffer, packet_count, packets, 0, 0, 0, nullptr, nullptr,
                                                 nullptr);
}

// MARK: - Parameters and properties

static bool is_parameter(AudioQueueParameterID parameter) {
    return (parameter >= kAudioQueueParam_Volume && parameter <= kAudioQueueParam_VolumeRampTime) ||
           parameter == kAudioQueueParam_Pan;
}

SWIPTERM_EXPORT OSStatus AudioQueueGetParameter(AudioQueueRef queue, AudioQueueParameterID parameter,
                                                AudioQueueParameterValue *value) {
    if (!is_parameter(parameter)) {
        return kAudioQueueErr_InvalidParameter;
    }
    os_unfair_lock_lock(&queue->ring_lock);
    *value = parameter == kAudioQueueParam_Volume ? queue->gain : queue->parameters[parameter];
    os_unfair_lock_unlock(&queue->ring_lock);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueSetParameter(AudioQueueRef queue, AudioQueueParameterID parameter,
                                                AudioQueueParameterValue value) {
    if (!is_parameter(parameter)) {
        return kAudioQueueErr_InvalidParameter;
    }
    queue_set_parameter(queue, parameter, value);
    return noErr;
}

// Reads a property into `data` unless that is null. `size` is what fits, and then what there is.
static OSStatus property_read(AudioQueueRef queue, AudioQueuePropertyID property, void *data, UInt32 *size) {
    UInt32 number = 0;
    Float64 rate = 0;
    CFStringRef string = nullptr;
    AudioChannelLayout layout = {};
    const void *value = &number;
    UInt32 length = sizeof(number);
    AudioQueueLevelMeterState levels[queue->format.mChannelsPerFrame];
    void *cookie = nullptr;
    switch (property) {
    case kAudioQueueProperty_IsRunning:
        number = queue->state != queue_stopped;
        break;
    case kAudioQueueDeviceProperty_SampleRate:
        rate = device_format(queue).mSampleRate;
        value = &rate;
        length = sizeof(rate);
        break;
    case kAudioQueueDeviceProperty_NumberChannels:
        number = device_format(queue).mChannelsPerFrame;
        break;
    case kAudioQueueProperty_CurrentDevice: {
        value = &string;
        length = sizeof(string);
        AudioObjectPropertyAddress address = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                                              kAudioObjectPropertyElementMain};
        if (data != nullptr && *size >= length) {
            AudioObjectGetPropertyData(queue_device(queue), &address, 0, nullptr, &length, &string);
        }
        break;
    }
    case kAudioQueueProperty_MagicCookie:
        value = queue->cookie;
        length = queue->cookie_size;
        if (queue->input) {
            OSStatus status = AudioConverterGetPropertyInfo(queue->converter, kAudioConverterCompressionMagicCookie,
                                                            &length, nullptr);
            if (status != noErr) {
                return kAudioQueueErr_InvalidProperty;
            }
            value = cookie = calloc(1, length != 0 ? length : 1);
            AudioConverterGetProperty(queue->converter, kAudioConverterCompressionMagicCookie, &length, cookie);
        }
        break;
    case kAudioQueueProperty_MaximumOutputPacketSize:
        if (!queue->input) {
            return kAudioQueueErr_InvalidQueueType;
        }
        number = queue->packet_size;
        break;
    case kAudioQueueProperty_StreamDescription:
        value = &queue->format;
        length = sizeof(queue->format);
        break;
    case kAudioQueueProperty_ChannelLayout:
        layout.mChannelLayoutTag = default_layout(queue->format.mChannelsPerFrame);
        value = queue->layout != nullptr ? queue->layout : &layout;
        length = queue->layout != nullptr ? queue->layout_size : offsetof(AudioChannelLayout, mChannelDescriptions);
        break;
    case kAudioQueueProperty_EnableLevelMetering:
        number = queue->metering;
        break;
    case kAudioQueueProperty_CurrentLevelMeter:
    case kAudioQueueProperty_CurrentLevelMeterDB:
        length = sizeof(levels);
        value = levels;
        os_unfair_lock_lock(&queue->ring_lock);
        memcpy(levels, queue->levels, length);
        os_unfair_lock_unlock(&queue->ring_lock);
        for (UInt32 channel = 0;
             property == kAudioQueueProperty_CurrentLevelMeterDB && channel < queue->format.mChannelsPerFrame;
             ++channel) {
            levels[channel].mAveragePower = 20 * log10f(fmaxf(levels[channel].mAveragePower, 1e-6f));
            levels[channel].mPeakPower = 20 * log10f(fmaxf(levels[channel].mPeakPower, 1e-6f));
        }
        break;
    case kAudioQueueProperty_DecodeBufferSizeFrames:
        number = decode_target(queue);
        break;
    case kAudioQueueProperty_ConverterError:
        number = (UInt32)queue->converter_error;
        break;
    case kAudioQueueProperty_EnableTimePitch:
        number = queue->time_pitch;
        break;
    case kAudioQueueProperty_TimePitchAlgorithm:
        number = queue->time_pitch_algorithm;
        break;
    case kAudioQueueProperty_TimePitchBypass:
        number = queue->time_pitch_bypass;
        break;
    default:
        return kAudioQueueErr_InvalidProperty;
    }
    OSStatus status = noErr;
    if (data != nullptr) {
        // An array of levels may be read in part.
        bool partial = value == levels && *size % sizeof(*levels) == 0;
        if (*size < length && !partial) {
            status = kAudioQueueErr_InvalidPropertySize;
        } else {
            length = *size < length ? *size : length;
            if (length != 0) {
                memcpy(data, value, length);
            }
        }
    }
    free(cookie);
    *size = length;
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueGetPropertySize(AudioQueueRef queue, AudioQueuePropertyID property, UInt32 *size) {
    pthread_mutex_lock(&queue->control);
    OSStatus status = property_read(queue, property, nullptr, size);
    pthread_mutex_unlock(&queue->control);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueGetProperty(AudioQueueRef queue, AudioQueuePropertyID property, void *data,
                                               UInt32 *size) {
    pthread_mutex_lock(&queue->control);
    OSStatus status = property_read(queue, property, data, size);
    pthread_mutex_unlock(&queue->control);
    return status;
}

static void copy_replace(void **copy, const void *data, size_t size) {
    free(*copy);
    *copy = malloc(size != 0 ? size : 1);
    if (size != 0) {
        memcpy(*copy, data, size);
    }
}

static OSStatus device_choose(AudioQueueRef queue, CFStringRef uid) {
    if (uid != nullptr && device_find(uid) == kAudioObjectUnknown) {
        return kAudioQueueErr_InvalidDevice;
    }
    if (queue->device_uid != nullptr) {
        CFRelease(queue->device_uid);
    }
    queue->device_uid = uid != nullptr ? CFStringCreateCopy(nullptr, uid) : nullptr;
    if (queue->unit == nullptr) {
        return noErr;
    }
    AudioObjectID device = queue_device(queue);
    OSStatus status = unit_set(queue->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                               sizeof(device));
    dispatch_source_merge_data(queue->work, work_discontinuity);
    return status;
}

static OSStatus property_write(AudioQueueRef queue, AudioQueuePropertyID property, const void *data, UInt32 size) {
    UInt32 number = 0;
    switch (property) {
    case kAudioQueueProperty_EnableLevelMetering:
    case kAudioQueueProperty_DecodeBufferSizeFrames:
    case kAudioQueueProperty_EnableTimePitch:
    case kAudioQueueProperty_TimePitchAlgorithm:
    case kAudioQueueProperty_TimePitchBypass:
        if (size != sizeof(number)) {
            return kAudioQueueErr_InvalidPropertySize;
        }
        memcpy(&number, data, size);
        break;
    default:
        break;
    }
    bool stopped = queue->state == queue_stopped && !queue->primed;
    switch (property) {
    case kAudioQueueProperty_CurrentDevice: {
        if (size != sizeof(CFStringRef)) {
            return kAudioQueueErr_InvalidPropertySize;
        }
        return device_choose(queue, *(const CFStringRef *)data);
    }
    case kAudioQueueProperty_MagicCookie:
        if (queue->input) {
            return kAudioQueueErr_InvalidQueueType;
        }
        copy_replace(&queue->cookie, data, size);
        queue->cookie_size = size;
        return AudioConverterSetProperty(queue->converter, kAudioConverterDecompressionMagicCookie, size, data);
    case kAudioQueueProperty_ChannelLayout:
        if (size < offsetof(AudioChannelLayout, mChannelDescriptions)) {
            return kAudioQueueErr_InvalidPropertySize;
        }
        if (!stopped) {
            return kAudioQueueErr_InvalidRunState;
        }
        copy_replace((void **)&queue->layout, data, size);
        queue->layout_size = size;
        queue_unprepare(queue);
        return noErr;
    case kAudioQueueProperty_ChannelAssignments: {
        const AudioQueueChannelAssignment *assignments = data;
        UInt32 channels = queue->format.mChannelsPerFrame;
        if (size != channels * sizeof(*assignments)) {
            return kAudioQueueErr_InvalidPropertySize;
        }
        if (!stopped) {
            return kAudioQueueErr_InvalidRunState;
        }
        OSStatus status = device_choose(queue, assignments[0].mDeviceUID);
        if (status != noErr) {
            return status;
        }
        for (UInt32 channel = 0; channel < channels; ++channel) {
            CFRetain(assignments[channel].mDeviceUID);
            if (queue->assignments != nullptr) {
                CFRelease(queue->assignments[channel].mDeviceUID);
            }
        }
        copy_replace((void **)&queue->assignments, data, size);
        queue_unprepare(queue);
        return noErr;
    }
    case kAudioQueueProperty_EnableLevelMetering:
        queue->metering = number != 0;
        return noErr;
    case kAudioQueueProperty_DecodeBufferSizeFrames:
        queue->decode_frames = number;
        if (stopped) {
            queue_unprepare(queue);
        }
        return noErr;
    case kAudioQueueProperty_EnableTimePitch:
    case kAudioQueueProperty_TimePitchAlgorithm:
        if (queue->input) {
            return kAudioQueueErr_InvalidQueueType;
        }
        if (!stopped) {
            return kAudioQueueErr_InvalidRunState;
        }
        if (property == kAudioQueueProperty_EnableTimePitch) {
            queue->time_pitch = number != 0;
        } else if (!queue->time_pitch) {
            return kAudioQueueErr_InvalidRunState;
        } else if (number != kAudioQueueTimePitchAlgorithm_Spectral &&
                   number != kAudioQueueTimePitchAlgorithm_TimeDomain &&
                   number != kAudioQueueTimePitchAlgorithm_Varispeed) {
            return kAudioQueueErr_InvalidPropertyValue;
        } else {
            queue->time_pitch_algorithm = number;
        }
        queue_unprepare(queue);
        return noErr;
    case kAudioQueueProperty_TimePitchBypass:
        queue->time_pitch_bypass = number != 0;
        return queue->effect != nullptr
                   ? unit_set(queue->effect, kAudioUnitProperty_BypassEffect, kAudioUnitScope_Global, 0,
                              &queue->time_pitch_bypass, sizeof(queue->time_pitch_bypass))
                   : noErr;
    default:
        return kAudioQueueErr_InvalidProperty;
    }
}

SWIPTERM_EXPORT OSStatus AudioQueueSetProperty(AudioQueueRef queue, AudioQueuePropertyID property, const void *data,
                                               UInt32 size) {
    pthread_mutex_lock(&queue->control);
    OSStatus status = property_write(queue, property, data, size);
    if (status == noErr) {
        queue_post(queue, (queue_message){.property = property});
    }
    unlock_and_deliver(queue, false);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioQueueAddPropertyListener(AudioQueueRef queue, AudioQueuePropertyID property,
                                                       AudioQueuePropertyListenerProc proc, void *context) {
    queue_listener *listener = malloc(sizeof(*listener));
    *listener = (queue_listener){.property = property, .proc = proc, .context = context};
    pthread_mutex_lock(&queue->control);
    queue_listener **last = &queue->listeners;
    while (*last != nullptr) {
        last = &(*last)->next;
    }
    *last = listener;
    pthread_mutex_unlock(&queue->control);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueRemovePropertyListener(AudioQueueRef queue, AudioQueuePropertyID property,
                                                          AudioQueuePropertyListenerProc proc, void *context) {
    pthread_mutex_lock(&queue->control);
    for (queue_listener **listener = &queue->listeners; *listener != nullptr; listener = &(*listener)->next) {
        if ((*listener)->property == property && (*listener)->proc == proc && (*listener)->context == context) {
            queue_listener *removed = *listener;
            *listener = removed->next;
            free(removed);
            break;
        }
    }
    pthread_mutex_unlock(&queue->control);
    return noErr;
}

// MARK: - Time

SWIPTERM_EXPORT OSStatus AudioQueueCreateTimeline(AudioQueueRef queue, AudioQueueTimelineRef *created) {
    AudioQueueTimelineRef timeline = calloc(1, sizeof(*timeline));
    os_unfair_lock_lock(&queue->ring_lock);
    timeline->next = queue->timelines;
    queue->timelines = timeline;
    os_unfair_lock_unlock(&queue->ring_lock);
    *created = timeline;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueDisposeTimeline(AudioQueueRef queue, AudioQueueTimelineRef timeline) {
    os_unfair_lock_lock(&queue->ring_lock);
    AudioQueueTimelineRef *found = &queue->timelines;
    while (*found != nullptr && *found != timeline) {
        found = &(*found)->next;
    }
    bool exists = *found != nullptr;
    if (exists) {
        *found = timeline->next;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    if (!exists) {
        return kAudio_ParamError;
    }
    free(timeline);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueGetCurrentTime(AudioQueueRef queue, AudioQueueTimelineRef timeline,
                                                  AudioTimeStamp *time, Boolean *discontinuity) {
    if (queue->state == queue_stopped) {
        return kAudioQueueErr_InvalidRunState;
    }
    UInt64 now = mach_absolute_time();
    os_unfair_lock_lock(&queue->ring_lock);
    Float64 latest = queue->input ? queue->written : queue->read;
    Float64 sample = queue->offline ? latest : queue->reported;
    if (queue->anchor_host != 0 && !queue->offline) {
        Float64 speed =
            queue->effect != nullptr && !queue->time_pitch_bypass ? queue->parameters[kAudioQueueParam_PlayRate] : 1;
        sample = queue->anchor + queue_host_seconds(now - queue->anchor_host) * queue->format.mSampleRate * speed;
        sample = fmax(fmin(sample, latest), queue->reported);
        queue->reported = sample;
    }
    if (isinf(sample)) {
        sample = 0;
    }
    if (timeline != nullptr) {
        if (discontinuity != nullptr) {
            *discontinuity = timeline->discontinuous;
        }
        timeline->discontinuous = false;
    } else if (discontinuity != nullptr) {
        *discontinuity = false;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    if (time != nullptr) {
        *time = (AudioTimeStamp){
            .mSampleTime = sample,
            .mHostTime = now,
            .mRateScalar = 1,
            .mFlags = kAudioTimeStampSampleHostTimeValid | kAudioTimeStampRateScalarValid,
        };
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueDeviceGetCurrentTime(AudioQueueRef queue, AudioTimeStamp *time) {
    pthread_mutex_lock(&queue->control);
    AudioObjectID device = queue_device(queue);
    pthread_mutex_unlock(&queue->control);
    return AudioDeviceGetCurrentTime(device, time);
}

SWIPTERM_EXPORT OSStatus AudioQueueDeviceTranslateTime(AudioQueueRef queue, const AudioTimeStamp *time,
                                                       AudioTimeStamp *translated) {
    pthread_mutex_lock(&queue->control);
    AudioObjectID device = queue_device(queue);
    pthread_mutex_unlock(&queue->control);
    return AudioDeviceTranslateTime(device, time, translated);
}

SWIPTERM_EXPORT OSStatus AudioQueueDeviceGetNearestStartTime(AudioQueueRef queue, AudioTimeStamp *time, UInt32 flags) {
    pthread_mutex_lock(&queue->control);
    AudioObjectID device = queue_device(queue);
    pthread_mutex_unlock(&queue->control);
    return flags != 0
               ? kAudio_ParamError
               : AudioDeviceGetNearestStartTime(device, time, queue->input ? kAudioDeviceStartTimeIsInputFlag : 0);
}

// MARK: - Offline rendering

SWIPTERM_EXPORT OSStatus AudioQueueSetOfflineRenderFormat(AudioQueueRef queue,
                                                          const AudioStreamBasicDescription *format,
                                                          const AudioChannelLayout *layout) {
    pthread_mutex_lock(&queue->control);
    OSStatus status = queue->input                    ? kAudioQueueErr_InvalidQueueType
                      : queue->state != queue_stopped ? kAudioQueueErr_InvalidRunState
                                                      : noErr;
    if (status == noErr) {
        queue_unprepare(queue);
        queue->offline = format != nullptr;
        if (format != nullptr) {
            queue->offline_format = *format;
        }
        free(queue->offline_layout);
        queue->offline_layout = nullptr;
        if (layout != nullptr) {
            copy_replace((void **)&queue->offline_layout, layout,
                         offsetof(AudioChannelLayout, mChannelDescriptions) +
                             layout->mNumberChannelDescriptions * sizeof(AudioChannelDescription));
        }
    }
    pthread_mutex_unlock(&queue->control);
    return status;
}

static OSStatus supply_mixed(AudioConverterRef converter, UInt32 *frames, AudioBufferList *data,
                             AudioStreamPacketDescription **descriptions, void *context) {
    (void)converter;
    (void)descriptions;
    AudioQueueRef queue = context;
    UInt32 count = *frames < stage_frames ? *frames : stage_frames;
    queue_decode(queue, 2 * stage_frames);
    os_unfair_lock_lock(&queue->ring_lock);
    Float64 waiting = queue->written - queue->read;
    os_unfair_lock_unlock(&queue->ring_lock);
    if (waiting < 1) {
        *frames = 0;
        return queue->stopping ? noErr : converter_dry;
    }
    count = queue->effect == nullptr && waiting < count ? (UInt32)waiting : count;
    queue_mix(queue, count, queue->mixed, 0);
    queue_stage_slice(queue->mixed, 0, count, data);
    *frames = count;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueOfflineRender(AudioQueueRef queue, const AudioTimeStamp *time,
                                                 AudioQueueBufferRef buffer, UInt32 frames) {
    (void)time;
    pthread_mutex_lock(&queue->control);
    OSStatus status = !queue->offline                         ? kAudioQueueErr_InvalidOfflineMode
                      : queue->state != queue_running         ? kAudioQueueErr_InvalidRunState
                      : buffer_find(queue, buffer) == nullptr ? kAudioQueueErr_InvalidBuffer
                                                              : noErr;
    if (status != noErr) {
        pthread_mutex_unlock(&queue->control);
        return status;
    }
    UInt32 frame_size = queue->offline_format.mBytesPerFrame;
    if (frames > buffer->mAudioDataBytesCapacity / frame_size) {
        frames = buffer->mAudioDataBytesCapacity / frame_size;
    }
    AudioBufferList data = {
        .mNumberBuffers = 1,
        .mBuffers = {{
            .mNumberChannels = queue->offline_format.mChannelsPerFrame,
            .mDataByteSize = frames * frame_size,
            .mData = buffer->mAudioData,
        }},
    };
    if (frames != 0) {
        status =
            AudioConverterFillComplexBuffer(queue->offline_converter, supply_mixed, queue, &frames, &data, nullptr);
        status = status == converter_dry ? noErr : status;
    }
    buffer->mAudioDataByteSize = frames * frame_size;
    if (queue->stopping && queue->entries == nullptr && played_to_end(queue)) {
        queue_finish(queue);
    }
    unlock_and_deliver(queue, false);
    return status;
}

// MARK: - Processing taps

SWIPTERM_EXPORT OSStatus AudioQueueProcessingTapNew(AudioQueueRef queue, AudioQueueProcessingTapCallback callback,
                                                    void *context, AudioQueueProcessingTapFlags flags, UInt32 *maximum,
                                                    AudioStreamBasicDescription *format,
                                                    AudioQueueProcessingTapRef *created) {
    bool before = flags & kAudioQueueProcessingTap_PreEffects;
    bool after = flags & kAudioQueueProcessingTap_PostEffects;
    if (callback == nullptr || before == after) {
        return kAudio_ParamError;
    }
    AudioQueueProcessingTapRef tap = calloc(1, sizeof(*tap));
    tap->queue = queue;
    tap->callback = callback;
    tap->context = context;
    tap->flags = flags;
    tap->buffers = queue_stage_new(queue->processing.mChannelsPerFrame);
    os_unfair_lock_lock(&queue->ring_lock);
    bool occupied = queue->tap != nullptr;
    if (!occupied) {
        queue->tap = tap;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    if (occupied) {
        queue_stage_free(tap->buffers);
        free(tap);
        return kAudioQueueErr_TooManyTaps;
    }
    *maximum = stage_frames;
    *format = queue->processing;
    *created = tap;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueProcessingTapDispose(AudioQueueProcessingTapRef tap) {
    AudioQueueRef queue = tap->queue;
    os_unfair_lock_lock(&queue->ring_lock);
    queue->tap = nullptr;
    os_unfair_lock_unlock(&queue->ring_lock);
    while (atomic_load(&tap->busy) && !pthread_equal(tap->thread, pthread_self())) {
        usleep(500);
    }
    queue_stage_free(tap->buffers);
    free(tap);
    return noErr;
}
