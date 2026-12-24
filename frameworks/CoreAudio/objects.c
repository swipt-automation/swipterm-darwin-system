#include "hal.h"

#include <AudioToolbox/AudioHardwareService.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <unistd.h>

#include "audio_host.h"

pthread_mutex_t hal_lock = PTHREAD_MUTEX_INITIALIZER;

static const Float64 sample_rates[] = {44100, 48000};

enum { sample_rate_count = sizeof(sample_rates) / sizeof(*sample_rates) };

static device microphone = {
    .next = nullptr,
    .id = object_microphone,
    .uid = CFSTR("BuiltInMicrophoneDevice"),
    .name = CFSTR("Built-in Microphone"),
    .captures = true,
    .rate = 48000,
    .frames = 512,
    .hog = -1,
    .control = PTHREAD_RECURSIVE_MUTEX_INITIALIZER,
    .lock = PTHREAD_MUTEX_INITIALIZER,
    .idle = PTHREAD_COND_INITIALIZER,
};

static device speaker = {
    .next = &microphone,
    .id = object_speaker,
    .uid = CFSTR("BuiltInSpeakerDevice"),
    .name = CFSTR("Built-in Output"),
    .plays = true,
    .rate = 48000,
    .frames = 512,
    .hog = -1,
    .control = PTHREAD_RECURSIVE_MUTEX_INITIALIZER,
    .lock = PTHREAD_MUTEX_INITIALIZER,
    .idle = PTHREAD_COND_INITIALIZER,
};

// Under hal_lock. Devices are not freed, as calls and sessions may still use one that no longer exists.
static device *devices = &speaker;
static AudioObjectID default_input = object_microphone;
static AudioObjectID default_output = object_speaker;
static AudioObjectID default_system_output = object_speaker;

device *device_list(void) {
    pthread_mutex_lock(&hal_lock);
    device *first = devices;
    pthread_mutex_unlock(&hal_lock);
    return first;
}

device *device_find(AudioObjectID id, object_role *role) {
    *role = id % role_count;
    for (device *device = device_list(); device != nullptr; device = device->next) {
        if (device->id == id - *role) {
            return device;
        }
    }
    *role = role_count;
    return nullptr;
}

static device *device_with_uid(CFStringRef uid) {
    if (uid == nullptr) {
        return nullptr;
    }
    for (device *device = device_list(); device != nullptr; device = device->next) {
        if (CFEqual(device->uid, uid)) {
            return device;
        }
    }
    return nullptr;
}

// MARK: - Aggregate devices

static int32_t composition_number(CFDictionaryRef composition, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(composition, key);
    if (value == nullptr) {
        return 0;
    }
    int32_t number = 0;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberSInt32Type, &number);
    } else if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        number = CFBooleanGetValue(value);
    }
    return number;
}

static void apply_composition(device *aggregate, CFDictionaryRef composition) {
    CFArrayRef members = CFDictionaryGetValue(composition, CFSTR(kAudioAggregateDeviceSubDeviceListKey));
    for (CFIndex index = 0; members != nullptr && index < CFArrayGetCount(members); ++index) {
        CFTypeRef member = CFArrayGetValueAtIndex(members, index);
        if (CFGetTypeID(member) == CFDictionaryGetTypeID()) {
            member = CFDictionaryGetValue(member, CFSTR(kAudioSubDeviceUIDKey));
        }
        const device *part = device_with_uid(member);
        if (part != nullptr) {
            aggregate->captures |= part->captures;
            aggregate->plays |= part->plays;
        }
    }
}

