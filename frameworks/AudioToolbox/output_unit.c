#include "audio_aggregate.h"
#include "swipterm.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// The output units of macOS, and those of iOS in place of the host's, on the audio devices of the container.

// These exist on macOS as well, whose headers leave them out.
enum { kAudioUnitSubType_RemoteIO = 'rioc', kAUVoiceIOProperty_DuckNonVoiceAudio = 2102 };

enum { bus_output, bus_input, bus_count };

typedef struct callback_entry {
    struct callback_entry *next;
    AudioUnitPropertyID property;
    void *proc;
    void *context;
} callback_entry;

typedef struct {
    AudioStreamBasicDescription format;
    AudioChannelLayout *layout;
    UInt32 layout_size;
    SInt32 *channel_map;
    UInt32 channel_map_size;
    bool enabled;
    bool allocates_buffer;
    AudioConverterRef converter;
    // What the client renders into, or what was captured and it has not rendered yet, in its format.
    AudioBufferList *buffers;
    UInt32 capacity;
    UInt32 filled;
    Float64 sample_time;
} unit_bus;

typedef struct {
    AudioComponentPlugInInterface interface;
    AudioUnit instance;
    AudioComponentDescription description;
    pthread_mutex_t control;
    AudioObjectID chosen_device;
    // The device in use. RemoteIO and voice processing units make one of the default devices.
    AudioObjectID device;
    bool owns_device;
    AudioDeviceIOProcID proc;
    AudioStreamBasicDescription device_formats[bus_count];
    unit_bus buses[bus_count];
    // Holds what the client renders without buffers of its own.
    unit_bus lent;
    UInt32 maximum_frames;
    bool initialized;
    atomic_bool running;
    bool keeps_timestamps;
    atomic_bool muted;
    UInt32 voice_settings[5];
    Float64 device_origin;
    _Atomic Float32 volume;
    CFTypeRef preset;

    os_unfair_lock callbacks;
    AURenderCallbackStruct render;
    AudioUnitConnection connection;
    AURenderCallbackStruct input;
    callback_entry *notifications;
    callback_entry *listeners;

    // Of the cycle that executes.
    pthread_t cycle_thread;
    AudioTimeStamp cycle_time;
    const AudioBufferList *cycle_input;
    UInt32 cycle_input_offset;
    OSStatus render_error;
    Float64 last_sample_time;
} output_unit;

static bool is_hal(const output_unit *unit) {
    return unit->description.componentSubType == kAudioUnitSubType_HALOutput;
}

static bool is_voice(const output_unit *unit) {
    return unit->description.componentSubType == kAudioUnitSubType_VoiceProcessingIO;
}

static UInt32 *voice_setting(output_unit *unit, AudioUnitPropertyID property) {
    return &unit->voice_settings[property - kAUVoiceIOProperty_BypassVoiceProcessing];
}

static bool makes_device(const output_unit *unit) {
    return is_voice(unit) || unit->description.componentSubType == kAudioUnitSubType_RemoteIO;
}

// MARK: - Buffers

static UInt32 buffer_count(const AudioStreamBasicDescription *format) {
    return format->mFormatFlags & kAudioFormatFlagIsNonInterleaved ? format->mChannelsPerFrame : 1;
}

static size_t list_size(UInt32 buffers) {
    return offsetof(AudioBufferList, mBuffers) + buffers * sizeof(AudioBuffer);
}

static void buffers_free(unit_bus *bus) {
    if (bus->buffers != nullptr) {
        for (UInt32 index = 0; index < bus->buffers->mNumberBuffers; ++index) {
            free(bus->buffers->mBuffers[index].mData);
        }
        free(bus->buffers);
    }
    bus->buffers = nullptr;
    bus->capacity = 0;
    bus->filled = 0;
}

static void buffers_reserve(unit_bus *bus, UInt32 frames) {
    if (frames <= bus->capacity) {
        return;
    }
    UInt32 count = buffer_count(&bus->format);
    if (bus->buffers == nullptr) {
        bus->buffers = calloc(1, list_size(count));
        bus->buffers->mNumberBuffers = count;
    }
    for (UInt32 index = 0; index < count; ++index) {
        AudioBuffer *buffer = &bus->buffers->mBuffers[index];
        buffer->mNumberChannels = bus->format.mChannelsPerFrame / count;
        buffer->mData = reallocf(buffer->mData, frames * bus->format.mBytesPerFrame);
    }
    bus->capacity = frames;
}

// Refers to `frames` of the buffers of a bus from `offset` on.
static void buffers_slice(const unit_bus *bus, UInt32 offset, UInt32 frames, AudioBufferList *slice) {
    slice->mNumberBuffers = bus->buffers->mNumberBuffers;
    for (UInt32 index = 0; index < slice->mNumberBuffers; ++index) {
        const AudioBuffer *buffer = &bus->buffers->mBuffers[index];
        slice->mBuffers[index] = (AudioBuffer){
            .mNumberChannels = buffer->mNumberChannels,
            .mDataByteSize = frames * bus->format.mBytesPerFrame,
            .mData = (uint8_t *)buffer->mData + offset * bus->format.mBytesPerFrame,
        };
    }
}

static void buffers_silence(AudioBufferList *buffers) {
    for (UInt32 index = 0; index < buffers->mNumberBuffers; ++index) {
        if (buffers->mBuffers[index].mData != nullptr) {
            memset(buffers->mBuffers[index].mData, 0, buffers->mBuffers[index].mDataByteSize);
        }
    }
}

// MARK: - Callbacks

static void notify_property(output_unit *unit, AudioUnitPropertyID property, AudioUnitScope scope,
                            AudioUnitElement element) {
    callback_entry matching[32];
    size_t count = 0;
    os_unfair_lock_lock(&unit->callbacks);
    for (callback_entry *entry = unit->listeners; entry != nullptr && count < 32; entry = entry->next) {
        if (entry->property == property) {
            matching[count++] = *entry;
        }
    }
    os_unfair_lock_unlock(&unit->callbacks);
    for (size_t index = 0; index < count; ++index) {
        ((AudioUnitPropertyListenerProc)matching[index].proc)(matching[index].context, unit->instance, property, scope,
                                                              element);
    }
}

static void notify_render(output_unit *unit, AudioUnitRenderActionFlags flags, const AudioTimeStamp *time,
                          UInt32 frames, AudioBufferList *buffers) {
    callback_entry entries[32];
    size_t count = 0;
    os_unfair_lock_lock(&unit->callbacks);
    for (callback_entry *entry = unit->notifications; entry != nullptr && count < 32; entry = entry->next) {
        entries[count++] = *entry;
    }
    os_unfair_lock_unlock(&unit->callbacks);
    for (size_t index = 0; index < count; ++index) {
        ((AURenderCallback)entries[index].proc)(entries[index].context, &flags, time, bus_output, frames, buffers);
    }
}

static void callback_add(output_unit *unit, callback_entry **list, callback_entry entry) {
    callback_entry *copy = malloc(sizeof(*copy));
    *copy = entry;
    copy->next = nullptr;
    os_unfair_lock_lock(&unit->callbacks);
    while (*list != nullptr) {
        list = &(*list)->next;
    }
    *list = copy;
    os_unfair_lock_unlock(&unit->callbacks);
}

