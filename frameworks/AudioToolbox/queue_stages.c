#include "queue.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// What a queue does to the samples between its ring and the device: the processing tap, the time/pitch processor, the
// meters, and the mix of its channels.

AudioBufferList *queue_stage_new(UInt32 channels) {
    AudioBufferList *stage = calloc(1, queue_list_size(channels));
    stage->mNumberBuffers = channels;
    for (UInt32 channel = 0; channel < channels; ++channel) {
        stage->mBuffers[channel] = (AudioBuffer){
            .mNumberChannels = 1,
            .mDataByteSize = stage_frames * sizeof(Float32),
            .mData = calloc(stage_frames, sizeof(Float32)),
        };
    }
    return stage;
}

void queue_stage_free(AudioBufferList *stage) {
    if (stage == nullptr) {
        return;
    }
    for (UInt32 channel = 0; channel < stage->mNumberBuffers; ++channel) {
        free(stage->mBuffers[channel].mData);
    }
    free(stage);
}

void queue_stage_slice(const AudioBufferList *stage, UInt32 offset, UInt32 frames, AudioBufferList *slice) {
    slice->mNumberBuffers = stage->mNumberBuffers;
    for (UInt32 channel = 0; channel < stage->mNumberBuffers; ++channel) {
        slice->mBuffers[channel] = (AudioBuffer){
            .mNumberChannels = 1,
            .mDataByteSize = frames * sizeof(Float32),
            .mData = (Float32 *)stage->mBuffers[channel].mData + offset,
        };
    }
}

void queue_stage_silence(const AudioBufferList *stage, UInt32 offset, UInt32 frames) {
    for (UInt32 channel = 0; channel < stage->mNumberBuffers; ++channel) {
        memset((Float32 *)stage->mBuffers[channel].mData + offset, 0, frames * sizeof(Float32));
    }
}

static Float64 host_frequency(void) {
    static dispatch_once_t once;
    static Float64 frequency;
    dispatch_once(&once, ^{
        mach_timebase_info_data_t timebase;
        mach_timebase_info(&timebase);
        frequency = 1e9 * timebase.denom / timebase.numer;
    });
    return frequency;
}

Float64 queue_host_seconds(UInt64 host_time) {
    return (Float64)(SInt64)host_time / host_frequency();
}

UInt64 queue_host_duration(Float64 seconds) {
    return (UInt64)(SInt64)llround(seconds * host_frequency());
}

// MARK: - Parameters

// Takes a queue whose ring lock is held.
static void parameter_apply(AudioQueueRef queue, AudioQueueParameterID parameter, AudioQueueParameterValue value) {
    if (parameter >= parameter_count) {
        return;
    }
    queue->parameters[parameter] = value;
    switch (parameter) {
    case kAudioQueueParam_Volume:
        queue->gain_frames = (UInt32)(queue->parameters[kAudioQueueParam_VolumeRampTime] * queue->format.mSampleRate);
        queue->gain_step = queue->gain_frames != 0 ? (value - queue->gain) / (Float32)queue->gain_frames : 0;
        if (queue->gain_frames == 0) {
            queue->gain = value;
        }
        break;
    case kAudioQueueParam_PlayRate:
        if (queue->effect != nullptr) {
            AudioUnitSetParameter(queue->effect, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, value, 0);
        }
        break;
    case kAudioQueueParam_Pitch:
        if (queue->effect != nullptr && queue->time_pitch_algorithm == kAudioQueueTimePitchAlgorithm_Spectral) {
            AudioUnitSetParameter(queue->effect, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, value, 0);
        }
        break;
    default:
        break;
    }
}

void queue_set_parameter(AudioQueueRef queue, AudioQueueParameterID parameter, AudioQueueParameterValue value) {
    os_unfair_lock_lock(&queue->ring_lock);
    parameter_apply(queue, parameter, value);
    os_unfair_lock_unlock(&queue->ring_lock);
}

// MARK: - Stages

static void ring_read(AudioQueueRef queue, UInt32 frames, AudioBufferList *data, AudioQueueProcessingTapFlags *flags) {
    os_unfair_lock_lock(&queue->ring_lock);
    Float64 waiting = queue->written - queue->read;
    UInt32 ready = waiting <= 0 ? 0 : waiting < frames ? (UInt32)waiting : frames;
    UInt32 position = (UInt32)fmod(queue->read, queue->ring_capacity);
    UInt32 first = queue->ring_capacity - position < ready ? queue->ring_capacity - position : ready;
    for (UInt32 channel = 0; channel < data->mNumberBuffers; ++channel) {
        const Float32 *source = queue->ring + (size_t)channel * queue->ring_capacity;
        Float32 *target = data->mBuffers[channel].mData;
        memcpy(target, source + position, first * sizeof(*target));
        memcpy(target + first, source, (ready - first) * sizeof(*target));
        memset(target + ready, 0, (frames - ready) * sizeof(*target));
    }
    queue->read += frames;
    if (queue->largest_cycle < frames) {
        queue->largest_cycle = frames;
    }
    while (queue->changes != nullptr && queue->changes->time < queue->read) {
        parameter_change *change = queue->changes;
        queue->changes = change->next;
        parameter_apply(queue, change->event.mID, change->event.mValue);
        change->next = queue->applied_changes;
        queue->applied_changes = change;
    }
    if (queue->starts) {
        queue->starts = false;
        *flags |= kAudioQueueProcessingTap_StartOfStream;
    }
    if (queue->end >= 0 && queue->read >= queue->end) {
        *flags |= kAudioQueueProcessingTap_EndOfStream;
    }
    os_unfair_lock_unlock(&queue->ring_lock);
}