device *device_create(CFDictionaryRef composition) {
    CFStringRef uid = CFDictionaryGetValue(composition, CFSTR(kAudioAggregateDeviceUIDKey));
    if (uid == nullptr || CFGetTypeID(uid) != CFStringGetTypeID() || device_with_uid(uid) != nullptr) {
        return nullptr;
    }
    CFStringRef name = CFDictionaryGetValue(composition, CFSTR(kAudioAggregateDeviceNameKey));
    device *aggregate = malloc(sizeof(*aggregate));
    *aggregate = (device){
        .uid = CFStringCreateCopy(nullptr, uid),
        .name = CFStringCreateCopy(nullptr, name != nullptr ? name : uid),
        .composition = CFDictionaryCreateCopy(nullptr, composition),
        .voice = (voice_processing)composition_number(composition, VOICE_PROCESSING_KEY),
        .unlisted = composition_number(composition, UNLISTED_KEY) != 0,
        .rate = 48000,
        .frames = 512,
        .hog = -1,
        .control = PTHREAD_RECURSIVE_MUTEX_INITIALIZER,
        .lock = PTHREAD_MUTEX_INITIALIZER,
        .idle = PTHREAD_COND_INITIALIZER,
    };
    apply_composition(aggregate, composition);
    static AudioObjectID next = object_aggregates;
    pthread_mutex_lock(&hal_lock);
    aggregate->id = next;
    next += role_count;
    aggregate->next = devices;
    devices = aggregate;
    pthread_mutex_unlock(&hal_lock);
    if (!aggregate->unlisted) {
        object_changed(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    }
    return aggregate;
}

OSStatus device_destroy(AudioObjectID id) {
    object_role role;
    device *aggregate = device_find(id, &role);
    if (role != role_device) {
        return kAudioHardwareBadObjectError;
    }
    if (aggregate->composition == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&hal_lock);
    device **link = &devices;
    while (*link != nullptr && *link != aggregate) {
        link = &(*link)->next;
    }
    bool found = *link != nullptr;
    if (found) {
        *link = aggregate->next;
    }
    bool input = default_input == id, output = default_output == id, system_output = default_system_output == id;
    default_input = input ? object_microphone : default_input;
    default_output = output ? object_speaker : default_output;
    default_system_output = system_output ? object_speaker : default_system_output;
    pthread_mutex_unlock(&hal_lock);
    if (!found) {
        return kAudioHardwareBadObjectError;
    }
    device_close(aggregate);
    object_changed(id, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal);
    if (!aggregate->unlisted) {
        object_changed(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    }

    const struct {
        bool changed;
        AudioObjectPropertySelector selector;
    } defaults[] = {
        {input, kAudioHardwarePropertyDefaultInputDevice},
        {output, kAudioHardwarePropertyDefaultOutputDevice},
        {system_output, kAudioHardwarePropertyDefaultSystemOutputDevice},
    };

    for (size_t index = 0; index < sizeof(defaults) / sizeof(*defaults); ++index) {
        if (defaults[index].changed) {
            object_changed(kAudioObjectSystemObject, defaults[index].selector, kAudioObjectPropertyScopeGlobal);
        }
    }
    return noErr;
}

// MARK: - Replies

static bool answer(reply *reply, const void *data, size_t size) {
    reply->size = (UInt32)size;
    memcpy(reply->data, data, size);
    return true;
}

static bool answer_number(reply *reply, UInt32 value) {
    return answer(reply, &value, sizeof(value));
}

static bool answer_float(reply *reply, Float32 value) {
    return answer(reply, &value, sizeof(value));
}

// Takes over the reference.
static bool answer_object(reply *reply, CFTypeRef object) {
    reply->object = object;
    return answer(reply, &object, sizeof(object));
}

static bool answer_string(reply *reply, CFStringRef string) {
    return answer_object(reply, CFRetain(string));
}

static bool answer_c_string(reply *reply, CFStringRef string) {
    CFStringGetCString(string, (char *)reply->data, sizeof(reply->data), kCFStringEncodingUTF8);
    reply->size = (UInt32)strlen((char *)reply->data) + 1;
    return true;
}

static bool writable(reply *reply, bool known) {
    reply->settable = known;
    return known;
}

typedef struct {
    AudioObjectID id;
    AudioClassID class;
    AudioClassID base;
} object_entry;

// The objects of the classes that the qualifier lists, or all.
static bool answer_objects(reply *reply, const object_entry *entries, size_t count, UInt32 qualifier_size,
                           const void *qualifier) {
    const AudioClassID *classes = qualifier;
    size_t class_count = classes != nullptr ? qualifier_size / sizeof(*classes) : 0;
    AudioObjectID *objects = (AudioObjectID *)reply->data;
    size_t used = 0;
    for (size_t index = 0; index < count && used < sizeof(reply->data) / sizeof(*objects); ++index) {
        bool listed = class_count == 0;
        for (size_t class = 0; class < class_count; ++class) {
            listed |= classes[class] == entries[index].class || classes[class] == entries[index].base ||
                      classes[class] == kAudioObjectClassID;
        }
        if (listed) {
            objects[used++] = entries[index].id;
        }
    }
    reply->size = (UInt32)(used * sizeof(*objects));
    return true;
}

static bool answer_identity(reply *reply, AudioObjectPropertySelector selector, AudioClassID class, AudioClassID base,
                            AudioObjectID owner) {
    switch (selector) {
    case kAudioObjectPropertyClass:
        return answer_number(reply, class);
    case kAudioObjectPropertyBaseClass:
        return answer_number(reply, base);
    case kAudioObjectPropertyOwner:
        return answer_number(reply, owner);
    case kAudioObjectPropertyCreator:
        return answer_string(reply, CFSTR("com.apple.audio.CoreAudio"));
    default:
        return false;
    }
}

static OSStatus translation_status(const void *value, UInt32 size, UInt32 expected) {
    return value == nullptr || size >= expected ? noErr : kAudioHardwareBadPropertySizeError;
}

// MARK: - Volume

// The range and the curve are those of the speakers of a Mac.
static const Float32 minimum_decibels = -63.5f;

static Float32 volume_decibels(Float32 scalar) {
    return minimum_decibels * (1 - sqrtf(fminf(fmaxf(scalar, 0), 1)));
}

static Float32 volume_scalar(Float32 decibels) {
    Float32 root = 1 - fminf(fmaxf(decibels, minimum_decibels), 0) / minimum_decibels;
    return root * root;
}

static bool volume_get(Float32 *volume) {
    return audio_host_request((const char *const[]){"swipterm-audio", "volume", nullptr}, volume, sizeof(*volume));
}

static OSStatus volume_set(Float32 volume) {
    char argument[32];
    snprintf(argument, sizeof(argument), "%f", fminf(fmaxf(volume, 0), 1));
    if (!audio_host_request((const char *const[]){"swipterm-audio", "volume", argument, nullptr}, &volume,
                            sizeof(volume))) {
        return kAudioHardwareUnspecifiedError;
    }
    for (device *device = device_list(); device != nullptr; device = device->next) {
        if (device->plays) {
            object_changed(device->id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput);
            object_changed(device->id, kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput);
            object_changed(device->id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                           kAudioObjectPropertyScopeOutput);
        }
    }
    object_changed(object_speaker + role_volume, kAudioLevelControlPropertyScalarValue,
                   kAudioObjectPropertyScopeGlobal);
    object_changed(object_speaker + role_volume, kAudioLevelControlPropertyDecibelValue,
                   kAudioObjectPropertyScopeGlobal);
    return noErr;
}

static bool answer_volume(reply *reply, bool decibels, const void *value) {
    Float32 volume = 0;
    if (value != nullptr && !volume_get(&volume)) {
        reply->status = kAudioHardwareUnspecifiedError;
    }
    answer_float(reply, decibels ? volume_decibels(volume) : volume);
    return writable(reply, true);
}

static bool answer_volume_range(reply *reply) {
    return answer(reply, &(AudioValueRange){minimum_decibels, 0}, sizeof(AudioValueRange));
}

static bool answer_converted(reply *reply, const Float32 *value, Float32 (*convert)(Float32)) {
    return answer_float(reply, value != nullptr ? convert(*value) : 0);
}

// MARK: - Streams

static AudioStreamBasicDescription stream_format(Float64 rate, UInt32 channels) {
    UInt32 frame = channels * (UInt32)sizeof(Float32);
    return (AudioStreamBasicDescription){
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = frame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = frame,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32,
    };
}

static bool format_supported(const AudioStreamBasicDescription *format, UInt32 channels) {
    bool rate_known = format->mSampleRate == 0;
    for (size_t index = 0; index < sample_rate_count; ++index) {
        rate_known |= format->mSampleRate == sample_rates[index];
    }
    AudioStreamBasicDescription native = stream_format(format->mSampleRate, channels);
    return rate_known && format->mFormatID == native.mFormatID && format->mBitsPerChannel == native.mBitsPerChannel &&
           (format->mFormatFlags & kAudioFormatFlagIsFloat) && !(format->mFormatFlags & kAudioFormatFlagIsBigEndian) &&
           format->mChannelsPerFrame == channels && format->mBytesPerFrame == native.mBytesPerFrame;
}

static bool answer_format(reply *reply, const device *device, UInt32 channels, AudioObjectPropertySelector selector,
                          const void *value) {
    pthread_mutex_lock(&hal_lock);
    Float64 rate = device->rate;
    pthread_mutex_unlock(&hal_lock);
    AudioStreamBasicDescription current = stream_format(rate, channels);
    switch (selector) {
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
        answer(reply, &current, sizeof(current));
        return writable(reply, true);
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription formats[sample_rate_count];
        for (size_t index = 0; index < sample_rate_count; ++index) {
            formats[index] = (AudioStreamRangedDescription){
                stream_format(sample_rates[index], channels),
                {sample_rates[index], sample_rates[index]},
            };
        }
        return answer(reply, formats, sizeof(formats));
    }
    case kAudioDevicePropertyStreamFormats:
    case kAudioStreamPropertyPhysicalFormats: {
        AudioStreamBasicDescription formats[sample_rate_count];
        for (size_t index = 0; index < sample_rate_count; ++index) {
            formats[index] = stream_format(sample_rates[index], channels);
        }
        return answer(reply, formats, sizeof(formats));
    }
    case kAudioDevicePropertyStreamFormatSupported:
    case kAudioStreamPropertyPhysicalFormatSupported:
        answer(reply, value != nullptr ? value : &current, sizeof(current));
        if (value != nullptr && !format_supported(value, channels)) {
            reply->status = kAudioDeviceUnsupportedFormatError;
        }
        return true;
    case kAudioDevicePropertyStreamFormatMatch:
    case kAudioStreamPropertyPhysicalFormatMatch: {
        const AudioStreamBasicDescription *wanted = value;
        for (size_t index = 0; wanted != nullptr && index < sample_rate_count; ++index) {
            if (wanted->mSampleRate == sample_rates[index]) {
                current.mSampleRate = sample_rates[index];
            }
        }
        return answer(reply, &current, sizeof(current));
    }
    default:
        return false;
    }
}

static OSStatus set_format(device *device, UInt32 channels, UInt32 size, const void *data) {
    if (size < sizeof(AudioStreamBasicDescription)) {
        return kAudioHardwareBadPropertySizeError;
    }
    const AudioStreamBasicDescription *format = data;
    return format_supported(format, channels) ? device_configure(device, format->mSampleRate, 0)
                                              : kAudioDeviceUnsupportedFormatError;
}

static bool read_stream(const device *device, bool input, const AudioObjectPropertyAddress *address, const void *value,
                        reply *reply) {
    switch (address->mSelector) {
    case kAudioObjectPropertyName:
        return answer_string(reply, input ? CFSTR("Input Stream") : CFSTR("Output Stream"));
    case kAudioObjectPropertyManufacturer:
        return answer_string(reply, CFSTR("Apple Inc."));
    case kAudioObjectPropertyOwnedObjects:
        return answer(reply, nullptr, 0);
    case kAudioStreamPropertyIsActive:
        return answer_number(reply, true);
    case kAudioStreamPropertyDirection:
        return answer_number(reply, input);
    case kAudioStreamPropertyTerminalType:
        return answer_number(reply, input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
    case kAudioStreamPropertyStartingChannel:
        return answer_number(reply, 1);
    case kAudioStreamPropertyLatency:
        return answer_number(reply, 0);
    default:
        return answer_identity(reply, address->mSelector, kAudioStreamClassID, kAudioObjectClassID, device->id) ||
               answer_format(reply, device, input ? input_channels : output_channels, address->mSelector, value);
    }
}

// MARK: - Controls and parts of devices

static bool read_volume(const AudioObjectPropertyAddress *address, const void *value, reply *reply) {
    switch (address->mSelector) {
    case kAudioObjectPropertyOwnedObjects:
        return answer(reply, nullptr, 0);
    case kAudioControlPropertyScope:
        return answer_number(reply, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement:
        return answer_number(reply, kAudioObjectPropertyElementMain);
    case kAudioLevelControlPropertyScalarValue:
        return answer_volume(reply, false, value);
    case kAudioLevelControlPropertyDecibelValue:
        return answer_volume(reply, true, value);
    case kAudioLevelControlPropertyDecibelRange:
        return answer_volume_range(reply);
    case kAudioLevelControlPropertyConvertScalarToDecibels:
        return answer_converted(reply, value, volume_decibels);
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        return answer_converted(reply, value, volume_scalar);
    default:
        return answer_identity(reply, address->mSelector, kAudioVolumeControlClassID, kAudioLevelControlClassID,
                               object_speaker);
    }
}

static bool read_device(device *device, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                        const void *qualifier, const void *value, reply *reply);

static bool read_part(const device *aggregate, bool input, const AudioObjectPropertyAddress *address,
                      UInt32 qualifier_size, const void *qualifier, const void *value, reply *reply) {
    switch (address->mSelector) {
    case kAudioSubDevicePropertyExtraLatency:
        answer(reply, &(Float64){0}, sizeof(Float64));
        return writable(reply, true);
    case kAudioSubDevicePropertyDriftCompensation:
        answer_number(reply, false);
        return writable(reply, true);
    case kAudioSubDevicePropertyDriftCompensationQuality:
        answer_number(reply, kAudioAggregateDriftCompensationMediumQuality);
        return writable(reply, true);
    default:
        if (answer_identity(reply, address->mSelector, kAudioSubDeviceClassID, kAudioDeviceClassID, aggregate->id)) {
            return true;
        }
        if (!read_device(input ? &microphone : &speaker, address, qualifier_size, qualifier, value, reply)) {
            return false;
        }
        reply->settable = false;
        return true;
    }
}

// MARK: - Devices

static CFArrayRef copy_part_uids(const device *aggregate) {
    CFMutableArrayRef uids = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    if (aggregate->captures) {
        CFArrayAppendValue(uids, microphone.uid);
    }
    if (aggregate->plays) {
        CFArrayAppendValue(uids, speaker.uid);
    }
    return uids;
}

static bool read_aggregate(const device *aggregate, const AudioObjectPropertyAddress *address, reply *reply) {
    switch (address->mSelector) {
    case kAudioAggregateDevicePropertyFullSubDeviceList:
        answer_object(reply, copy_part_uids(aggregate));
        return writable(reply, true);
    case kAudioAggregateDevicePropertyActiveSubDeviceList: {
        object_entry parts[2];
        size_t count = 0;
        if (aggregate->captures) {
            parts[count++].id = aggregate->id + role_microphone;
        }
        if (aggregate->plays) {
            parts[count++].id = aggregate->id + role_speaker;
        }
        return answer_objects(reply, parts, count, 0, nullptr);
    }
    case kAudioAggregateDevicePropertyComposition:
        pthread_mutex_lock(&hal_lock);
        answer_object(reply, CFRetain(aggregate->composition));
        pthread_mutex_unlock(&hal_lock);
        return writable(reply, true);
    case kAudioAggregateDevicePropertyMainSubDevice:
        answer_string(reply, aggregate->plays ? speaker.uid : microphone.uid);
        return writable(reply, true);
    default:
        return false;
    }
}

static bool read_channels(const device *device, bool input, const AudioObjectPropertyAddress *address, reply *reply) {
    UInt32 channels = input ? (device->captures ? input_channels : 0) : (device->plays ? output_channels : 0);
    if (address->mSelector == kAudioDevicePropertyStreamConfiguration) {
        pthread_mutex_lock(&hal_lock);
        UInt32 frames = device->frames;
        pthread_mutex_unlock(&hal_lock);
        AudioBufferList list = {
            channels != 0,
            {{.mNumberChannels = channels, .mDataByteSize = frames * channels * (UInt32)sizeof(Float32)}},
        };
        return answer(reply, &list, channels != 0 ? sizeof(list) : offsetof(AudioBufferList, mBuffers));
    }
    if (channels == 0) {
        return false;
    }
    switch (address->mSelector) {
    case kAudioDevicePropertyPreferredChannelsForStereo:
        answer(reply, &(UInt32[]){1, channels}, 2 * sizeof(UInt32));
        return writable(reply, true);
    case kAudioDevicePropertyPreferredChannelLayout: {
        AudioChannelLayout *layout = (AudioChannelLayout *)reply->data;
        reply->size =
            (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + channels * sizeof(AudioChannelDescription));
        memset(layout, 0, reply->size);
        layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        layout->mNumberChannelDescriptions = channels;
        for (UInt32 channel = 0; channel < channels; ++channel) {
            layout->mChannelDescriptions[channel].mChannelLabel =
                channels == 1 ? kAudioChannelLabel_Mono : kAudioChannelLabel_Left + channel;
        }
        return writable(reply, true);
    }
    case kAudioObjectPropertyElementName:
    case kAudioDevicePropertyChannelName:
    case kAudioDevicePropertyChannelNumberName: {
        if (address->mElement == kAudioObjectPropertyElementMain || address->mElement > channels) {
            return false;
        }
        CFStringRef name = CFStringCreateWithFormat(nullptr, nullptr, CFSTR("%u"), (unsigned)address->mElement);
        if (address->mSelector == kAudioObjectPropertyElementName) {
            return answer_object(reply, name);
        }
        answer_c_string(reply, name);
        CFRelease(name);
        return true;
    }
    default:
        return false;
    }
}

static bool read_source(bool input, const AudioObjectPropertyAddress *address, const void *value, reply *reply) {
    UInt32 source = input ? 'imic' : 'ispk';
    CFStringRef name = input ? CFSTR("Internal Microphone") : CFSTR("Internal Speakers");
    const AudioValueTranslation *translation = value;
    switch (address->mSelector) {
    case kAudioDevicePropertyDataSource:
    case kAudioDevicePropertyDataSources:
        return answer_number(reply, source);
    case kAudioDevicePropertyDataSourceKindForID:
    case kAudioDevicePropertyDataSourceNameForIDCFString:
    case kAudioDevicePropertyDataSourceNameForID:
        reply->size = sizeof(*translation);
        if (translation == nullptr) {
            return true;
        }
        answer(reply, translation, sizeof(*translation));
        if (translation->mInputDataSize != sizeof(UInt32) || *(const UInt32 *)translation->mInputData != source) {
            reply->status = kAudioHardwareIllegalOperationError;
        } else if (address->mSelector == kAudioDevicePropertyDataSourceKindForID) {
            *(UInt32 *)translation->mOutputData = source;
        } else if (address->mSelector == kAudioDevicePropertyDataSourceNameForIDCFString) {
            *(CFStringRef *)translation->mOutputData = CFRetain(name);
        } else {
            CFStringGetCString(name, translation->mOutputData, translation->mOutputDataSize, kCFStringEncodingUTF8);
        }
        return true;
    default:
        return false;
    }
}

static bool read_device(device *device, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                        const void *qualifier, const void *value, reply *reply) {
    bool input = address->mScope == kAudioObjectPropertyScopeInput;
    bool output = address->mScope == kAudioObjectPropertyScopeOutput;
    // What only one direction has belongs to the output in the global scope, if there is one.
    bool captures = input || (!output && !device->plays);
    bool present = captures ? device->captures : device->plays;
    bool aggregate = device->composition != nullptr;
    pthread_mutex_lock(&hal_lock);
    Float64 rate = device->rate;
    UInt32 frames = device->frames;
    pid_t hog = device->hog;
    Float32 latency = captures ? device->input_latency : device->output_latency;
    bool default_device = (captures ? default_input : default_output) == device->id;
    bool default_system_device = !captures && default_system_output == device->id;
    pthread_mutex_unlock(&hal_lock);
    UInt32 frame_size = (captures ? input_channels : output_channels) * (UInt32)sizeof(Float32);

    switch (address->mSelector) {
    case kAudioObjectPropertyName:
        return answer_string(reply, device->name);
    case kAudioDevicePropertyDeviceName:
        return answer_c_string(reply, device->name);
    case kAudioObjectPropertyManufacturer:
        return answer_string(reply, CFSTR("Apple Inc."));
    case kAudioDevicePropertyDeviceManufacturer:
        return answer_c_string(reply, CFSTR("Apple Inc."));
    case kAudioDevicePropertyDeviceUID:
        return answer_string(reply, device->uid);
    case kAudioDevicePropertyModelUID:
        return !aggregate && answer_string(reply, device->captures ? CFSTR("Digital Mic") : CFSTR("Speaker"));
    case kAudioDevicePropertyConfigurationApplication:
        return answer_string(reply, CFSTR("com.apple.audio.AudioMIDISetup"));
    case kAudioObjectPropertyOwnedObjects: {
        object_entry owned[5];
        size_t count = 0;
        if (device->captures) {
            owned[count++] = (object_entry){device->id + role_input, kAudioStreamClassID, kAudioObjectClassID};
        }
        if (device->plays) {
            owned[count++] = (object_entry){device->id + role_output, kAudioStreamClassID, kAudioObjectClassID};
        }
        if (device == &speaker) {
            owned[count++] =
                (object_entry){device->id + role_volume, kAudioVolumeControlClassID, kAudioLevelControlClassID};
        }
        if (aggregate && device->captures) {
            owned[count++] = (object_entry){device->id + role_microphone, kAudioSubDeviceClassID, kAudioDeviceClassID};
        }
        if (aggregate && device->plays) {
            owned[count++] = (object_entry){device->id + role_speaker, kAudioSubDeviceClassID, kAudioDeviceClassID};
        }
        return answer_objects(reply, owned, count, qualifier_size, qualifier);
    }
    case kAudioDevicePropertyStreams: {
        object_entry streams[2];
        size_t count = 0;
        if (device->captures && !output) {
            streams[count++].id = device->id + role_input;
        }
        if (device->plays && !input) {
            streams[count++].id = device->id + role_output;
        }
        return answer_objects(reply, streams, count, 0, nullptr);
    }
    case kAudioObjectPropertyControlList:
        return answer_objects(reply, &(object_entry){.id = object_speaker + role_volume}, device == &speaker, 0,
                              nullptr);
    case kAudioDevicePropertyTransportType:
        return answer_number(reply, aggregate ? kAudioDeviceTransportTypeAggregate : kAudioDeviceTransportTypeBuiltIn);
    case kAudioDevicePropertyRelatedDevices:
        return aggregate ? answer_number(reply, device->id)
                         : answer(reply, &(AudioObjectID[]){object_speaker, object_microphone}, 2 * sizeof(UInt32));
    case kAudioDevicePropertyClockDomain:
        return answer_number(reply, 'main');
    case kAudioDevicePropertyDeviceIsAlive:
        return answer_number(reply, true);
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceIsRunningSomewhere:
        return answer_number(reply, device_running(device));
    case kAudioDevicePropertyHogMode:
        answer_number(reply, (UInt32)hog);
        return writable(reply, true);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        return answer_number(reply, present);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        return output && answer_number(reply, device->plays);
    case kAudioHardwarePropertyDefaultInputDevice:
    case kAudioHardwarePropertyDefaultOutputDevice:
        return answer_number(reply, default_device);
    case kAudioHardwarePropertyDefaultSystemOutputDevice:
        return answer_number(reply, default_system_device);
    case kAudioDevicePropertyIsHidden:
        return answer_number(reply, false);
    case kAudioDeviceProcessorOverload:
        return answer_number(reply, 0);
    case kAudioDevicePropertyLatency:
        return present && address->mElement == 0 && answer_number(reply, (UInt32)lround(latency * rate));
    case kAudioDevicePropertySafetyOffset:
        return answer_number(reply, 0);
    case kAudioDevicePropertyNominalSampleRate:
        answer(reply, &rate, sizeof(rate));
        return writable(reply, true);
    case kAudioDevicePropertyActualSampleRate:
        return answer(reply, &rate, sizeof(rate));
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange ranges[sample_rate_count];
        for (size_t index = 0; index < sample_rate_count; ++index) {
            ranges[index] = (AudioValueRange){sample_rates[index], sample_rates[index]};
        }
        return answer(reply, ranges, sizeof(ranges));
    }
    case kAudioDevicePropertyBufferFrameSize:
        answer_number(reply, frames);
        return writable(reply, true);
    case kAudioDevicePropertyBufferFrameSizeRange:
        return answer(reply, &(AudioValueRange){minimum_frames, maximum_frames}, sizeof(AudioValueRange));
    case kAudioDevicePropertyBufferSize:
        answer_number(reply, frames * frame_size);
        return writable(reply, present);
    case kAudioDevicePropertyBufferSizeRange:
        return present && answer(reply, &(AudioValueRange){minimum_frames * frame_size, maximum_frames * frame_size},
                                 sizeof(AudioValueRange));
    case kAudioDevicePropertySupportsMixing:
        return answer_number(reply, true);
    case kAudioDevicePropertyIOCycleUsage:
        answer_float(reply, 1);
        return writable(reply, true);
    case kAudioDevicePropertyIOProcStreamUsage: {
        if (!present) {
            return false;
        }
        AudioHardwareIOProcStreamUsage usage = {.mNumberStreams = 1, .mStreamIsOn = {true}};
        if (value != nullptr) {
            usage.mIOProc = ((const AudioHardwareIOProcStreamUsage *)value)->mIOProc;
            if (!device_stream_used(device, usage.mIOProc, captures, usage.mStreamIsOn)) {
                reply->status = kAudioHardwareIllegalOperationError;
            }
        }
        answer(reply, &usage, offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + sizeof(UInt32));
        return writable(reply, true);
    }
    case kAudioDevicePropertyVolumeScalar:
    case kAudioHardwareServiceDeviceProperty_VirtualMainVolume:
        return present && !captures && !input && address->mElement == 0 && answer_volume(reply, false, value);
    case kAudioDevicePropertyVolumeDecibels:
        return present && !captures && !input && address->mElement == 0 && answer_volume(reply, true, value);
    case kAudioDevicePropertyVolumeRangeDecibels:
        return present && !captures && address->mElement == 0 && answer_volume_range(reply);
    case kAudioDevicePropertyVolumeScalarToDecibels:
        return present && !captures && address->mElement == 0 && answer_converted(reply, value, volume_decibels);
    case kAudioDevicePropertyVolumeDecibelsToScalar:
        return present && !captures && address->mElement == 0 && answer_converted(reply, value, volume_scalar);
    default:
        return answer_identity(reply, address->mSelector,
                               aggregate ? kAudioAggregateDeviceClassID : kAudioDeviceClassID,
                               aggregate ? kAudioDeviceClassID : kAudioObjectClassID,
                               aggregate ? object_plugin : kAudioObjectSystemObject) ||
               (aggregate && read_aggregate(device, address, reply)) ||
               read_channels(device, captures, address, reply) ||
               (present && !aggregate && read_source(captures, address, value, reply)) ||
               (present &&
                answer_format(reply, device, captures ? input_channels : output_channels, address->mSelector, value));
    }
}

static OSStatus write_device(device *device, const AudioObjectPropertyAddress *address, UInt32 size, const void *data) {
    bool captures = address->mScope == kAudioObjectPropertyScopeInput ||
                    (!device->plays && address->mScope == kAudioObjectPropertyScopeGlobal);
    UInt32 channels = captures ? input_channels : output_channels;
    UInt32 number = size >= sizeof(number) ? *(const UInt32 *)data : 0;
    switch (address->mSelector) {
    case kAudioDevicePropertyNominalSampleRate: {
        if (size < sizeof(Float64)) {
            return kAudioHardwareBadPropertySizeError;
        }
        Float64 rate = *(const Float64 *)data;
        for (size_t index = 0; index < sample_rate_count; ++index) {
            if (rate == sample_rates[index]) {
                return device_configure(device, rate, 0);
            }
        }
        return kAudioHardwareIllegalOperationError;
    }
    case kAudioDevicePropertyBufferSize:
        number /= channels * sizeof(Float32);
        [[fallthrough]];
    case kAudioDevicePropertyBufferFrameSize:
        // The nearest size that the device has applies, as on macOS.
        return device_configure(device, 0, MIN(MAX(number, minimum_frames), maximum_frames));
    case kAudioDevicePropertyStreamFormat:
    case kAudioStreamPropertyPhysicalFormat:
        return set_format(device, channels, size, data);
    case kAudioDevicePropertyHogMode:
        pthread_mutex_lock(&hal_lock);
        device->hog = device->hog == -1 ? getpid() : -1;
        pthread_mutex_unlock(&hal_lock);
        object_changed(device->id, kAudioDevicePropertyHogMode, kAudioObjectPropertyScopeGlobal);
        return noErr;
    case kAudioDevicePropertyIOProcStreamUsage: {
        const AudioHardwareIOProcStreamUsage *usage = data;
        if (size < offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + sizeof(UInt32) ||
            usage->mNumberStreams < 1) {
            return kAudioHardwareBadPropertySizeError;
        }
        return device_use_stream(device, usage->mIOProc, captures, usage->mStreamIsOn[0]);
    }
    case kAudioDevicePropertyVolumeScalar:
    case kAudioHardwareServiceDeviceProperty_VirtualMainVolume:
        return size < sizeof(Float32) ? kAudioHardwareBadPropertySizeError : volume_set(*(const Float32 *)data);
    case kAudioDevicePropertyVolumeDecibels:
        return size < sizeof(Float32) ? kAudioHardwareBadPropertySizeError
                                      : volume_set(volume_scalar(*(const Float32 *)data));
    case kAudioAggregateDevicePropertyComposition:
    case kAudioAggregateDevicePropertyFullSubDeviceList: {
        CFTypeRef value = size >= sizeof(value) ? *(const CFTypeRef *)data : nullptr;
        if (value == nullptr) {
            return kAudioHardwareBadPropertySizeError;
        }
        CFMutableDictionaryRef composition = CFDictionaryCreateMutableCopy(
            nullptr, 0, CFGetTypeID(value) == CFDictionaryGetTypeID() ? value : device->composition);
        if (CFGetTypeID(value) == CFArrayGetTypeID()) {
            CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceSubDeviceListKey), value);
        }
        pthread_mutex_lock(&hal_lock);
        CFDictionaryRef previous = device->composition;
        device->composition = composition;
        pthread_mutex_unlock(&hal_lock);
        CFRelease(previous);
        device->captures = device->plays = false;
        apply_composition(device, composition);
        object_changed(device->id, address->mSelector, kAudioObjectPropertyScopeGlobal);
        object_changed(device->id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal);
        object_changed(device->id, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput);
        object_changed(device->id, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput);
        return noErr;
    }
    default:
        // The rest is accepted for programs that insist on it, and has no effect.
        return noErr;
    }
}

