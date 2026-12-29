#include "hal.h"

#include <Block.h>
#include <ctype.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Listeners

typedef enum { listener_object, listener_block, listener_hardware, listener_device, listener_stream } listener_kind;

typedef struct listener {
    struct listener *next;
    unsigned references;
    listener_kind kind;
    AudioObjectID object;
    AudioObjectPropertyAddress address;
    // A function, or the block that was added and its copy.
    const void *proc;
    AudioObjectPropertyListenerBlock block;
    dispatch_queue_t queue;
    void *context;
    bool removed;
    unsigned executing;
    pthread_t executor;
} listener;

static pthread_mutex_t listener_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t listener_idle = PTHREAD_COND_INITIALIZER;
static listener *listeners;

static dispatch_queue_t notification_queue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.apple.audio.HALC_ShellObject.PropertyNotifications", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void listener_release(listener *entry) {
    if (--entry->references != 0) {
        return;
    }
    if (entry->block != nullptr) {
        Block_release(entry->block);
    }
    if (entry->queue != nullptr) {
        dispatch_release(entry->queue);
    }
    free(entry);
}

static void listener_notify(listener *entry, AudioObjectID object, AudioObjectPropertyAddress address) {
    pthread_mutex_lock(&listener_lock);
    bool notifies = !entry->removed;
    if (notifies) {
        ++entry->executing;
        entry->executor = pthread_self();
    }
    pthread_mutex_unlock(&listener_lock);
    if (notifies) {
        switch (entry->kind) {
        case listener_object:
            ((AudioObjectPropertyListenerProc)entry->proc)(object, 1, &address, entry->context);
            break;
        case listener_block:
            entry->block(1, &address);
            break;
        case listener_hardware:
            ((AudioHardwarePropertyListenerProc)entry->proc)(address.mSelector, entry->context);
            break;
        case listener_device:
            ((AudioDevicePropertyListenerProc)entry->proc)(object, address.mElement,
                                                           address.mScope == kAudioObjectPropertyScopeInput,
                                                           address.mSelector, entry->context);
            break;
        case listener_stream:
            ((AudioStreamPropertyListenerProc)entry->proc)(object, address.mElement, address.mSelector, entry->context);
            break;
        }
    }
    pthread_mutex_lock(&listener_lock);
    if (notifies) {
        --entry->executing;
        pthread_cond_broadcast(&listener_idle);
    }
    listener_release(entry);
    pthread_mutex_unlock(&listener_lock);
}

static bool listener_matches(const listener *entry, AudioObjectID object, const AudioObjectPropertyAddress *address) {
    const AudioObjectPropertyAddress *wanted = &entry->address;
    return entry->object == object &&
           (wanted->mSelector == address->mSelector || wanted->mSelector == kAudioObjectPropertySelectorWildcard) &&
           (wanted->mScope == address->mScope || wanted->mScope == kAudioObjectPropertyScopeWildcard ||
            address->mScope == kAudioObjectPropertyScopeGlobal || wanted->mScope == kAudioObjectPropertyScopeGlobal) &&
           (wanted->mElement == address->mElement || wanted->mElement == kAudioObjectPropertyElementWildcard);
}

void object_changed(AudioObjectID id, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = {selector, scope, kAudioObjectPropertyElementMain};
    pthread_mutex_lock(&listener_lock);
    for (listener *entry = listeners; entry != nullptr; entry = entry->next) {
        if (listener_matches(entry, id, &address)) {
            ++entry->references;
            dispatch_async(entry->queue != nullptr ? entry->queue : notification_queue(),
                           ^{ listener_notify(entry, id, address); });
        }
    }
    pthread_mutex_unlock(&listener_lock);
}

static OSStatus listener_add(listener entry) {
    reply reply;
    if (!object_read(entry.object, &(AudioObjectPropertyAddress){.mSelector = kAudioObjectPropertyClass}, 0, nullptr,
                     nullptr, &reply)) {
        return kAudioHardwareBadObjectError;
    }
    listener *copy = malloc(sizeof(*copy));
    *copy = entry;
    copy->references = 1;
    pthread_mutex_lock(&listener_lock);
    copy->next = listeners;
    listeners = copy;
    pthread_mutex_unlock(&listener_lock);
    return noErr;
}

