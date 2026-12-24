#include "queue.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

// The conversions between the buffers that the client of a queue has enqueued and the queue's ring.

OSStatus queue_converter_new(AudioQueueRef queue) {
    OSStatus status = queue->input ? AudioConverterNew(&queue->processing, &queue->format, &queue->converter)
                                   : AudioConverterNew(&queue->format, &queue->processing, &queue->converter);
    if (status != noErr) {
        return status;
    }
    if (queue->input) {
        UInt32 size = sizeof(queue->format);
        AudioConverterGetProperty(queue->converter, kAudioConverterCurrentOutputStreamDescription, &size,
                                  &queue->format);
        queue->packet_size = queue->format.mBytesPerPacket;
        if (queue->packet_size == 0) {
            size = sizeof(queue->packet_size);
            status = AudioConverterGetProperty(queue->converter, kAudioConverterPropertyMaximumOutputPacketSize, &size,
                                               &queue->packet_size);
        }
    }
    queue->conversion = queue_stage_new(queue->processing.mChannelsPerFrame);
    return status;
}

static void converter_failed(AudioQueueRef queue, OSStatus status) {
    queue->converter_error = status;
    queue_post(queue, (queue_message){.property = kAudioQueueProperty_ConverterError});
    AudioConverterReset(queue->converter);
}

static void entry_return(AudioQueueRef queue, queue_entry *entry) {
    if (entry->buffer == nullptr) {
        return;
    }
    --((queue_buffer *)entry->buffer)->enqueued;
    queue_message message = {.buffer = entry->buffer, .time = entry->time};
    if (queue->input) {
        if (entry->packets != nullptr) {
            UInt32 described = entry->packet_count < entry->buffer->mPacketDescriptionCapacity
                                   ? entry->packet_count
                                   : entry->buffer->mPacketDescriptionCapacity;
            if (described != 0) {
                memcpy(entry->buffer->mPacketDescriptions, entry->packets, described * sizeof(*entry->packets));
            }
            entry->buffer->mPacketDescriptionCount = described;
        }
        message.packet_count = entry->packet_count;
        message.packets = entry->packets;
        entry->packets = nullptr;
    }
    entry->buffer = nullptr;
    queue_post(queue, message);
}

// Removes the first entry.
static void entry_finish(AudioQueueRef queue) {
    queue_entry *entry = queue->entries;
    entry_return(queue, entry);
    queue->entries = entry->next;
    if (queue->feed == entry) {
        queue->feed = entry->next;
    }
    queue->emitted = 0;
    while (entry->changes != nullptr) {
        parameter_change *change = entry->changes;
        entry->changes = change->next;
        free(change);
    }
    free(entry->packets);
    free(entry);
}

void queue_return_entries(AudioQueueRef queue) {
    while (queue->entries != nullptr) {
        entry_finish(queue);
    }
}

// MARK: - Output

static OSStatus supply_packets(AudioConverterRef converter, UInt32 *packets, AudioBufferList *data,
                               AudioStreamPacketDescription **descriptions, void *context) {
    (void)converter;
    AudioQueueRef queue = context;
    // The converter is done with what it got before.
    for (queue_entry *entry = queue->entries; entry != queue->feed; entry = entry->next) {
        entry_return(queue, entry);
    }
    queue_entry *entry = queue->feed;
    if (entry == nullptr || queue->converter_ends) {
        *packets = 0;
        data->mBuffers[0].mDataByteSize = 0;
        return queue->converter_ends || queue->stopping ? noErr : converter_dry;
    }
    UInt32 available = entry->packet_count - entry->fed_packets;
    UInt32 count = *packets < available ? *packets : available;
    data->mBuffers[0].mNumberChannels = queue->format.mChannelsPerFrame;
    if (entry->packets != nullptr) {
        data->mBuffers[0].mData = entry->buffer->mAudioData;
        data->mBuffers[0].mDataByteSize = entry->buffer->mAudioDataByteSize;
        if (descriptions != nullptr) {
            *descriptions = &entry->packets[entry->fed_packets];
        }
    } else {
        UInt32 size = queue->format.mBytesPerPacket;
        data->mBuffers[0].mData = (uint8_t *)entry->buffer->mAudioData + (size_t)entry->fed_packets * size;
        data->mBuffers[0].mDataByteSize = count * size;
    }
    *packets = count;
    entry->fed_packets += count;
    if (entry->fed_packets == entry->packet_count) {
        queue->converter_ends = entry->flushes;
        queue->feed = entry->next;
    }
    return noErr;
}