// MARK: - The process, the plug-in and the system

static CFStringRef copy_bundle_identifier(void) {
    CFBundleRef bundle = CFBundleGetMainBundle();
    CFStringRef identifier = bundle != nullptr ? CFBundleGetIdentifier(bundle) : nullptr;
    return CFRetain(identifier != nullptr ? identifier : CFSTR(""));
}

static bool read_process(const AudioObjectPropertyAddress *address, reply *reply) {
    bool input = address->mSelector == kAudioProcessPropertyIsRunningInput;
    bool output = address->mSelector == kAudioProcessPropertyIsRunningOutput;
    switch (address->mSelector) {
    case kAudioProcessPropertyPID:
        return answer_number(reply, (UInt32)getpid());
    case kAudioProcessPropertyBundleID:
        return answer_object(reply, copy_bundle_identifier());
    case kAudioProcessPropertyDevices:
    case kAudioProcessPropertyIsRunning:
    case kAudioProcessPropertyIsRunningInput:
    case kAudioProcessPropertyIsRunningOutput: {
        object_entry running[64];
        size_t count = 0;
        for (device *device = device_list(); device != nullptr && count < sizeof(running) / sizeof(*running);
             device = device->next) {
            if (device_running(device) && (!input || device->captures) && (!output || device->plays)) {
                running[count++].id = device->id;
            }
        }
        return address->mSelector == kAudioProcessPropertyDevices ? answer_objects(reply, running, count, 0, nullptr)
                                                                  : answer_number(reply, count != 0);
    }
    case kAudioObjectPropertyOwnedObjects:
        return answer(reply, nullptr, 0);
    default:
        return answer_identity(reply, address->mSelector, kAudioProcessClassID, kAudioObjectClassID,
                               kAudioObjectSystemObject);
    }
}