// Afterwards the listener no longer executes, unless it is what removes itself. The proc and the context of `wanted`
// identify a block and its queue.
static OSStatus listener_remove(listener wanted, bool any_context) {
    pthread_mutex_lock(&listener_lock);
    for (listener **link = &listeners; *link != nullptr; link = &(*link)->next) {
        listener *entry = *link;
        if (entry->kind == wanted.kind && entry->object == wanted.object && entry->proc == wanted.proc &&
            (any_context || entry->context == wanted.context) &&
            memcmp(&entry->address, &wanted.address, sizeof(wanted.address)) == 0) {
            *link = entry->next;
            entry->removed = true;
            while (entry->executing != 0 && entry->kind != listener_block &&
                   !pthread_equal(entry->executor, pthread_self())) {
                pthread_cond_wait(&listener_idle, &listener_lock);
            }
            listener_release(entry);
            break;
        }
    }
    pthread_mutex_unlock(&listener_lock);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioObjectAddPropertyListener(AudioObjectID inObjectID,
                                                        const AudioObjectPropertyAddress *inAddress,
                                                        AudioObjectPropertyListenerProc inListener,
                                                        void *inClientData) {
    if (inAddress == nullptr || inListener == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    return listener_add((listener){.kind = listener_object,
                                   .object = inObjectID,
                                   .address = *inAddress,
                                   .proc = inListener,
                                   .context = inClientData});
}

SWIPTERM_EXPORT OSStatus AudioObjectRemovePropertyListener(AudioObjectID inObjectID,
                                                           const AudioObjectPropertyAddress *inAddress,
                                                           AudioObjectPropertyListenerProc inListener,
                                                           void *inClientData) {
    if (inAddress == nullptr || inListener == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    return listener_remove((listener){.kind = listener_object,
                                      .object = inObjectID,
                                      .address = *inAddress,
                                      .proc = inListener,
                                      .context = inClientData},
                           false);
}

SWIPTERM_EXPORT OSStatus AudioObjectAddPropertyListenerBlock(AudioObjectID inObjectID,
                                                             const AudioObjectPropertyAddress *inAddress,
                                                             dispatch_queue_t inDispatchQueue,
                                                             AudioObjectPropertyListenerBlock inListener) {
    if (inAddress == nullptr || inListener == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    listener entry = {
        .kind = listener_block,
        .object = inObjectID,
        .address = *inAddress,
        .proc = (const void *)inListener,
        .context = inDispatchQueue,
    };
    entry.block = Block_copy(inListener);
    if (inDispatchQueue != nullptr) {
        dispatch_retain(inDispatchQueue);
        entry.queue = inDispatchQueue;
    }
    OSStatus status = listener_add(entry);
    if (status != noErr) {
        Block_release(entry.block);
        if (inDispatchQueue != nullptr) {
            dispatch_release(inDispatchQueue);
        }
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioObjectRemovePropertyListenerBlock(AudioObjectID inObjectID,
                                                                const AudioObjectPropertyAddress *inAddress,
                                                                dispatch_queue_t inDispatchQueue,
                                                                AudioObjectPropertyListenerBlock inListener) {
    if (inAddress == nullptr || inListener == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    listener entry = {
        .kind = listener_block,
        .object = inObjectID,
        .address = *inAddress,
        .proc = (const void *)inListener,
        .context = inDispatchQueue,
    };
    return listener_remove(entry, false);
}

// MARK: - Properties

SWIPTERM_EXPORT Boolean AudioObjectHasProperty(AudioObjectID inObjectID, const AudioObjectPropertyAddress *inAddress) {
    reply reply;
    if (inAddress == nullptr || !object_read(inObjectID, inAddress, 0, nullptr, nullptr, &reply)) {
        return false;
    }
    if (reply.object != nullptr) {
        CFRelease(reply.object);
    }
    return true;
}

static OSStatus unknown_status(const reply *reply) {
    return reply->status != noErr ? reply->status : kAudioHardwareUnknownPropertyError;
}

SWIPTERM_EXPORT OSStatus AudioObjectIsPropertySettable(AudioObjectID inObjectID,
                                                       const AudioObjectPropertyAddress *inAddress,
                                                       Boolean *outIsSettable) {
    reply reply;
    if (inAddress == nullptr || outIsSettable == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!object_read(inObjectID, inAddress, 0, nullptr, nullptr, &reply)) {
        return unknown_status(&reply);
    }
    if (reply.object != nullptr) {
        CFRelease(reply.object);
    }
    *outIsSettable = reply.settable;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioObjectGetPropertyDataSize(AudioObjectID inObjectID,
                                                        const AudioObjectPropertyAddress *inAddress,
                                                        UInt32 inQualifierDataSize, const void *inQualifierData,
                                                        UInt32 *outDataSize) {
    reply reply;
    if (inAddress == nullptr || outDataSize == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!object_read(inObjectID, inAddress, inQualifierDataSize, inQualifierData, nullptr, &reply)) {
        return unknown_status(&reply);
    }
    if (reply.object != nullptr) {
        CFRelease(reply.object);
    }
    *outDataSize = reply.size;
    return noErr;
}

// Lists are cut to the space there is, and everything else has to fit.
static bool is_list(AudioObjectPropertySelector selector) {
    switch (selector) {
    case kAudioObjectPropertyOwnedObjects:
    case kAudioObjectPropertyControlList:
    case kAudioHardwarePropertyDevices:
    case kAudioDevicePropertyStreams:
    case kAudioDevicePropertyRelatedDevices:
    case kAudioDevicePropertyAvailableNominalSampleRates:
    case kAudioDevicePropertyStreamFormats:
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
    case kAudioStreamPropertyPhysicalFormats:
    case kAudioProcessPropertyDevices:
    case kAudioAggregateDevicePropertyActiveSubDeviceList:
    case kAudioDevicePropertyDeviceName:
    case kAudioDevicePropertyDeviceManufacturer:
        return true;
    default:
        return false;
    }
}

SWIPTERM_EXPORT OSStatus AudioObjectGetPropertyData(AudioObjectID inObjectID,
                                                    const AudioObjectPropertyAddress *inAddress,
                                                    UInt32 inQualifierDataSize, const void *inQualifierData,
                                                    UInt32 *ioDataSize, void *outData) {
    if (inAddress == nullptr || ioDataSize == nullptr || outData == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    reply reply;
    if (!object_read(inObjectID, inAddress, inQualifierDataSize, inQualifierData, outData, &reply)) {
        return unknown_status(&reply);
    }
    OSStatus status = reply.status;
    if (status == noErr && *ioDataSize < reply.size && !is_list(inAddress->mSelector)) {
        status = kAudioHardwareBadPropertySizeError;
    }
    if (status != noErr) {
        if (reply.object != nullptr) {
            CFRelease(reply.object);
        }
        return status;
    }
    *ioDataSize = *ioDataSize < reply.size ? *ioDataSize : reply.size;
    memcpy(outData, reply.data, *ioDataSize);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioObjectSetPropertyData(AudioObjectID inObjectID,
                                                    const AudioObjectPropertyAddress *inAddress,
                                                    UInt32 inQualifierDataSize, const void *inQualifierData,
                                                    UInt32 inDataSize, const void *inData) {
    (void)inQualifierDataSize;
    (void)inQualifierData;
    Boolean settable;
    if (inData == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    OSStatus status = AudioObjectIsPropertySettable(inObjectID, inAddress, &settable);
    if (status != noErr) {
        return status;
    }
    return settable ? object_write(inObjectID, inAddress, inDataSize, inData) : kAudioHardwareIllegalOperationError;
}

SWIPTERM_EXPORT void AudioObjectShow(AudioObjectID inObjectID) {
    reply class;
    if (!object_read(inObjectID, &(AudioObjectPropertyAddress){.mSelector = kAudioObjectPropertyClass}, 0, nullptr,
                     nullptr, &class)) {
        printf("AudioObjectID: %u does not exist\n", (unsigned)inObjectID);
        return;
    }
    UInt32 code = *(const UInt32 *)class.data;
    printf("AudioObjectID:\t\t%u\nAudioClassID:\t\t'%c%c%c%c'\n", (unsigned)inObjectID, code >> 24, code >> 16 & 0xff,
           code >> 8 & 0xff, code & 0xff);
    CFStringRef name = nullptr;
    UInt32 size = sizeof(name);
    if (AudioObjectGetPropertyData(inObjectID, &(AudioObjectPropertyAddress){.mSelector = kAudioObjectPropertyName}, 0,
                                   nullptr, &size, &name) == noErr) {
        char text[256];
        CFStringGetCString(name, text, sizeof(text), kCFStringEncodingUTF8);
        CFRelease(name);
        printf("Name:\t\t\t%s\n", text);
    }
}

SWIPTERM_EXPORT OSStatus AudioHardwareUnload(void) {
    return noErr;
}

// MARK: - The interface before AudioObject

static AudioObjectPropertyAddress device_address(UInt32 channel, Boolean input, AudioDevicePropertyID property) {
    return (AudioObjectPropertyAddress){
        property,
        input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
        channel,
    };
}

static AudioObjectPropertyAddress plain_address(UInt32 channel, AudioObjectPropertySelector property) {
    return (AudioObjectPropertyAddress){property, kAudioObjectPropertyScopeGlobal, channel};
}

static OSStatus property_info(AudioObjectID id, AudioObjectPropertyAddress address, UInt32 *size, Boolean *settable) {
    UInt32 ignored_size;
    Boolean ignored;
    OSStatus status = AudioObjectGetPropertyDataSize(id, &address, 0, nullptr, size != nullptr ? size : &ignored_size);
    return status != noErr ? status
                           : AudioObjectIsPropertySettable(id, &address, settable != nullptr ? settable : &ignored);
}

// These may leave out the buffer to get the size of the data.
static OSStatus property_get(AudioObjectID id, AudioObjectPropertyAddress address, UInt32 *size, void *data) {
    return data == nullptr ? AudioObjectGetPropertyDataSize(id, &address, 0, nullptr, size)
                           : AudioObjectGetPropertyData(id, &address, 0, nullptr, size, data);
}

SWIPTERM_EXPORT OSStatus AudioHardwareAddRunLoopSource(CFRunLoopSourceRef inRunLoopSource) {
    (void)inRunLoopSource;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioHardwareRemoveRunLoopSource(CFRunLoopSourceRef inRunLoopSource) {
    (void)inRunLoopSource;
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioHardwareGetPropertyInfo(AudioHardwarePropertyID inPropertyID, UInt32 *outSize,
                                                      Boolean *outWritable) {
    return property_info(kAudioObjectSystemObject, plain_address(0, inPropertyID), outSize, outWritable);
}

SWIPTERM_EXPORT OSStatus AudioHardwareGetProperty(AudioHardwarePropertyID inPropertyID, UInt32 *ioPropertyDataSize,
                                                  void *outPropertyData) {
    return property_get(kAudioObjectSystemObject, plain_address(0, inPropertyID), ioPropertyDataSize, outPropertyData);
}

SWIPTERM_EXPORT OSStatus AudioHardwareSetProperty(AudioHardwarePropertyID inPropertyID, UInt32 inPropertyDataSize,
                                                  const void *inPropertyData) {
    AudioObjectPropertyAddress address = plain_address(0, inPropertyID);
    return AudioObjectSetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, inPropertyDataSize,
                                      inPropertyData);
}

SWIPTERM_EXPORT OSStatus AudioHardwareAddPropertyListener(AudioHardwarePropertyID inPropertyID,
                                                          AudioHardwarePropertyListenerProc inProc,
                                                          void *inClientData) {
    return listener_add((listener){.kind = listener_hardware,
                                   .object = kAudioObjectSystemObject,
                                   .address = plain_address(0, inPropertyID),
                                   .proc = inProc,
                                   .context = inClientData});
}

SWIPTERM_EXPORT OSStatus AudioHardwareRemovePropertyListener(AudioHardwarePropertyID inPropertyID,
                                                             AudioHardwarePropertyListenerProc inProc) {
    return listener_remove((listener){.kind = listener_hardware,
                                      .object = kAudioObjectSystemObject,
                                      .address = plain_address(0, inPropertyID),
                                      .proc = inProc},
                           true);
}

SWIPTERM_EXPORT OSStatus AudioDeviceGetPropertyInfo(AudioDeviceID inDevice, UInt32 inChannel, Boolean isInput,
                                                    AudioDevicePropertyID inPropertyID, UInt32 *outSize,
                                                    Boolean *outWritable) {
    return property_info(inDevice, device_address(inChannel, isInput, inPropertyID), outSize, outWritable);
}

SWIPTERM_EXPORT OSStatus AudioDeviceGetProperty(AudioDeviceID inDevice, UInt32 inChannel, Boolean isInput,
                                                AudioDevicePropertyID inPropertyID, UInt32 *ioPropertyDataSize,
                                                void *outPropertyData) {
    return property_get(inDevice, device_address(inChannel, isInput, inPropertyID), ioPropertyDataSize,
                        outPropertyData);
}

SWIPTERM_EXPORT OSStatus AudioDeviceSetProperty(AudioDeviceID inDevice, const AudioTimeStamp *inWhen, UInt32 inChannel,
                                                Boolean isInput, AudioDevicePropertyID inPropertyID,
                                                UInt32 inPropertyDataSize, const void *inPropertyData) {
    (void)inWhen;
    AudioObjectPropertyAddress address = device_address(inChannel, isInput, inPropertyID);
    return AudioObjectSetPropertyData(inDevice, &address, 0, nullptr, inPropertyDataSize, inPropertyData);
}

SWIPTERM_EXPORT OSStatus AudioDeviceAddPropertyListener(AudioDeviceID inDevice, UInt32 inChannel, Boolean isInput,
                                                        AudioDevicePropertyID inPropertyID,
                                                        AudioDevicePropertyListenerProc inProc, void *inClientData) {
    return listener_add((listener){.kind = listener_device,
                                   .object = inDevice,
                                   .address = device_address(inChannel, isInput, inPropertyID),
                                   .proc = inProc,
                                   .context = inClientData});
}

SWIPTERM_EXPORT OSStatus AudioDeviceRemovePropertyListener(AudioDeviceID inDevice, UInt32 inChannel, Boolean isInput,
                                                           AudioDevicePropertyID inPropertyID,
                                                           AudioDevicePropertyListenerProc inProc) {
    return listener_remove((listener){.kind = listener_device,
                                      .object = inDevice,
                                      .address = device_address(inChannel, isInput, inPropertyID),
                                      .proc = inProc},
                           true);
}

SWIPTERM_EXPORT OSStatus AudioStreamGetPropertyInfo(AudioStreamID inStream, UInt32 inChannel,
                                                    AudioDevicePropertyID inPropertyID, UInt32 *outSize,
                                                    Boolean *outWritable) {
    return property_info(inStream, plain_address(inChannel, inPropertyID), outSize, outWritable);
}

SWIPTERM_EXPORT OSStatus AudioStreamGetProperty(AudioStreamID inStream, UInt32 inChannel,
                                                AudioDevicePropertyID inPropertyID, UInt32 *ioPropertyDataSize,
                                                void *outPropertyData) {
    return property_get(inStream, plain_address(inChannel, inPropertyID), ioPropertyDataSize, outPropertyData);
}

SWIPTERM_EXPORT OSStatus AudioStreamSetProperty(AudioStreamID inStream, const AudioTimeStamp *inWhen, UInt32 inChannel,
                                                AudioDevicePropertyID inPropertyID, UInt32 inPropertyDataSize,
                                                const void *inPropertyData) {
    (void)inWhen;
    AudioObjectPropertyAddress address = plain_address(inChannel, inPropertyID);
    return AudioObjectSetPropertyData(inStream, &address, 0, nullptr, inPropertyDataSize, inPropertyData);
}

SWIPTERM_EXPORT OSStatus AudioStreamAddPropertyListener(AudioStreamID inStream, UInt32 inChannel,
                                                        AudioDevicePropertyID inPropertyID,
                                                        AudioStreamPropertyListenerProc inProc, void *inClientData) {
    return listener_add((listener){.kind = listener_stream,
                                   .object = inStream,
                                   .address = plain_address(inChannel, inPropertyID),
                                   .proc = inProc,
                                   .context = inClientData});
}

SWIPTERM_EXPORT OSStatus AudioStreamRemovePropertyListener(AudioStreamID inStream, UInt32 inChannel,
                                                           AudioDevicePropertyID inPropertyID,
                                                           AudioStreamPropertyListenerProc inProc) {
    return listener_remove((listener){.kind = listener_stream,
                                      .object = inStream,
                                      .address = plain_address(inChannel, inPropertyID),
                                      .proc = inProc},
                           true);
}