// Passes the source of a tap through it if it is where `position` says.
static void tap_process(AudioQueueRef queue, AudioQueueProcessingTapFlags position, UInt32 frames,
                        AudioBufferList *data, const AudioBufferList *captured, UInt32 offset) {
    os_unfair_lock_lock(&queue->ring_lock);
    AudioQueueProcessingTapRef tap = queue->tap;
    if (tap != nullptr && !(tap->flags & position)) {
        tap = nullptr;
    }
    if (tap != nullptr) {
        atomic_store(&tap->busy, true);
    }
    Float64 time = queue->read;
    os_unfair_lock_unlock(&queue->ring_lock);
    AudioQueueProcessingTapFlags flags = 0;
    if (tap == nullptr) {
        if (captured != nullptr) {
            return;
        }
        if (position == kAudioQueueProcessingTap_PreEffects || queue->effect == nullptr) {
            ring_read(queue, frames, data, &flags);
        } else {
            AudioUnitRenderActionFlags render_flags = 0;
            AudioTimeStamp stamp = {.mSampleTime = queue->effect_time, .mFlags = kAudioTimeStampSampleTimeValid};
            queue->effect_time += frames;
            if (AudioUnitRender(queue->effect, &render_flags, &stamp, 0, frames, data) != noErr) {
                queue_stage_silence(data, 0, frames);
            }
        }
        return;
    }
    tap->thread = pthread_self();
    tap->source_time = time;
    tap->source_frames = 0;
    tap->captured = captured;
    tap->captured_offset = offset;
    tap->position = position;
    AudioTimeStamp stamp = {.mSampleTime = time, .mFlags = kAudioTimeStampSampleTimeValid};
    UInt32 produced = frames;
    flags = tap->flags;
    if (tap->flags & kAudioQueueProcessingTap_Siphon) {
        AudioQueueProcessingTapFlags source_flags = 0;
        AudioQueueProcessingTapGetSourceAudio(tap, frames, &stamp, &source_flags, &produced, data);
        flags |= source_flags;
    }
    tap->callback(tap->context, tap, frames, &stamp, &flags, &produced, data);
    if (produced < frames) {
        queue_stage_silence(data, produced, frames - produced);
    }
    tap->thread = nullptr;
    atomic_store(&tap->busy, false);
}