static size_t list_devices(object_entry *entries, size_t capacity, bool aggregates_only) {
    size_t count = 0;
    for (device *device = device_list(); device != nullptr && count < capacity; device = device->next) {
        bool aggregate = device->composition != nullptr;
        if (!device->unlisted && (aggregate || !aggregates_only)) {
            entries[count++] =
                (object_entry){device->id, aggregate ? kAudioAggregateDeviceClassID : kAudioDeviceClassID,
                               aggregate ? kAudioDeviceClassID : kAudioObjectClassID};
        }
    }
    return count;
}

static bool read_plugin(const AudioObjectPropertyAddress *address, UInt32 qualifier_size, const void *qualifier,
                        const void *value, reply *reply) {
    switch (address->mSelector) {
    case kAudioObjectPropertyName:
        return answer_string(reply, CFSTR("Core Audio"));
    case kAudioObjectPropertyManufacturer:
        return answer_string(reply, CFSTR("Apple Inc."));
    case kAudioPlugInPropertyBundleID:
        return answer_string(reply, CFSTR("com.apple.audio.CoreAudio"));
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        object_entry aggregates[64];
        size_t count = list_devices(aggregates, sizeof(aggregates) / sizeof(*aggregates), true);
        return answer_objects(reply, aggregates, count, qualifier_size, qualifier);
    }
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        const device *device =
            qualifier_size == sizeof(CFStringRef) ? device_with_uid(*(const CFStringRef *)qualifier) : nullptr;
        return answer_number(reply, device != nullptr ? device->id : kAudioObjectUnknown);
    }
    case kAudioPlugInCreateAggregateDevice: {
        AudioObjectID created = kAudioObjectUnknown;
        if (value != nullptr) {
            reply->status = qualifier_size == sizeof(CFDictionaryRef)
                                ? AudioHardwareCreateAggregateDevice(*(const CFDictionaryRef *)qualifier, &created)
                                : kAudioHardwareBadPropertySizeError;
        }
        return answer_number(reply, created);
    }
    case kAudioPlugInDestroyAggregateDevice: {
        AudioObjectID destroyed = value != nullptr ? *(const AudioObjectID *)value : kAudioObjectUnknown;
        if (value != nullptr) {
            reply->status = device_destroy(destroyed);
        }
        return answer_number(reply, destroyed);
    }
    default:
        return answer_identity(reply, address->mSelector, kAudioPlugInClassID, kAudioObjectClassID,
                               kAudioObjectSystemObject);
    }
}