static void callback_remove(output_unit *unit, callback_entry **list, callback_entry wanted, bool any_context) {
    callback_entry *removed = nullptr;
    os_unfair_lock_lock(&unit->callbacks);
    for (; *list != nullptr; list = &(*list)->next) {
        if ((*list)->property == wanted.property && (*list)->proc == wanted.proc &&
            (any_context || (*list)->context == wanted.context)) {
            removed = *list;
            *list = removed->next;
            break;
        }
    }
    os_unfair_lock_unlock(&unit->callbacks);
    free(removed);
}

// MARK: - Cycles

// Has the client render up to `frames` in its format.
static OSStatus supply_output(AudioConverterRef converter, UInt32 *frames, AudioBufferList *data,
                              AudioStreamPacketDescription **descriptions, void *context) {
    (void)converter;
    (void)descriptions;
    output_unit *unit = context;
    unit_bus *bus = &unit->buses[bus_output];
    if (*frames > unit->maximum_frames) {
        *frames = unit->maximum_frames;
    }
    buffers_reserve(bus, *frames);
    buffers_slice(bus, 0, *frames, data);
    AudioTimeStamp time = unit->cycle_time;
    time.mSampleTime = bus->sample_time + (unit->keeps_timestamps ? unit->device_origin : 0);
    unit->last_sample_time = time.mSampleTime;
    bus->sample_time += *frames;

    os_unfair_lock_lock(&unit->callbacks);
    AURenderCallbackStruct render = unit->render;
    AudioUnitConnection connection = unit->connection;
    os_unfair_lock_unlock(&unit->callbacks);
    AudioUnitRenderActionFlags flags = 0;
    OSStatus status = noErr;
    notify_render(unit, kAudioUnitRenderAction_PreRender, &time, *frames, data);
    if (render.inputProc != nullptr) {
        status = render.inputProc(render.inputProcRefCon, &flags, &time, bus_output, *frames, data);
    } else if (connection.sourceAudioUnit != nullptr) {
        status =
            AudioUnitRender(connection.sourceAudioUnit, &flags, &time, connection.sourceOutputNumber, *frames, data);
    } else {
        flags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    if (status != noErr) {
        unit->render_error = status;
    }
    if (status != noErr || flags & kAudioUnitRenderAction_OutputIsSilence) {
        buffers_silence(data);
    }
    notify_render(unit,
                  kAudioUnitRenderAction_PostRender | (status != noErr ? kAudioUnitRenderAction_PostRenderError : 0),
                  &time, *frames, data);
    return noErr;
}

static OSStatus supply_input(AudioConverterRef converter, UInt32 *frames, AudioBufferList *data,
                             AudioStreamPacketDescription **descriptions, void *context) {
    (void)converter;
    (void)descriptions;
    output_unit *unit = context;
    const AudioBuffer *source = &unit->cycle_input->mBuffers[0];
    UInt32 frame_size = unit->device_formats[bus_input].mBytesPerFrame;
    UInt32 available = source->mDataByteSize / frame_size - unit->cycle_input_offset;
    if (*frames > available) {
        *frames = available;
    }
    data->mBuffers[0] = (AudioBuffer){
        .mNumberChannels = source->mNumberChannels,
        .mDataByteSize = *frames * frame_size,
        .mData = (uint8_t *)source->mData + unit->cycle_input_offset * frame_size,
    };
    unit->cycle_input_offset += *frames;
    // Any error stands for the end of what there is at this time.
    return *frames != 0 ? noErr : kAudioUnitErr_NoConnection;
}

static void capture_input(output_unit *unit, const AudioTimeStamp *device_time) {
    unit_bus *bus = &unit->buses[bus_input];
    UInt32 captured = unit->cycle_input->mBuffers[0].mDataByteSize / unit->device_formats[bus_input].mBytesPerFrame;
    UInt32 space = (UInt32)(captured * bus->format.mSampleRate / unit->device_formats[bus_input].mSampleRate) + 32;
    // A client that does not render loses what is older than the previous cycle.
    if (bus->filled > 2 * space) {
        UInt32 dropped = bus->filled - space;
        for (UInt32 index = 0; index < bus->buffers->mNumberBuffers; ++index) {
            uint8_t *data = bus->buffers->mBuffers[index].mData;
            memmove(data, data + dropped * bus->format.mBytesPerFrame, space * bus->format.mBytesPerFrame);
        }
        bus->filled = space;
    }
    buffers_reserve(bus, bus->filled + space);
    AudioBufferList *slice = alloca(list_size(bus->buffers->mNumberBuffers));
    buffers_slice(bus, bus->filled, space, slice);
    unit->cycle_input_offset = 0;
    UInt32 frames = space;
    AudioConverterFillComplexBuffer(bus->converter, supply_input, unit, &frames, slice, nullptr);
    if (frames == 0) {
        return;
    }
    if (atomic_load(&unit->muted)) {
        buffers_silence(slice);
    }
    bus->filled += frames;
    AudioTimeStamp time = *device_time;
    time.mSampleTime = bus->sample_time + (unit->keeps_timestamps ? unit->device_origin : 0);
    bus->sample_time += frames;
    os_unfair_lock_lock(&unit->callbacks);
    AURenderCallbackStruct input = unit->input;
    os_unfair_lock_unlock(&unit->callbacks);
    if (input.inputProc != nullptr) {
        AudioUnitRenderActionFlags flags = 0;
        input.inputProc(input.inputProcRefCon, &flags, &time, bus_input, frames, nullptr);
    }
}

static OSStatus unit_cycle(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                           const AudioTimeStamp *input_time, AudioBufferList *output, const AudioTimeStamp *output_time,
                           void *context) {
    (void)device;
    (void)now;
    output_unit *unit = context;
    unit->cycle_thread = pthread_self();
    if (unit->device_origin < 0) {
        unit->device_origin = output->mNumberBuffers != 0 ? output_time->mSampleTime : input_time->mSampleTime;
    }
    if (unit->buses[bus_input].enabled && input->mNumberBuffers != 0 && input->mBuffers[0].mData != nullptr) {
        unit->cycle_input = input;
        capture_input(unit, input_time);
    }
    if (unit->buses[bus_output].enabled && output->mNumberBuffers != 0 && output->mBuffers[0].mData != nullptr) {
        unit->cycle_time = *output_time;
        AudioBufferList list = *output;
        UInt32 frames = output->mBuffers[0].mDataByteSize / unit->device_formats[bus_output].mBytesPerFrame;
        OSStatus status = AudioConverterFillComplexBuffer(unit->buses[bus_output].converter, supply_output, unit,
                                                          &frames, &list, nullptr);
        Float32 volume = atomic_load(&unit->volume);
        if (status != noErr) {
            unit->render_error = status;
        } else if (volume != 1) {
            Float32 *samples = output->mBuffers[0].mData;
            for (size_t index = 0; index < output->mBuffers[0].mDataByteSize / sizeof(*samples); ++index) {
                samples[index] *= volume;
            }
        }
    }
    unit->cycle_thread = nullptr;
    return noErr;
}

// MARK: - Devices

static AudioObjectID default_device(AudioObjectPropertySelector selector) {
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device);
    return device;
}