// Appends silence if there is no source.
static void ring_write(AudioQueueRef queue, const AudioBufferList *source, UInt32 offset, UInt32 frames) {
    os_unfair_lock_lock(&queue->ring_lock);
    if (queue->written < queue->read) {
        queue->written = queue->read;
    }
    UInt32 position = (UInt32)fmod(queue->written, queue->ring_capacity);
    UInt32 first = queue->ring_capacity - position < frames ? queue->ring_capacity - position : frames;
    for (UInt32 channel = 0; channel < queue->processing.mChannelsPerFrame; ++channel) {
        Float32 *target = queue->ring + (size_t)channel * queue->ring_capacity;
        if (source == nullptr) {
            memset(target + position, 0, first * sizeof(*target));
            memset(target, 0, (frames - first) * sizeof(*target));
        } else {
            const Float32 *samples = (const Float32 *)source->mBuffers[channel].mData + offset;
            memcpy(target + position, samples, first * sizeof(*target));
            memcpy(target, samples + first, (frames - first) * sizeof(*target));
        }
    }
    queue->written += frames;
    os_unfair_lock_unlock(&queue->ring_lock);
}

// Writes what has come out of the first entry without what the client trims.
static void entry_emit(AudioQueueRef queue, queue_entry *entry, UInt32 frames) {
    UInt64 start = queue->emitted;
    UInt64 end = start + frames;
    queue->emitted = end;
    UInt64 last = entry->frames > entry->trimmed_end ? entry->frames - entry->trimmed_end : 0;
    start = start < entry->trimmed_start ? entry->trimmed_start : start;
    end = end > last ? last : end;
    if (start < end) {
        ring_write(queue, queue->conversion, (UInt32)(start - (queue->emitted - frames)), (UInt32)(end - start));
    }
}

static void entry_begin(AudioQueueRef queue, queue_entry *entry) {
    entry->begun = true;
    os_unfair_lock_lock(&queue->ring_lock);
    parameter_change **last = &queue->changes;
    while (*last != nullptr) {
        last = &(*last)->next;
    }
    *last = entry->changes;
    for (parameter_change *change = entry->changes; change != nullptr; change = change->next) {
        change->time = queue->written;
    }
    entry->changes = nullptr;
    os_unfair_lock_unlock(&queue->ring_lock);
}

void queue_decode(AudioQueueRef queue, UInt32 ahead) {
    if (ahead > queue->ring_capacity) {
        ahead = queue->ring_capacity;
    }
    while (queue->entries != nullptr) {
        os_unfair_lock_lock(&queue->ring_lock);
        if (queue->written < queue->read) {
            queue->written = queue->read;
        }
        Float64 written = queue->written;
        Float64 room = ahead - (written - queue->read);
        os_unfair_lock_unlock(&queue->ring_lock);
        if (room < 1) {
            break;
        }
        queue_entry *entry = queue->entries;
        if (!entry->begun) {
            if (entry->start - written >= 1) {
                ring_write(queue, nullptr, 0, (UInt32)fmin(room, entry->start - written));
                continue;
            }
            entry_begin(queue, entry);
        }
        UInt64 left = entry->frames - queue->emitted;
        if (left == 0) {
            entry_finish(queue);
            continue;
        }
        UInt32 requested = (UInt32)fmin(fmin(room, stage_frames), (Float64)left);
        UInt32 frames = requested;
        AudioBufferList *target = alloca(queue_list_size(queue->conversion->mNumberBuffers));
        queue_stage_slice(queue->conversion, 0, frames, target);
        OSStatus status =
            AudioConverterFillComplexBuffer(queue->converter, supply_packets, queue, &frames, target, nullptr);
        entry_emit(queue, entry, frames);
        if (status == converter_dry) {
            break;
        }
        if (status != noErr) {
            converter_failed(queue, status);
            entry_finish(queue);
        } else if (frames < requested) {
            // The decoder has ended, with less than the packets promise.
            AudioConverterReset(queue->converter);
            queue->converter_ends = false;
            while (queue->entries != nullptr && queue->entries != queue->feed) {
                entry_finish(queue);
            }
        }
    }
    if (queue->entries == nullptr && queue->converter_ends) {
        AudioConverterReset(queue->converter);
        queue->converter_ends = false;
    }
    if (queue->entries == nullptr && queue->stopping) {
        os_unfair_lock_lock(&queue->ring_lock);
        if (queue->end < 0) {
            queue->end = fmax(queue->written, queue->read) + queue->tail;
        }
        os_unfair_lock_unlock(&queue->ring_lock);
    }
}