static bool translate_uid(reply *reply, UInt32 qualifier_size, const void *qualifier, const void *value) {
    reply->status = translation_status(value, qualifier_size, sizeof(CFStringRef));
    const device *device =
        qualifier_size >= sizeof(CFStringRef) ? device_with_uid(*(const CFStringRef *)qualifier) : nullptr;
    return answer_number(reply, device != nullptr ? device->id : kAudioObjectUnknown);
}

static bool translate_value(reply *reply, const AudioValueTranslation *translation, bool plugin) {
    reply->size = sizeof(*translation);
    if (translation == nullptr) {
        return true;
    }
    answer(reply, translation, sizeof(*translation));
    if (translation->mInputDataSize != sizeof(CFStringRef) || translation->mOutputDataSize < sizeof(AudioObjectID)) {
        reply->status = kAudioHardwareBadPropertySizeError;
        return true;
    }
    CFStringRef name = *(const CFStringRef *)translation->mInputData;
    const device *device = plugin ? nullptr : device_with_uid(name);
    *(AudioObjectID *)translation->mOutputData = plugin && CFEqual(name, CFSTR("com.apple.audio.CoreAudio"))
                                                     ? object_plugin
                                                 : device != nullptr ? device->id
                                                                     : kAudioObjectUnknown;
    return true;
}