// The device that a unit uses as long as it does not make one.
static AudioObjectID current_device(const output_unit *unit, unsigned bus) {
    if (unit->chosen_device != kAudioObjectUnknown) {
        return unit->chosen_device;
    }
    if (bus == bus_input && makes_device(unit)) {
        return default_device(kAudioHardwarePropertyDefaultInputDevice);
    }
    return default_device(unit->description.componentSubType == kAudioUnitSubType_SystemOutput
                              ? kAudioHardwarePropertyDefaultSystemOutputDevice
                              : kAudioHardwarePropertyDefaultOutputDevice);
}

static AudioStreamBasicDescription device_format(AudioObjectID device, unsigned bus) {
    AudioStreamBasicDescription format = {};
    UInt32 size = sizeof(format);
    AudioObjectPropertyAddress address = {
        kAudioDevicePropertyStreamFormat,
        bus == bus_input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, &format);
    return format;
}

static AudioObjectID make_device(output_unit *unit) {
    static atomic_uint serial;
    CFStringRef uid = CFStringCreateWithFormat(nullptr, nullptr, CFSTR("CADefaultDeviceAggregate-%d-%u"), getpid(),
                                               atomic_fetch_add(&serial, 1));
    CFMutableArrayRef parts = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (unsigned bus = 0; bus < bus_count; ++bus) {
        CFStringRef part = nullptr;
        UInt32 size = sizeof(part);
        AudioObjectPropertyAddress address = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                                              kAudioObjectPropertyElementMain};
        // The canceller takes what plays in any case.
        if ((unit->buses[bus].enabled || is_voice(unit)) &&
            AudioObjectGetPropertyData(current_device(unit, bus), &address, 0, nullptr, &size, &part) == noErr) {
            CFDictionaryRef entry =
                CFDictionaryCreate(nullptr, (const void *[]){CFSTR(kAudioSubDeviceUIDKey)}, (const void *[]){part}, 1,
                                   &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            CFArrayAppendValue(parts, entry);
            CFRelease(entry);
            CFRelease(part);
        }
    }
    int32_t voice = !is_voice(unit) || *voice_setting(unit, kAUVoiceIOProperty_BypassVoiceProcessing)
                        ? voice_processing_none
                    : *voice_setting(unit, kAUVoiceIOProperty_VoiceProcessingEnableAGC) ? voice_processing_gain_control
                                                                                        : voice_processing_plain;
    CFNumberRef voice_number = CFNumberCreate(nullptr, kCFNumberSInt32Type, &voice);
    const void *keys[] = {
        CFSTR(kAudioAggregateDeviceUIDKey),
        CFSTR(kAudioAggregateDeviceSubDeviceListKey),
        CFSTR(kAudioAggregateDeviceIsPrivateKey),
        UNLISTED_KEY,
        VOICE_PROCESSING_KEY,
    };
    const void *values[] = {uid, parts, kCFBooleanTrue, kCFBooleanTrue, voice_number};
    CFDictionaryRef composition = CFDictionaryCreate(nullptr, keys, values, sizeof(keys) / sizeof(*keys),
                                                     &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    AudioObjectID device = kAudioObjectUnknown;
    AudioHardwareCreateAggregateDevice(composition, &device);
    CFRelease(composition);
    CFRelease(voice_number);
    CFRelease(parts);
    CFRelease(uid);
    return device;
}

static OSStatus device_changed(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress *addresses,
                               void *context);

static const AudioObjectPropertyAddress observed[] = {
    {kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
    {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
    {kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
};

static OSStatus attach_bus(output_unit *unit, unsigned index) {
    unit_bus *bus = &unit->buses[index];
    if (!bus->enabled) {
        return noErr;
    }
    const AudioStreamBasicDescription *device = &unit->device_formats[index];
    if (device->mChannelsPerFrame == 0) {
        return kAudioUnitErr_FailedInitialization;
    }
    bool input = index == bus_input;
    const AudioStreamBasicDescription *source = input ? device : &bus->format;
    const AudioStreamBasicDescription *target = input ? &bus->format : device;
    OSStatus status = AudioConverterNew(source, target, &bus->converter);
    if (status != noErr) {
        return status;
    }
    if (source->mSampleRate != target->mSampleRate) {
        UInt32 method = kConverterPrimeMethod_None;
        AudioConverterSetProperty(bus->converter, kAudioConverterPrimeMethod, sizeof(method), &method);
    }
    UInt32 channels = target->mChannelsPerFrame;
    if (bus->channel_map != nullptr && bus->channel_map_size == channels * sizeof(SInt32)) {
        status = AudioConverterSetProperty(bus->converter, kAudioConverterChannelMap, bus->channel_map_size,
                                           bus->channel_map);
    } else if (source->mChannelsPerFrame == 1 && channels > 1) {
        SInt32 *map = calloc(channels, sizeof(*map));
        status = AudioConverterSetProperty(bus->converter, kAudioConverterChannelMap, channels * sizeof(*map), map);
        free(map);
    }
    bus->sample_time = 0;
    return status;
}

static void detach(output_unit *unit) {
    if (unit->device == kAudioObjectUnknown) {
        return;
    }
    for (size_t index = 0; index < sizeof(observed) / sizeof(*observed); ++index) {
        AudioObjectRemovePropertyListener(unit->device, &observed[index], device_changed, unit);
    }
    if (unit->proc != nullptr) {
        AudioDeviceDestroyIOProcID(unit->device, unit->proc);
        unit->proc = nullptr;
    }
    for (unsigned index = 0; index < bus_count; ++index) {
        unit_bus *bus = &unit->buses[index];
        if (bus->converter != nullptr) {
            AudioConverterDispose(bus->converter);
            bus->converter = nullptr;
        }
        buffers_free(bus);
    }
    buffers_free(&unit->lent);
    if (unit->owns_device) {
        AudioHardwareDestroyAggregateDevice(unit->device);
        unit->owns_device = false;
    }
    unit->device = kAudioObjectUnknown;
}

static OSStatus attach(output_unit *unit) {
    unit->owns_device = makes_device(unit);
    unit->device = unit->owns_device ? make_device(unit) : current_device(unit, bus_output);
    if (unit->device == kAudioObjectUnknown) {
        return kAudioUnitErr_FailedInitialization;
    }
    unit->device_origin = -1;
    OSStatus status = noErr;
    for (unsigned index = 0; index < bus_count && status == noErr; ++index) {
        unit->device_formats[index] = device_format(unit->device, index);
        status = attach_bus(unit, index);
    }
    if (status == noErr) {
        status = AudioDeviceCreateIOProcID(unit->device, unit_cycle, unit, &unit->proc);
    }
    for (size_t index = 0; index < sizeof(observed) / sizeof(*observed); ++index) {
        AudioObjectAddPropertyListener(unit->device, &observed[index], device_changed, unit);
    }
    if (status != noErr) {
        detach(unit);
    }
    return status;
}

// Applies a change that the device in use or its conversions depend on.
static OSStatus reattach(output_unit *unit) {
    if (!unit->initialized) {
        return noErr;
    }
    detach(unit);
    OSStatus status = attach(unit);
    if (status != noErr) {
        unit->initialized = false;
    } else if (atomic_load(&unit->running)) {
        status = AudioDeviceStart(unit->device, unit->proc);
    }
    if (status != noErr && atomic_exchange(&unit->running, false)) {
        notify_property(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    }
    return status;
}

static OSStatus device_changed(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress *addresses,
                               void *context) {
    (void)count;
    output_unit *unit = context;
    switch (addresses[0].mSelector) {
    case kAudioDevicePropertyDeviceIsRunning: {
        UInt32 running = true;
        UInt32 size = sizeof(running);
        AudioObjectGetPropertyData(object, &addresses[0], 0, nullptr, &size, &running);
        if (!running && atomic_exchange(&unit->running, false)) {
            notify_property(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
        }
        break;
    }
    case kAudioDevicePropertyNominalSampleRate:
        // detach() waits for this listener.
        if (pthread_mutex_trylock(&unit->control) == 0) {
            bool stale = false;
            for (unsigned index = 0; index < bus_count; ++index) {
                stale |= unit->buses[index].enabled &&
                         device_format(unit->device, index).mSampleRate != unit->device_formats[index].mSampleRate;
            }
            if (stale) {
                reattach(unit);
            }
            pthread_mutex_unlock(&unit->control);
        }
        notify_property(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, bus_output);
        notify_property(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, bus_input);
        break;
    default:
        notify_property(unit, addresses[0].mSelector, kAudioUnitScope_Global, 0);
        break;
    }
    return noErr;
}

// MARK: - Properties

static bool is_device_property(AudioUnitPropertyID property) {
    return property >> 24 >= ' ';
}

static AudioObjectPropertyAddress device_address(AudioUnitPropertyID property, AudioUnitScope scope) {
    return (AudioObjectPropertyAddress){
        property,
        scope == kAudioUnitScope_Input    ? kAudioObjectPropertyScopeInput
        : scope == kAudioUnitScope_Output ? kAudioObjectPropertyScopeOutput
                                          : kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
}

static AudioObjectID property_device(const output_unit *unit, AudioUnitScope scope) {
    if (unit->device != kAudioObjectUnknown) {
        return unit->device;
    }
    return current_device(unit, scope == kAudioUnitScope_Input ? bus_input : bus_output);
}

typedef struct {
    UInt32 size;
    bool writable;
    // Released after use if the caller does not take it.
    CFTypeRef object;
    const void *external;
    _Alignas(16) uint8_t data[256];
} property_reply;

static OSStatus reply_with(property_reply *reply, const void *data, UInt32 size, bool writable) {
    memcpy(reply->data, data, size);
    reply->size = size;
    reply->writable = writable;
    return noErr;
}

static OSStatus reply_number(property_reply *reply, UInt32 value, bool writable) {
    return reply_with(reply, &value, sizeof(value), writable);
}

static OSStatus reply_time(property_reply *reply, Float64 seconds) {
    return reply_with(reply, &seconds, sizeof(seconds), false);
}

static CFDictionaryRef copy_class_info(const output_unit *unit) {
    CFMutableDictionaryRef info =
        CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    const struct {
        const char *key;
        UInt32 value;
    } numbers[] = {
        {kAUPresetVersionKey, 0},
        {kAUPresetTypeKey, unit->description.componentType},
        {kAUPresetSubtypeKey, unit->description.componentSubType},
        {kAUPresetManufacturerKey, unit->description.componentManufacturer},
    };

    for (size_t index = 0; index < sizeof(numbers) / sizeof(*numbers); ++index) {
        CFStringRef key = CFStringCreateWithCString(nullptr, numbers[index].key, kCFStringEncodingUTF8);
        CFNumberRef value = CFNumberCreate(nullptr, kCFNumberSInt32Type, &numbers[index].value);
        CFDictionarySetValue(info, key, value);
        CFRelease(value);
        CFRelease(key);
    }
    CFDictionarySetValue(info, CFSTR(kAUPresetNameKey), CFSTR("Untitled"));
    return info;
}

static unit_bus *client_bus(output_unit *unit, AudioUnitScope scope, AudioUnitElement element) {
    bool client = scope == kAudioUnitScope_Global || (scope == kAudioUnitScope_Input && element == bus_output) ||
                  (scope == kAudioUnitScope_Output && element == bus_input);
    return client && element < bus_count ? &unit->buses[element] : nullptr;
}

static UInt32 latency_frames(const output_unit *unit, AudioObjectPropertyScope scope) {
    static const AudioObjectPropertySelector selectors[] = {
        kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyBufferFrameSize};
    UInt32 total = 0;
    for (size_t index = 0; index < sizeof(selectors) / sizeof(*selectors); ++index) {
        UInt32 frames = 0;
        UInt32 size = sizeof(frames);
        AudioObjectPropertyAddress address = {selectors[index], scope, kAudioObjectPropertyElementMain};
        AudioObjectGetPropertyData(property_device(unit, kAudioUnitScope_Output), &address, 0, nullptr, &size, &frames);
        total += frames;
    }
    return total;
}

static OSStatus property_read(output_unit *unit, AudioUnitPropertyID property, AudioUnitScope scope,
                              AudioUnitElement element, property_reply *reply) {
    bool per_element = scope == kAudioUnitScope_Input || scope == kAudioUnitScope_Output;
    if (per_element && element >= bus_count) {
        return kAudioUnitErr_InvalidElement;
    }
    switch (property) {
    case kAudioUnitProperty_ClassInfo:
        reply->object = unit->preset != nullptr ? CFRetain(unit->preset) : copy_class_info(unit);
        return reply_with(reply, &reply->object, sizeof(reply->object), true);
    case kAudioUnitProperty_PresentPreset: {
        AUPreset preset = {-1, CFRetain(CFSTR("Untitled"))};
        reply->object = preset.presetName;
        return reply_with(reply, &preset, sizeof(preset), true);
    }
    case kAudioUnitProperty_MakeConnection:
        return reply_with(reply, &unit->connection, sizeof(unit->connection), true);
    case kAudioUnitProperty_SetRenderCallback:
        return reply_with(reply, &unit->render, sizeof(unit->render), true);
    case kAudioOutputUnitProperty_SetInputCallback:
        return reply_with(reply, &unit->input, sizeof(unit->input), true);
    case kAudioUnitProperty_SampleRate:
    case kAudioUnitProperty_StreamFormat: {
        const unit_bus *bus = client_bus(unit, scope, element);
        if (bus == nullptr && !per_element) {
            return kAudioUnitErr_InvalidScope;
        }
        AudioStreamBasicDescription format = bus != nullptr ? bus->format
                                             : unit->device != kAudioObjectUnknown && !unit->owns_device
                                                 ? unit->device_formats[element]
                                                 : device_format(current_device(unit, element), element);
        return property == kAudioUnitProperty_StreamFormat
                   ? reply_with(reply, &format, sizeof(format), bus != nullptr)
                   : reply_with(reply, &format.mSampleRate, sizeof(format.mSampleRate), bus != nullptr);
    }
    case kAudioUnitProperty_AudioChannelLayout: {
        const unit_bus *bus = client_bus(unit, scope, element);
        if (bus != nullptr && bus->layout != nullptr) {
            reply->external = bus->layout;
            reply->size = bus->layout_size;
            reply->writable = true;
            return noErr;
        }
        UInt32 channels = bus != nullptr ? bus->format.mChannelsPerFrame
                                         : device_format(current_device(unit, element), element).mChannelsPerFrame;
        AudioChannelLayout layout = {
            .mChannelLayoutTag = channels == 1   ? kAudioChannelLayoutTag_Mono
                                 : channels == 2 ? kAudioChannelLayoutTag_Stereo
                                                 : kAudioChannelLayoutTag_DiscreteInOrder | channels,
        };
        return reply_with(reply, &layout, offsetof(AudioChannelLayout, mChannelDescriptions), bus != nullptr);
    }
    case kAudioUnitProperty_SupportedChannelLayoutTags:
        return reply_with(reply, &(AudioChannelLayoutTag[]){kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_Mono},
                          2 * sizeof(AudioChannelLayoutTag), false);
    case kAudioUnitProperty_SupportedNumChannels:
        return reply_with(reply, &(AUChannelInfo){-1, -2}, sizeof(AUChannelInfo), false);
    case kAudioUnitProperty_ElementCount:
        return reply_number(reply, per_element ? bus_count : scope == kAudioUnitScope_Global, false);
    case kAudioUnitProperty_ElementName:
        if (!per_element) {
            return kAudioUnitErr_InvalidScope;
        }
        reply->object = CFRetain(element == bus_input ? CFSTR("Input") : CFSTR("Output"));
        return reply_with(reply, &reply->object, sizeof(reply->object), false);
    case kAudioUnitProperty_Latency:
        return reply_time(reply, latency_frames(unit, kAudioObjectPropertyScopeOutput) / 48000.0);
    case kAudioUnitProperty_PresentationLatency:
        return reply_time(reply, 0);
    case kAudioUnitProperty_TailTime:
        return reply_time(reply, 0);
    case kAudioUnitProperty_CPULoad:
        return reply_with(reply, &(Float32){0}, sizeof(Float32), true);
    case kAudioUnitProperty_MaximumFramesPerSlice:
        return reply_number(reply, unit->maximum_frames, true);
    case kAudioUnitProperty_LastRenderError:
        reply_number(reply, (UInt32)unit->render_error, false);
        return noErr;
    case kAudioUnitProperty_LastRenderSampleTime:
        return reply_time(reply, unit->last_sample_time);
    case kAudioUnitProperty_ShouldAllocateBuffer: {
        const unit_bus *bus = client_bus(unit, scope, element);
        return bus != nullptr ? reply_number(reply, bus->allocates_buffer, true) : kAudioUnitErr_InvalidScope;
    }
    case kAudioUnitProperty_ParameterList:
        return scope == kAudioUnitScope_Global ? reply_number(reply, kHALOutputParam_Volume, false)
                                               : reply_with(reply, nullptr, 0, false);
    case kAudioUnitProperty_ParameterInfo: {
        if (element != kHALOutputParam_Volume) {
            return kAudioUnitErr_InvalidParameter;
        }
        AudioUnitParameterInfo info = {
            .name = "Volume",
            .cfNameString = CFSTR("Volume"),
            .unit = kAudioUnitParameterUnit_LinearGain,
            .minValue = 0,
            .maxValue = 1,
            .defaultValue = 1,
            .flags = kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable |
                     kAudioUnitParameterFlag_HasCFNameString,
        };
        return reply_with(reply, &info, sizeof(info), false);
    }
    case kAudioUnitProperty_HostCallbacks:
        return reply_with(reply, &(HostCallbackInfo){}, sizeof(HostCallbackInfo), true);
    case kAudioOutputUnitProperty_IsRunning:
        return reply_number(reply, atomic_load(&unit->running), false);
    case kAudioOutputUnitProperty_CurrentDevice:
        return reply_number(reply, current_device(unit, element == bus_input ? bus_input : bus_output), true);
    case kAudioOutputUnitProperty_EnableIO:
        return element < bus_count
                   ? reply_number(reply, unit->buses[element].enabled, is_hal(unit) || makes_device(unit))
                   : kAudioUnitErr_InvalidElement;
    case kAudioOutputUnitProperty_HasIO:
        return element < bus_count
                   ? reply_number(reply, device_format(current_device(unit, element), element).mChannelsPerFrame != 0,
                                  false)
                   : kAudioUnitErr_InvalidElement;
    case kAudioOutputUnitProperty_StartTimestampsAtZero:
        return reply_number(reply, !unit->keeps_timestamps, true);
    case kAudioOutputUnitProperty_StartTime:
        return reply_with(reply, &(AudioOutputUnitStartAtTimeParams){}, sizeof(AudioOutputUnitStartAtTimeParams), true);
    case kAudioOutputUnitProperty_ChannelMap: {
        if (element >= bus_count) {
            return kAudioUnitErr_InvalidElement;
        }
        const unit_bus *bus = &unit->buses[element];
        if (bus->channel_map != nullptr) {
            reply->external = bus->channel_map;
            reply->size = bus->channel_map_size;
            reply->writable = true;
            return noErr;
        }
        AudioStreamBasicDescription format = device_format(current_device(unit, element), element);
        const AudioStreamBasicDescription *source = element == bus_input ? &format : &bus->format;
        const AudioStreamBasicDescription *target = element == bus_input ? &bus->format : &format;
        SInt32 map[64];
        UInt32 channels = target->mChannelsPerFrame < 64 ? target->mChannelsPerFrame : 64;
        for (UInt32 channel = 0; channel < channels; ++channel) {
            map[channel] = channel < source->mChannelsPerFrame ? (SInt32)channel
                           : source->mChannelsPerFrame == 1    ? 0
                                                               : -1;
        }
        return reply_with(reply, map, channels * sizeof(*map), true);
    }
    case kAUVoiceIOProperty_BypassVoiceProcessing:
    case kAUVoiceIOProperty_VoiceProcessingEnableAGC:
    case kAUVoiceIOProperty_DuckNonVoiceAudio:
    case kAUVoiceIOProperty_VoiceProcessingQuality:
        return is_voice(unit) ? reply_number(reply, *voice_setting(unit, property), true)
                              : kAudioUnitErr_InvalidProperty;
    case kAUVoiceIOProperty_MuteOutput:
        return is_voice(unit) ? reply_number(reply, atomic_load(&unit->muted), true) : kAudioUnitErr_InvalidProperty;
    default:
        return kAudioUnitErr_InvalidProperty;
    }
}

static OSStatus set_format(output_unit *unit, unit_bus *bus, const AudioStreamBasicDescription *format) {
    AudioConverterRef converter;
    AudioStreamBasicDescription native = {
        .mSampleRate = format->mSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    bool supported = format->mFormatID == kAudioFormatLinearPCM && format->mSampleRate > 0 &&
                     format->mChannelsPerFrame > 0 && format->mBytesPerFrame > 0 &&
                     AudioConverterNew(format, &native, &converter) == noErr;
    if (!supported) {
        return kAudioUnitErr_FormatNotSupported;
    }
    AudioConverterDispose(converter);
    bool changed = memcmp(&bus->format, format, sizeof(*format)) != 0;
    if (!changed) {
        return noErr;
    }
    bool attached = unit->initialized;
    if (attached) {
        detach(unit);
    }
    bus->format = *format;
    if (bus->layout != nullptr &&
        AudioChannelLayoutTag_GetNumberOfChannels(bus->layout->mChannelLayoutTag) != format->mChannelsPerFrame) {
        free(bus->layout);
        bus->layout = nullptr;
    }
    return attached ? reattach(unit) : noErr;
}

static OSStatus set_device(output_unit *unit, AudioObjectID device) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    if (device != kAudioObjectUnknown && !AudioObjectHasProperty(device, &address)) {
        return kAudioUnitErr_InvalidPropertyValue;
    }
    unit->chosen_device = device;
    return reattach(unit);
}

static void replace_bytes(void **stored, UInt32 *stored_size, const void *data, UInt32 size) {
    free(*stored);
    *stored = size != 0 ? malloc(size) : nullptr;
    *stored_size = size;
    if (size != 0) {
        memcpy(*stored, data, size);
    }
}

static OSStatus property_write(output_unit *unit, AudioUnitPropertyID property, AudioUnitScope scope,
                               AudioUnitElement element, const void *data, UInt32 size) {
    UInt32 number = size >= sizeof(number) ? *(const UInt32 *)data : 0;
    unit_bus *bus = client_bus(unit, scope, element);
    switch (property) {
    case kAudioUnitProperty_StreamFormat:
        if (size < sizeof(AudioStreamBasicDescription)) {
            return kAudioUnitErr_InvalidPropertyValue;
        }
        return set_format(unit, bus, data);
    case kAudioUnitProperty_SampleRate: {
        AudioStreamBasicDescription format = bus->format;
        format.mSampleRate = size >= sizeof(Float64) ? *(const Float64 *)data : 0;
        return set_format(unit, bus, &format);
    }
    case kAudioUnitProperty_AudioChannelLayout:
        replace_bytes((void **)&bus->layout, &bus->layout_size, data, size);
        return noErr;
    case kAudioUnitProperty_SetRenderCallback:
    case kAudioOutputUnitProperty_SetInputCallback: {
        AURenderCallbackStruct callback = {};
        if (data != nullptr) {
            if (size < sizeof(callback)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            callback = *(const AURenderCallbackStruct *)data;
        }
        os_unfair_lock_lock(&unit->callbacks);
        if (property == kAudioUnitProperty_SetRenderCallback) {
            unit->render = callback;
            unit->connection = (AudioUnitConnection){};
        } else {
            unit->input = callback;
        }
        os_unfair_lock_unlock(&unit->callbacks);
        return noErr;
    }
    case kAudioUnitProperty_MakeConnection: {
        AudioUnitConnection connection = {};
        if (data != nullptr && size >= sizeof(connection)) {
            connection = *(const AudioUnitConnection *)data;
        }
        if (connection.sourceAudioUnit != nullptr) {
            AudioStreamBasicDescription format;
            UInt32 format_size = sizeof(format);
            OSStatus status =
                AudioUnitGetProperty(connection.sourceAudioUnit, kAudioUnitProperty_StreamFormat,
                                     kAudioUnitScope_Output, connection.sourceOutputNumber, &format, &format_size);
            if (status == noErr) {
                status = set_format(unit, &unit->buses[bus_output], &format);
            }
            if (status != noErr) {
                return status;
            }
        }
        os_unfair_lock_lock(&unit->callbacks);
        unit->connection = connection;
        if (connection.sourceAudioUnit != nullptr) {
            unit->render = (AURenderCallbackStruct){};
        }
        os_unfair_lock_unlock(&unit->callbacks);
        return noErr;
    }
    case kAudioUnitProperty_ClassInfo: {
        CFTypeRef preset = size >= sizeof(preset) ? *(const CFTypeRef *)data : nullptr;
        if (preset == nullptr || CFGetTypeID(preset) != CFDictionaryGetTypeID()) {
            return kAudioUnitErr_InvalidPropertyValue;
        }
        CFTypeRef previous = unit->preset;
        unit->preset = CFRetain(preset);
        if (previous != nullptr) {
            CFRelease(previous);
        }
        return noErr;
    }
    case kAudioUnitProperty_MaximumFramesPerSlice:
        if (unit->initialized) {
            return kAudioUnitErr_Initialized;
        }
        if (number == 0) {
            return kAudioUnitErr_InvalidPropertyValue;
        }
        unit->maximum_frames = number;
        return noErr;
    case kAudioUnitProperty_ShouldAllocateBuffer:
        bus->allocates_buffer = number != 0;
        return noErr;
    case kAudioOutputUnitProperty_CurrentDevice:
        return size < sizeof(number) ? kAudioUnitErr_InvalidPropertyValue : set_device(unit, number);
    case kAudioOutputUnitProperty_EnableIO:
        if (unit->initialized) {
            return kAudioUnitErr_Initialized;
        }
        unit->buses[element].enabled = number != 0;
        return noErr;
    case kAudioOutputUnitProperty_StartTimestampsAtZero:
        unit->keeps_timestamps = number == 0;
        return noErr;
    case kAudioOutputUnitProperty_ChannelMap:
        replace_bytes((void **)&unit->buses[element].channel_map, &unit->buses[element].channel_map_size, data, size);
        return reattach(unit);
    case kAUVoiceIOProperty_BypassVoiceProcessing:
    case kAUVoiceIOProperty_VoiceProcessingEnableAGC: {
        UInt32 *setting = voice_setting(unit, property);
        bool changed = (*setting != 0) != (number != 0);
        *setting = number;
        return changed ? reattach(unit) : noErr;
    }
    case kAUVoiceIOProperty_DuckNonVoiceAudio:
    case kAUVoiceIOProperty_VoiceProcessingQuality:
        // Deprecated without a replacement.
        *voice_setting(unit, property) = number;
        return noErr;
    case kAUVoiceIOProperty_MuteOutput:
        atomic_store(&unit->muted, number != 0);
        return noErr;
    default:
        return noErr;
    }
}

// MARK: - Methods

static OSStatus unit_open(void *self, AudioComponentInstance instance) {
    ((output_unit *)self)->instance = instance;
    return noErr;
}

static OSStatus unit_close(void *self) {
    output_unit *unit = self;
    detach(unit);
    for (unsigned index = 0; index < bus_count; ++index) {
        free(unit->buses[index].layout);
        free(unit->buses[index].channel_map);
    }
    for (unsigned index = 0; index < 2; ++index) {
        for (callback_entry *entry = index ? unit->listeners : unit->notifications; entry != nullptr;) {
            callback_entry *next = entry->next;
            free(entry);
            entry = next;
        }
    }
    if (unit->preset != nullptr) {
        CFRelease(unit->preset);
    }
    pthread_mutex_destroy(&unit->control);
    free(unit);
    return noErr;
}

static OSStatus unit_initialize(void *self) {
    output_unit *unit = self;
    pthread_mutex_lock(&unit->control);
    OSStatus status = unit->initialized ? noErr : attach(unit);
    unit->initialized = status == noErr;
    pthread_mutex_unlock(&unit->control);
    return status;
}

static OSStatus unit_uninitialize(void *self) {
    output_unit *unit = self;
    pthread_mutex_lock(&unit->control);
    detach(unit);
    unit->initialized = false;
    bool stopped = atomic_exchange(&unit->running, false);
    pthread_mutex_unlock(&unit->control);
    if (stopped) {
        notify_property(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    }
    return noErr;
}

static OSStatus unit_start(void *self) {
    output_unit *unit = self;
    pthread_mutex_lock(&unit->control);
    OSStatus status = unit->initialized ? noErr : kAudioUnitErr_Uninitialized;
    bool started = false;
    if (status == noErr && !atomic_load(&unit->running)) {
        for (unsigned index = 0; index < bus_count; ++index) {
            unit->buses[index].filled = 0;
        }
        status = AudioDeviceStart(unit->device, unit->proc);
        started = status == noErr;
        atomic_store(&unit->running, started);
    }
    pthread_mutex_unlock(&unit->control);
    if (started) {
        notify_property(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    }
    return status;
}

static OSStatus unit_stop(void *self) {
    output_unit *unit = self;
    pthread_mutex_lock(&unit->control);
    bool stopped = atomic_exchange(&unit->running, false);
    if (stopped) {
        AudioDeviceStop(unit->device, unit->proc);
    }
    pthread_mutex_unlock(&unit->control);
    if (stopped) {
        notify_property(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    }
    return noErr;
}

static OSStatus unit_property_info(void *self, AudioUnitPropertyID property, AudioUnitScope scope,
                                   AudioUnitElement element, UInt32 *size, Boolean *writable) {
    output_unit *unit = self;
    if (is_device_property(property)) {
        AudioObjectPropertyAddress address = device_address(property, scope);
        AudioObjectID device = property_device(unit, scope);
        OSStatus status = size != nullptr ? AudioObjectGetPropertyDataSize(device, &address, 0, nullptr, size) : noErr;
        if (status == noErr && writable != nullptr) {
            status = AudioObjectIsPropertySettable(device, &address, writable);
        }
        return status == kAudioHardwareUnknownPropertyError ? kAudioUnitErr_InvalidProperty : status;
    }
    property_reply reply = {};
    OSStatus status = property_read(unit, property, scope, element, &reply);
    if (reply.object != nullptr) {
        CFRelease(reply.object);
    }
    if (status == noErr && size != nullptr) {
        *size = reply.size;
    }
    if (status == noErr && writable != nullptr) {
        *writable = reply.writable;
    }
    return status;
}

static OSStatus unit_get_property(void *self, AudioUnitPropertyID property, AudioUnitScope scope,
                                  AudioUnitElement element, void *data, UInt32 *size) {
    output_unit *unit = self;
    if (is_device_property(property)) {
        AudioObjectPropertyAddress address = device_address(property, scope);
        OSStatus status = AudioObjectGetPropertyData(property_device(unit, scope), &address, 0, nullptr, size, data);
        return status == kAudioHardwareUnknownPropertyError ? kAudioUnitErr_InvalidProperty : status;
    }
    property_reply reply = {};
    OSStatus status = property_read(unit, property, scope, element, &reply);
    if (status == noErr && *size < reply.size && reply.object != nullptr) {
        status = kAudioUnitErr_InvalidPropertyValue;
    }
    if (status != noErr) {
        if (reply.object != nullptr) {
            CFRelease(reply.object);
        }
        return status;
    }
    *size = *size < reply.size ? *size : reply.size;
    memcpy(data, reply.external != nullptr ? reply.external : reply.data, *size);
    return noErr;
}

static OSStatus unit_set_property(void *self, AudioUnitPropertyID property, AudioUnitScope scope,
                                  AudioUnitElement element, const void *data, UInt32 size) {
    output_unit *unit = self;
    if (is_device_property(property)) {
        AudioObjectPropertyAddress address = device_address(property, scope);
        return AudioObjectSetPropertyData(property_device(unit, scope), &address, 0, nullptr, size, data);
    }
    Boolean writable = false;
    pthread_mutex_lock(&unit->control);
    OSStatus status = unit_property_info(self, property, scope, element, nullptr, &writable);
    if (status == noErr) {
        status =
            writable ? property_write(unit, property, scope, element, data, size) : kAudioUnitErr_PropertyNotWritable;
    }
    pthread_mutex_unlock(&unit->control);
    if (status == noErr) {
        notify_property(unit, property, scope, element);
    }
    return status;
}

static OSStatus unit_add_listener(void *self, AudioUnitPropertyID property, AudioUnitPropertyListenerProc proc,
                                  void *context) {
    output_unit *unit = self;
    callback_add(unit, &unit->listeners,
                 (callback_entry){.property = property, .proc = (void *)proc, .context = context});
    return noErr;
}

static OSStatus unit_remove_listener(void *self, AudioUnitPropertyID property, AudioUnitPropertyListenerProc proc) {
    output_unit *unit = self;
    callback_remove(unit, &unit->listeners, (callback_entry){.property = property, .proc = (void *)proc}, true);
    return noErr;
}

static OSStatus unit_remove_listener_with_context(void *self, AudioUnitPropertyID property,
                                                  AudioUnitPropertyListenerProc proc, void *context) {
    output_unit *unit = self;
    callback_remove(unit, &unit->listeners,
                    (callback_entry){.property = property, .proc = (void *)proc, .context = context}, false);
    return noErr;
}

static OSStatus unit_add_render_notify(void *self, AURenderCallback proc, void *context) {
    output_unit *unit = self;
    callback_add(unit, &unit->notifications, (callback_entry){.proc = (void *)proc, .context = context});
    return noErr;
}

static OSStatus unit_remove_render_notify(void *self, AURenderCallback proc, void *context) {
    output_unit *unit = self;
    callback_remove(unit, &unit->notifications, (callback_entry){.proc = (void *)proc, .context = context}, false);
    return noErr;
}

static OSStatus unit_get_parameter(void *self, AudioUnitParameterID parameter, AudioUnitScope scope,
                                   AudioUnitElement element, AudioUnitParameterValue *value) {
    (void)scope;
    (void)element;
    if (parameter != kHALOutputParam_Volume) {
        return kAudioUnitErr_InvalidParameter;
    }
    *value = atomic_load(&((output_unit *)self)->volume);
    return noErr;
}

static OSStatus unit_set_parameter(void *self, AudioUnitParameterID parameter, AudioUnitScope scope,
                                   AudioUnitElement element, AudioUnitParameterValue value, UInt32 offset) {
    (void)scope;
    (void)element;
    (void)offset;
    if (parameter != kHALOutputParam_Volume) {
        return kAudioUnitErr_InvalidParameter;
    }
    atomic_store(&((output_unit *)self)->volume, value);
    return noErr;
}

static OSStatus unit_schedule_parameters(void *self, const AudioUnitParameterEvent *events, UInt32 count) {
    OSStatus status = noErr;
    for (UInt32 index = 0; index < count && status == noErr; ++index) {
        const AudioUnitParameterEvent *event = &events[index];
        status = unit_set_parameter(self, event->parameter, event->scope, event->element,
                                    event->eventType == kParameterEvent_Ramped ? event->eventValues.ramp.endValue
                                                                               : event->eventValues.immediate.value,
                                    0);
    }
    return status;
}

static OSStatus unit_render(void *self, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 element,
                            UInt32 frames, AudioBufferList *data) {
    (void)flags;
    (void)time;
    output_unit *unit = self;
    unit_bus *bus = &unit->buses[bus_input];
    if (element != bus_input) {
        return kAudioUnitErr_InvalidElement;
    }
    if (!unit->initialized) {
        return kAudioUnitErr_Uninitialized;
    }
    if (!bus->enabled) {
        return kAudioUnitErr_NoConnection;
    }
    // What is captured belongs to the cycle during which it arrives.
    if (unit->cycle_thread != pthread_self() || bus->buffers == nullptr) {
        return kAudioUnitErr_CannotDoInCurrentContext;
    }
    if (frames > bus->filled) {
        return kAudioUnitErr_TooManyFramesToProcess;
    }
    if (data->mNumberBuffers != bus->buffers->mNumberBuffers) {
        return kAudio_ParamError;
    }
    UInt32 bytes = frames * bus->format.mBytesPerFrame;
    unit->lent.format = bus->format;
    buffers_reserve(&unit->lent, frames);
    for (UInt32 index = 0; index < data->mNumberBuffers; ++index) {
        AudioBuffer *target = &data->mBuffers[index];
        uint8_t *source = bus->buffers->mBuffers[index].mData;
        if (target->mData == nullptr) {
            target->mData = unit->lent.buffers->mBuffers[index].mData;
        } else if (target->mDataByteSize < bytes) {
            return kAudio_ParamError;
        }
        target->mDataByteSize = bytes;
        memcpy(target->mData, source, bytes);
        memmove(source, source + bytes, (bus->filled - frames) * bus->format.mBytesPerFrame);
    }
    bus->filled -= frames;
    return noErr;
}

static OSStatus unit_reset(void *self, AudioUnitScope scope, AudioUnitElement element) {
    (void)scope;
    (void)element;
    output_unit *unit = self;
    pthread_mutex_lock(&unit->control);
    OSStatus status = atomic_load(&unit->running) ? noErr : reattach(unit);
    pthread_mutex_unlock(&unit->control);
    return status;
}

static AudioComponentMethod unit_lookup(SInt16 selector) {
    switch (selector) {
    case kAudioUnitInitializeSelect:
        return (AudioComponentMethod)unit_initialize;
    case kAudioUnitUninitializeSelect:
        return (AudioComponentMethod)unit_uninitialize;
    case kAudioUnitGetPropertyInfoSelect:
        return (AudioComponentMethod)unit_property_info;
    case kAudioUnitGetPropertySelect:
        return (AudioComponentMethod)unit_get_property;
    case kAudioUnitSetPropertySelect:
        return (AudioComponentMethod)unit_set_property;
    case kAudioUnitAddPropertyListenerSelect:
        return (AudioComponentMethod)unit_add_listener;
    case kAudioUnitRemovePropertyListenerSelect:
        return (AudioComponentMethod)unit_remove_listener;
    case kAudioUnitRemovePropertyListenerWithUserDataSelect:
        return (AudioComponentMethod)unit_remove_listener_with_context;
    case kAudioUnitAddRenderNotifySelect:
        return (AudioComponentMethod)unit_add_render_notify;
    case kAudioUnitRemoveRenderNotifySelect:
        return (AudioComponentMethod)unit_remove_render_notify;
    case kAudioUnitGetParameterSelect:
        return (AudioComponentMethod)unit_get_parameter;
    case kAudioUnitSetParameterSelect:
        return (AudioComponentMethod)unit_set_parameter;
    case kAudioUnitScheduleParametersSelect:
        return (AudioComponentMethod)unit_schedule_parameters;
    case kAudioUnitRenderSelect:
        return (AudioComponentMethod)unit_render;
    case kAudioUnitResetSelect:
        return (AudioComponentMethod)unit_reset;
    case kAudioOutputUnitStartSelect:
        return (AudioComponentMethod)unit_start;
    case kAudioOutputUnitStopSelect:
        return (AudioComponentMethod)unit_stop;
    default:
        return nullptr;
    }
}

static AudioComponentPlugInInterface *unit_create(const AudioComponentDescription *description) {
    output_unit *unit = calloc(1, sizeof(*unit));
    unit->interface = (AudioComponentPlugInInterface){unit_open, unit_close, unit_lookup, nullptr};
    unit->description = *description;
    unit->callbacks = OS_UNFAIR_LOCK_INIT;
    unit->maximum_frames = 4096;
    atomic_init(&unit->volume, 1);
    pthread_mutexattr_t attributes;
    pthread_mutexattr_init(&attributes);
    pthread_mutexattr_settype(&attributes, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&unit->control, &attributes);
    pthread_mutexattr_destroy(&attributes);
    for (unsigned index = 0; index < bus_count; ++index) {
        unit->buses[index].allocates_buffer = true;
        unit->buses[index].format = (AudioStreamBasicDescription){
            .mSampleRate = 44100,
            .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            .mBytesPerPacket = sizeof(Float32),
            .mFramesPerPacket = 1,
            .mBytesPerFrame = sizeof(Float32),
            .mChannelsPerFrame = 2,
            .mBitsPerChannel = 32,
        };
    }
    unit->buses[bus_output].enabled = true;
    *voice_setting(unit, kAUVoiceIOProperty_VoiceProcessingEnableAGC) = true;
    return &unit->interface;
}

__attribute__((constructor)) static void register_units(void) {
    const struct {
        OSType subtype;
        CFStringRef name;
    } units[] = {
        {kAudioUnitSubType_HALOutput, CFSTR("Apple: AudioDeviceOutput")},
        {kAudioUnitSubType_DefaultOutput, CFSTR("Apple: DefaultOutputUnit")},
        {kAudioUnitSubType_SystemOutput, CFSTR("Apple: SystemOutputUnit")},
        {kAudioUnitSubType_VoiceProcessingIO, CFSTR("Apple: AUVoiceProcessor")},
        {kAudioUnitSubType_RemoteIO, CFSTR("Apple: AURemoteIO")},
    };

    for (size_t index = 0; index < sizeof(units) / sizeof(*units); ++index) {
        AudioComponentDescription description = {
            .componentType = kAudioUnitType_Output,
            .componentSubType = units[index].subtype,
            .componentManufacturer = kAudioUnitManufacturer_Apple,
            .componentFlags = kAudioComponentFlag_SandboxSafe,
        };
        // The search returns the highest version, which has to be this one instead of the host's.
        AudioComponentRegister(&description, units[index].name, 0x7fffffff, unit_create);
    }
}