// MARK: - Input

static OSStatus supply_samples(AudioConverterRef converter, UInt32 *frames, AudioBufferList *data,
                               AudioStreamPacketDescription **descriptions, void *context) {
    (void)converter;
    (void)descriptions;
    AudioQueueRef queue = context;
    os_unfair_lock_lock(&queue->ring_lock);
    UInt32 count = (UInt32)fmin(fmin(*frames, stage_frames), queue->written - queue->read);
    UInt32 position = (UInt32)fmod(queue->read, queue->ring_capacity);
    UInt32 first = queue->ring_capacity - position < count ? queue->ring_capacity - position : count;
    queue_stage_slice(queue->conversion, 0, count, data);
    for (UInt32 channel = 0; channel < data->mNumberBuffers; ++channel) {
        const Float32 *source = queue->ring + (size_t)channel * queue->ring_capacity;
        Float32 *target = data->mBuffers[channel].mData;
        memcpy(target, source + position, first * sizeof(*target));
        memcpy(target + first, source, (count - first) * sizeof(*target));
    }
    queue->read += count;
    os_unfair_lock_unlock(&queue->ring_lock);
    *frames = count;
    return count != 0 || queue->converter_ends ? noErr : converter_dry;
}

static AudioTimeStamp capture_time(AudioQueueRef queue) {
    os_unfair_lock_lock(&queue->ring_lock);
    AudioTimeStamp time = {
        .mSampleTime = queue->read,
        .mHostTime =
            queue->anchor_host + queue_host_duration((queue->read - queue->anchor) / queue->format.mSampleRate),
        .mRateScalar = 1,
        .mFlags = kAudioTimeStampSampleHostTimeValid | kAudioTimeStampRateScalarValid,
    };
    os_unfair_lock_unlock(&queue->ring_lock);
    return time;
}

void queue_encode(AudioQueueRef queue, bool ends) {
    queue->converter_ends = ends;
    bool describes = queue->format.mBytesPerPacket == 0;
    while (queue->entries != nullptr) {
        queue_entry *entry = queue->entries;
        AudioQueueBufferRef buffer = entry->buffer;
        UInt32 remaining = buffer->mAudioDataBytesCapacity - buffer->mAudioDataByteSize;
        UInt32 packets = remaining / queue->packet_size;
        if (describes) {
            if (buffer->mPacketDescriptionCapacity != 0 &&
                packets > buffer->mPacketDescriptionCapacity - entry->packet_count) {
                packets = buffer->mPacketDescriptionCapacity - entry->packet_count;
            }
            packets = packets < 64 ? packets : 64;
            if (entry->packet_count + packets > entry->packet_capacity) {
                entry->packet_capacity = 2 * entry->packet_capacity + packets;
                entry->packets = reallocf(entry->packets, entry->packet_capacity * sizeof(*entry->packets));
            }
        }
        if (packets == 0) {
            entry_finish(queue);
            continue;
        }
        if (entry->packet_count == 0) {
            entry->time = capture_time(queue);
        }
        UInt32 requested = packets;
        AudioBufferList data = {
            .mNumberBuffers = 1,
            .mBuffers = {{
                .mNumberChannels = queue->format.mChannelsPerFrame,
                .mDataByteSize = remaining,
                .mData = (uint8_t *)buffer->mAudioData + buffer->mAudioDataByteSize,
            }},
        };
        AudioStreamPacketDescription *descriptions = describes ? entry->packets + entry->packet_count : nullptr;
        OSStatus status =
            AudioConverterFillComplexBuffer(queue->converter, supply_samples, queue, &packets, &data, descriptions);
        if (packets != 0) {
            for (UInt32 index = 0; describes && index < packets; ++index) {
                descriptions[index].mStartOffset += buffer->mAudioDataByteSize;
            }
            buffer->mAudioDataByteSize += data.mBuffers[0].mDataByteSize;
            entry->packet_count += packets;
        }
        if (status != noErr && status != converter_dry) {
            converter_failed(queue, status);
            break;
        }
        if (packets < requested) {
            break;
        }
    }
    if (ends) {
        if (queue->entries != nullptr && queue->entries->packet_count != 0) {
            entry_finish(queue);
        }
        AudioConverterReset(queue->converter);
        queue->converter_ends = false;
    }
}