static AudioObjectID *default_device(AudioObjectPropertySelector selector) {
    switch (selector) {
    case kAudioHardwarePropertyDefaultInputDevice:
        return &default_input;
    case kAudioHardwarePropertyDefaultOutputDevice:
        return &default_output;
    case kAudioHardwarePropertyDefaultSystemOutputDevice:
        return &default_system_output;
    default:
        return nullptr;
    }
}

static bool read_system(const AudioObjectPropertyAddress *address, UInt32 qualifier_size, const void *qualifier,
                        const void *value, reply *reply) {
    switch (address->mSelector) {
    case kAudioObjectPropertyName:
        return answer_string(reply, CFSTR("AudioSystemObject"));
    case kAudioObjectPropertyOwnedObjects:
    case kAudioHardwarePropertyDevices: {
        object_entry owned[66];
        size_t count = list_devices(owned, 64, false);
        if (address->mSelector == kAudioObjectPropertyOwnedObjects) {
            owned[count++] = (object_entry){object_plugin, kAudioPlugInClassID, kAudioObjectClassID};
            owned[count++] = (object_entry){object_process, kAudioProcessClassID, kAudioObjectClassID};
            return answer_objects(reply, owned, count, qualifier_size, qualifier);
        }
        return answer_objects(reply, owned, count, 0, nullptr);
    }
    case kAudioHardwarePropertyDefaultInputDevice:
    case kAudioHardwarePropertyDefaultOutputDevice:
    case kAudioHardwarePropertyDefaultSystemOutputDevice:
        pthread_mutex_lock(&hal_lock);
        answer_number(reply, *default_device(address->mSelector));
        pthread_mutex_unlock(&hal_lock);
        return writable(reply, true);
    case kAudioHardwarePropertyTranslateUIDToDevice:
        return translate_uid(reply, qualifier_size, qualifier, value);
    case kAudioHardwarePropertyDeviceForUID:
        return translate_value(reply, value, false);
    case kAudioHardwarePropertyPlugInForBundleID:
        return translate_value(reply, value, true);
    case kAudioHardwarePropertyTranslateBundleIDToPlugIn:
        reply->status = translation_status(value, qualifier_size, sizeof(CFStringRef));
        return answer_number(reply, qualifier_size >= sizeof(CFStringRef) &&
                                            CFEqual(*(const CFStringRef *)qualifier, CFSTR("com.apple.audio.CoreAudio"))
                                        ? object_plugin
                                        : kAudioObjectUnknown);
    case kAudioHardwarePropertyPlugInList:
        return answer_number(reply, object_plugin);
    case kAudioHardwarePropertyProcessObjectList:
        return answer_number(reply, object_process);
    case kAudioHardwarePropertyTranslatePIDToProcessObject:
        reply->status = translation_status(value, qualifier_size, sizeof(pid_t));
        return answer_number(reply, qualifier_size >= sizeof(pid_t) && *(const pid_t *)qualifier == getpid()
                                        ? object_process
                                        : kAudioObjectUnknown);
    case kAudioHardwarePropertyTransportManagerList:
    case kAudioHardwarePropertyBoxList:
    case kAudioHardwarePropertyClockDeviceList:
    case kAudioHardwarePropertyTapList:
        return answer(reply, nullptr, 0);
    case kAudioHardwarePropertyTranslateBundleIDToTransportManager:
    case kAudioHardwarePropertyTranslateUIDToBox:
    case kAudioHardwarePropertyTranslateUIDToClockDevice:
    case kAudioHardwarePropertyTranslateUIDToTap:
        return answer_number(reply, kAudioObjectUnknown);
    case kAudioHardwarePropertyProcessIsMain:
    case kAudioHardwarePropertyUserSessionIsActiveOrHeadless:
        return answer_number(reply, true);
    case kAudioHardwarePropertyIsInitingOrExiting:
        return answer_number(reply, false);
    case kAudioHardwarePropertyMixStereoToMono:
        answer_number(reply, false);
        return writable(reply, true);
    case kAudioHardwarePropertyProcessInputMute:
        answer_number(reply, atomic_load(&input_muted));
        return writable(reply, true);
    case kAudioHardwarePropertyProcessIsAudible:
        answer_number(reply, atomic_load(&output_audible));
        return writable(reply, true);
    case kAudioHardwarePropertySleepingIsAllowed:
    case kAudioHardwarePropertyUnloadingIsAllowed:
    case kAudioHardwarePropertyHogModeIsAllowed:
        answer_number(reply, true);
        return writable(reply, true);
    case kAudioHardwarePropertyPowerHint:
        answer_number(reply, kAudioHardwarePowerHintNone);
        return writable(reply, true);
    case kAudioHardwarePropertyRunLoop:
        answer(reply, &(CFRunLoopRef){nullptr}, sizeof(CFRunLoopRef));
        return writable(reply, true);
    default:
        return answer_identity(reply, address->mSelector, kAudioSystemObjectClassID, kAudioObjectClassID,
                               kAudioObjectUnknown);
    }
}