SWIPTERM_EXPORT OSStatus AudioQueueProcessingTapGetSourceAudio(AudioQueueProcessingTapRef tap, UInt32 frames,
                                                               AudioTimeStamp *time,
                                                               AudioQueueProcessingTapFlags *flags, UInt32 *produced,
                                                               AudioBufferList *data) {
    if (tap->thread == nullptr || !pthread_equal(tap->thread, pthread_self())) {
        return kAudioQueueErr_InvalidTapContext;
    }
    if (frames > stage_frames) {
        return kAudio_ParamError;
    }
    AudioQueueRef queue = tap->queue;
    AudioQueueProcessingTapFlags source_flags = 0;
    for (UInt32 channel = 0; channel < data->mNumberBuffers; ++channel) {
        if (data->mBuffers[channel].mData == nullptr) {
            data->mBuffers[channel].mData = tap->buffers->mBuffers[channel].mData;
        }
        data->mBuffers[channel].mDataByteSize = frames * sizeof(Float32);
    }
    if (tap->captured != nullptr) {
        UInt32 available = tap->captured->mBuffers[0].mDataByteSize / sizeof(Float32) - tap->captured_offset;
        frames = frames < available ? frames : available;
        for (UInt32 channel = 0; channel < data->mNumberBuffers; ++channel) {
            memmove(data->mBuffers[channel].mData,
                    (const Float32 *)tap->captured->mBuffers[channel].mData + tap->captured_offset,
                    frames * sizeof(Float32));
        }
        tap->captured_offset += frames;
    } else if (tap->position == kAudioQueueProcessingTap_PostEffects && queue->effect != nullptr) {
        AudioUnitRenderActionFlags render_flags = 0;
        AudioTimeStamp stamp = {.mSampleTime = queue->effect_time, .mFlags = kAudioTimeStampSampleTimeValid};
        queue->effect_time += frames;
        OSStatus status = AudioUnitRender(queue->effect, &render_flags, &stamp, 0, frames, data);
        if (status != noErr) {
            return status;
        }
    } else {
        ring_read(queue, frames, data, &source_flags);
    }
    if (time != nullptr) {
        *time = (AudioTimeStamp){.mSampleTime = tap->source_time + tap->source_frames,
                                 .mFlags = kAudioTimeStampSampleTimeValid};
    }
    tap->source_frames += frames;
    if (flags != nullptr) {
        *flags = source_flags;
    }
    if (produced != nullptr) {
        *produced = frames;
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioQueueProcessingTapGetQueueTime(AudioQueueProcessingTapRef tap, Float64 *time,
                                                             UInt32 *frames) {
    if (tap->queue->input) {
        return kAudioQueueErr_InvalidTapType;
    }
    if (tap->thread == nullptr || !pthread_equal(tap->thread, pthread_self())) {
        return kAudioQueueErr_InvalidTapContext;
    }
    *time = tap->source_time;
    *frames = tap->source_frames;
    return noErr;
}

OSStatus queue_render_source(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                             UInt32 frames, AudioBufferList *data) {
    (void)flags;
    (void)time;
    (void)bus;
    tap_process(context, kAudioQueueProcessingTap_PreEffects, frames, data, nullptr, 0);
    return noErr;
}

static void meter(AudioQueueRef queue, UInt32 frames, const AudioBufferList *data) {
    if (!queue->metering) {
        return;
    }
    Float32 average_decay = expf(-(Float32)frames / (Float32)(queue->format.mSampleRate * 0.1));
    Float32 peak_decay = expf(-(Float32)frames / (Float32)(queue->format.mSampleRate * 0.5));
    for (UInt32 channel = 0; channel < data->mNumberBuffers; ++channel) {
        const Float32 *samples = data->mBuffers[channel].mData;
        Float32 sum = 0;
        Float32 peak = 0;
        for (UInt32 frame = 0; frame < frames; ++frame) {
            Float32 magnitude = fabsf(samples[frame]);
            sum += magnitude * magnitude;
            peak = magnitude > peak ? magnitude : peak;
        }
        os_unfair_lock_lock(&queue->ring_lock);
        AudioQueueLevelMeterState *level = &queue->levels[channel];
        Float32 power = level->mAveragePower * level->mAveragePower * average_decay;
        level->mAveragePower = sqrtf(power + (frames != 0 ? sum / (Float32)frames : 0) * (1 - average_decay));
        level->mPeakPower = fmaxf(peak, level->mPeakPower * peak_decay);
        os_unfair_lock_unlock(&queue->ring_lock);
    }
}

void queue_mix(AudioQueueRef queue, UInt32 frames, AudioBufferList *data, UInt32 offset) {
    AudioBufferList *source = queue->stage;
    for (UInt32 channel = 0; channel < source->mNumberBuffers; ++channel) {
        source->mBuffers[channel].mDataByteSize = frames * sizeof(Float32);
    }
    tap_process(queue,
                queue->effect != nullptr ? kAudioQueueProcessingTap_PostEffects
                                         : kAudioQueueProcessingTap_PreEffects | kAudioQueueProcessingTap_PostEffects,
                frames, source, nullptr, 0);
    meter(queue, frames, source);
    os_unfair_lock_lock(&queue->ring_lock);
    Float32 pan = queue->parameters[kAudioQueueParam_Pan];
    Float32 gain = queue->gain;
    UInt32 ramp = queue->gain_frames < frames ? queue->gain_frames : frames;
    Float32 step = queue->gain_step;
    queue->gain_frames -= ramp;
    queue->gain = queue->gain_frames != 0 ? gain + step * (Float32)ramp : queue->parameters[kAudioQueueParam_Volume];
    Float32 final_gain = queue->gain;
    os_unfair_lock_unlock(&queue->ring_lock);
    bool balances = data->mNumberBuffers == 2 && source->mNumberBuffers <= 2;
    for (UInt32 output = 0; output < data->mNumberBuffers; ++output) {
        Float32 *target = (Float32 *)data->mBuffers[output].mData + offset;
        memset(target, 0, frames * sizeof(*target));
        Float32 balance = !balances ? 1 : output == 0 ? fminf(1, 1 - pan) : fminf(1, 1 + pan);
        for (UInt32 input = 0; input < source->mNumberBuffers; ++input) {
            Float32 level = queue->matrix[input * data->mNumberBuffers + output] * balance;
            if (level == 0) {
                continue;
            }
            const Float32 *samples = source->mBuffers[input].mData;
            for (UInt32 frame = 0; frame < ramp; ++frame) {
                target[frame] += samples[frame] * level * (gain + step * (Float32)frame);
            }
            for (UInt32 frame = ramp; frame < frames; ++frame) {
                target[frame] += samples[frame] * level * final_gain;
            }
        }
    }
}

// MARK: - Cycles

// Returns how many of the frames precede the time that the queue is to start at.
static UInt32 frames_before_start(AudioQueueRef queue, const AudioTimeStamp *time, UInt32 frames) {
    if (queue->start_host == 0 || !(time->mFlags & kAudioTimeStampHostTimeValid)) {
        return 0;
    }
    Float64 lead = queue_host_seconds(queue->start_host - time->mHostTime) * queue->format.mSampleRate;
    if (lead >= frames) {
        return frames;
    }
    queue->start_host = 0;
    return lead > 0 ? (UInt32)lead : 0;
}

static void anchor_set(AudioQueueRef queue, Float64 sample, const AudioTimeStamp *time, UInt32 offset) {
    if (time->mFlags & kAudioTimeStampHostTimeValid) {
        queue->anchor = sample;
        queue->anchor_host = time->mHostTime + queue_host_duration(offset / queue->format.mSampleRate);
    }
}

OSStatus queue_render(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                      UInt32 frames, AudioBufferList *data) {
    (void)bus;
    AudioQueueRef queue = context;
    os_unfair_lock_lock(&queue->ring_lock);
    UInt32 offset = frames_before_start(queue, time, frames);
    if (offset < frames) {
        anchor_set(queue, queue->read, time, offset);
    }
    os_unfair_lock_unlock(&queue->ring_lock);
    queue_stage_silence(data, 0, offset);
    if (offset == frames) {
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    queue_mix(queue, frames - offset, data, offset);
    dispatch_source_merge_data(queue->work, 1);
    return noErr;
}

OSStatus queue_capture(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                       UInt32 frames, AudioBufferList *data) {
    (void)bus;
    (void)data;
    AudioQueueRef queue = context;
    AudioBufferList *stage = queue->stage;
    AudioBufferList *slice = alloca(queue_list_size(stage->mNumberBuffers));
    for (UInt32 done = 0; done < frames;) {
        UInt32 count = frames - done < stage_frames ? frames - done : stage_frames;
        queue_stage_slice(stage, 0, count, slice);
        OSStatus status = AudioUnitRender(queue->unit, flags, time, 1, count, slice);
        if (status != noErr) {
            return status;
        }
        os_unfair_lock_lock(&queue->ring_lock);
        AudioTimeStamp chunk = *time;
        chunk.mHostTime += queue_host_duration(done / queue->format.mSampleRate);
        UInt32 skipped = frames_before_start(queue, &chunk, count);
        if (skipped < count) {
            anchor_set(queue, queue->written, &chunk, skipped);
        }
        os_unfair_lock_unlock(&queue->ring_lock);
        done += count;
        count -= skipped;
        if (count == 0) {
            continue;
        }
        // The tap reads one stage and writes another.
        const AudioBufferList *source = slice;
        queue_stage_slice(queue->mixed, 0, count, queue->captured);
        bool tapped = false;
        os_unfair_lock_lock(&queue->ring_lock);
        tapped = queue->tap != nullptr;
        os_unfair_lock_unlock(&queue->ring_lock);
        if (tapped) {
            tap_process(queue, kAudioQueueProcessingTap_PreEffects | kAudioQueueProcessingTap_PostEffects, count,
                        queue->captured, slice, skipped);
            source = queue->captured;
            skipped = 0;
        }
        AudioBufferList *metered = alloca(queue_list_size(source->mNumberBuffers));
        queue_stage_slice(source, skipped, count, metered);
        meter(queue, count, metered);
        os_unfair_lock_lock(&queue->ring_lock);
        // What the client has provided no buffers for is lost, the oldest first.
        if (queue->written + count - queue->read > queue->ring_capacity) {
            queue->read = queue->written + count - queue->ring_capacity;
        }
        UInt32 position = (UInt32)fmod(queue->written, queue->ring_capacity);
        UInt32 first = queue->ring_capacity - position < count ? queue->ring_capacity - position : count;
        for (UInt32 channel = 0; channel < metered->mNumberBuffers; ++channel) {
            Float32 *target = queue->ring + (size_t)channel * queue->ring_capacity;
            const Float32 *samples = metered->mBuffers[channel].mData;
            memcpy(target + position, samples, first * sizeof(*target));
            memcpy(target, samples + first, (count - first) * sizeof(*target));
        }
        queue->written += count;
        os_unfair_lock_unlock(&queue->ring_lock);
    }
    dispatch_source_merge_data(queue->work, 1);
    return noErr;
}