static OSStatus write_system(const AudioObjectPropertyAddress *address, UInt32 size, const void *data) {
    if (address->mSelector == kAudioHardwarePropertyProcessInputMute ||
        address->mSelector == kAudioHardwarePropertyProcessIsAudible) {
        if (size < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        bool value = *(const UInt32 *)data != 0;
        bool muting = address->mSelector == kAudioHardwarePropertyProcessInputMute;
        if (atomic_exchange(muting ? &input_muted : &output_audible, value) != value) {
            object_changed(kAudioObjectSystemObject, address->mSelector, kAudioObjectPropertyScopeGlobal);
        }
        return noErr;
    }
    AudioObjectID *current = default_device(address->mSelector);
    if (current == nullptr) {
        return noErr;
    }
    if (size < sizeof(AudioObjectID)) {
        return kAudioHardwareBadPropertySizeError;
    }
    object_role role;
    const device *chosen = device_find(*(const AudioObjectID *)data, &role);
    if (role != role_device) {
        return kAudioHardwareBadDeviceError;
    }
    if (current == &default_input ? !chosen->captures : !chosen->plays) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&hal_lock);
    bool changed = *current != chosen->id;
    *current = chosen->id;
    pthread_mutex_unlock(&hal_lock);
    if (changed) {
        object_changed(kAudioObjectSystemObject, address->mSelector, kAudioObjectPropertyScopeGlobal);
    }
    return noErr;
}

// MARK: - Objects

bool object_read(AudioObjectID id, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                 const void *qualifier, const void *value, reply *reply) {
    reply->size = 0;
    reply->settable = false;
    reply->status = noErr;
    reply->object = nullptr;
    switch (id) {
    case kAudioObjectSystemObject:
        return read_system(address, qualifier_size, qualifier, value, reply);
    case object_plugin:
        return read_plugin(address, qualifier_size, qualifier, value, reply);
    case object_process:
        return read_process(address, reply);
    default:
        break;
    }
    object_role role;
    device *device = device_find(id, &role);
    bool aggregate = device != nullptr && device->composition != nullptr;
    if (role == role_device) {
        return read_device(device, address, qualifier_size, qualifier, value, reply);
    }
    if ((role == role_input && device->captures) || (role == role_output && device->plays)) {
        return read_stream(device, role == role_input, address, value, reply);
    }
    if (role == role_volume && device == &speaker) {
        return read_volume(address, value, reply);
    }
    if (aggregate && ((role == role_microphone && device->captures) || (role == role_speaker && device->plays))) {
        return read_part(device, role == role_microphone, address, qualifier_size, qualifier, value, reply);
    }
    reply->status = kAudioHardwareBadObjectError;
    return false;
}

OSStatus object_write(AudioObjectID id, const AudioObjectPropertyAddress *address, UInt32 size, const void *data) {
    if (id == kAudioObjectSystemObject) {
        return write_system(address, size, data);
    }
    object_role role;
    device *device = device_find(id, &role);
    switch (role) {
    case role_device:
        return write_device(device, address, size, data);
    case role_input:
    case role_output:
        return set_format(device, role == role_input ? input_channels : output_channels, size, data);
    case role_volume:
        if (size < sizeof(Float32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        return volume_set(address->mSelector == kAudioLevelControlPropertyDecibelValue
                              ? volume_scalar(*(const Float32 *)data)
                              : *(const Float32 *)data);
    default:
        return noErr;
    }
}

SWIPTERM_EXPORT OSStatus AudioHardwareCreateAggregateDevice(CFDictionaryRef inDescription, AudioObjectID *outDeviceID) {
    if (inDescription == nullptr || outDeviceID == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    const device *aggregate = device_create(inDescription);
    if (aggregate == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    *outDeviceID = aggregate->id;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioHardwareDestroyAggregateDevice(AudioObjectID inDeviceID) {
    return device_destroy(inDeviceID);
}

// iOS has no way to capture what other processes play.
SWIPTERM_EXPORT OSStatus AudioHardwareCreateProcessTap(CFTypeRef inDescription, AudioObjectID *outTapID) {
    (void)inDescription;
    *outTapID = kAudioObjectUnknown;
    return kAudioHardwareUnsupportedOperationError;
}

SWIPTERM_EXPORT OSStatus AudioHardwareDestroyProcessTap(AudioObjectID inTapID) {
    (void)inTapID;
    return kAudioHardwareBadObjectError;
}
