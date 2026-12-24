// The interfaces of macOS that take an FSRef or were replaced before iOS existed, in terms of their replacements.
#include <AudioToolbox/AudioToolbox.h>
#include <CoreServices/CoreServices.h>
#include <dlfcn.h>
#include <limits.h>
#include "swipterm.h"

#define CARBON_CORE                                                                                                    \
    "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/CarbonCore.framework/Versions/A/"         \
    "CarbonCore"

static void *carbon_function(const char *name) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ library = dlopen(CARBON_CORE, RTLD_LAZY); });
    return library ? dlsym(library, name) : NULL;
}

// The caller releases the result.
static OSStatus copy_url(const FSRef *ref, CFStringRef name, CFURLRef *url) {
    __typeof__(&FSRefMakePath) make_path = carbon_function("FSRefMakePath");
    UInt8 path[PATH_MAX];
    if (!ref || !make_path) {
        return kAudio_ParamError;
    }
    OSStatus status = make_path(ref, path, sizeof(path));
    if (status) {
        return status;
    }
    CFURLRef file = CFURLCreateFromFileSystemRepresentation(NULL, path, (CFIndex)strlen((char *)path), name != NULL);
    if (file && name) {
        CFURLRef child = CFURLCreateCopyAppendingPathComponent(NULL, file, name, false);
        CFRelease(file);
        file = child;
    }
    *url = file;
    return file ? noErr : kAudio_ParamError;
}

static OSStatus make_ref(CFURLRef url, FSRef *ref) {
    __typeof__(&FSPathMakeRef) make = carbon_function("FSPathMakeRef");
    UInt8 path[PATH_MAX];
    if (!make || !CFURLGetFileSystemRepresentation(url, true, path, sizeof(path))) {
        return kAudio_ParamError;
    }
    return make(path, ref, NULL);
}

SWIPTERM_EXPORT OSStatus AudioFileCreate(const FSRef *parent, CFStringRef name, AudioFileTypeID type,
                                         const AudioStreamBasicDescription *format, AudioFileFlags flags,
                                         FSRef *created, AudioFileID *file) {
    CFURLRef url;
    OSStatus status = name ? copy_url(parent, name, &url) : kAudio_ParamError;
    if (status) {
        return status;
    }
    status = AudioFileCreateWithURL(url, type, format, flags, file);
    if (!status && created) {
        status = make_ref(url, created);
        if (status) {
            AudioFileClose(*file);
        }
    }
    CFRelease(url);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioFileInitialize(const FSRef *ref, AudioFileTypeID type,
                                             const AudioStreamBasicDescription *format, AudioFileFlags flags,
                                             AudioFileID *file) {
    CFURLRef url;
    OSStatus status = copy_url(ref, NULL, &url);
    if (!status) {
        status = AudioFileCreateWithURL(url, type, format, flags | kAudioFileFlags_EraseFile, file);
        CFRelease(url);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioFileOpen(const FSRef *ref, AudioFilePermissions permissions, AudioFileTypeID hint,
                                       AudioFileID *file) {
    CFURLRef url;
    OSStatus status = copy_url(ref, NULL, &url);
    if (!status) {
        status = AudioFileOpenURL(url, permissions, hint, file);
        CFRelease(url);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus ExtAudioFileOpen(const FSRef *ref, ExtAudioFileRef *file) {
    CFURLRef url;
    OSStatus status = copy_url(ref, NULL, &url);
    if (!status) {
        status = ExtAudioFileOpenURL(url, file);
        CFRelease(url);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus ExtAudioFileCreateNew(const FSRef *parent, CFStringRef name, AudioFileTypeID type,
                                               const AudioStreamBasicDescription *format,
                                               const AudioChannelLayout *layout, ExtAudioFileRef *file) {
    CFURLRef url;
    OSStatus status = name ? copy_url(parent, name, &url) : kAudio_ParamError;
    if (!status) {
        status = ExtAudioFileCreateWithURL(url, type, format, layout, 0, file);
        CFRelease(url);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus GetNameFromSoundBank(const FSRef *ref, CFStringRef *name) {
    CFURLRef url;
    OSStatus status = copy_url(ref, NULL, &url);
    if (!status) {
        status = CopyNameFromSoundBank(url, name);
        CFRelease(url);
    }
    return status;
}

typedef struct {
    AudioConverterInputDataProc input;
    void *context;
    UInt32 packet_size;
    UInt32 channels;
} byte_source;

static OSStatus read_bytes(AudioConverterRef converter, UInt32 *packets, AudioBufferList *data,
                           AudioStreamPacketDescription **descriptions, void *context) {
    const byte_source *source = context;
    UInt32 size = *packets * source->packet_size;
    void *bytes = NULL;
    OSStatus status = source->input(converter, &size, &bytes, source->context);
    *packets = status ? 0 : size / source->packet_size;
    data->mBuffers[0] = (AudioBuffer){source->channels, status ? 0 : size, bytes};
    if (descriptions) {
        *descriptions = NULL;
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioConverterFillBuffer(AudioConverterRef converter, AudioConverterInputDataProc input,
                                                  void *context, UInt32 *size, void *output) {
    AudioStreamBasicDescription from, to;
    UInt32 length = sizeof(from);
    OSStatus status =
        AudioConverterGetProperty(converter, kAudioConverterCurrentInputStreamDescription, &length, &from);
    if (!status) {
        length = sizeof(to);
        status = AudioConverterGetProperty(converter, kAudioConverterCurrentOutputStreamDescription, &length, &to);
    }
    if (status) {
        return status;
    }
    if (!from.mBytesPerPacket || !to.mBytesPerPacket) {
        return kAudioConverterErr_OperationNotSupported;
    }
    byte_source source = {input, context, from.mBytesPerPacket, from.mChannelsPerFrame};
    AudioBufferList list = {1, {{to.mChannelsPerFrame, *size, output}}};
    UInt32 packets = *size / to.mBytesPerPacket;
    status = AudioConverterFillComplexBuffer(converter, read_bytes, &source, &packets, &list, NULL);
    *size = packets * to.mBytesPerPacket;
    return status;
}

SWIPTERM_EXPORT OSStatus AUGraphNewNode(AUGraph graph, const ComponentDescription *description, UInt32 size,
                                        const void *data, AUNode *node) {
    if (size || data) {
        return kAudio_ParamError;
    }
    return AUGraphAddNode(graph, (const AudioComponentDescription *)description, node);
}

SWIPTERM_EXPORT OSStatus AUGraphGetNodeInfo(AUGraph graph, AUNode node, ComponentDescription *description, UInt32 *size,
                                            void **data, AudioUnit *unit) {
    if (size) {
        *size = 0;
    }
    if (data) {
        *data = NULL;
    }
    return AUGraphNodeInfo(graph, node, (AudioComponentDescription *)description, unit);
}

SWIPTERM_EXPORT OSStatus AUGraphNewNodeSubGraph(AUGraph graph, AUNode *node) {
    return kAudio_UnimplementedError;
}

SWIPTERM_EXPORT OSStatus AUGraphIsNodeSubGraph(const AUGraph graph, AUNode node, Boolean *flag) {
    *flag = false;
    return AUGraphNodeInfo(graph, node, NULL, NULL);
}

SWIPTERM_EXPORT OSStatus AUGraphGetNodeInfoSubGraph(const AUGraph graph, AUNode node, AUGraph *child) {
    OSStatus status = AUGraphNodeInfo(graph, node, NULL, NULL);
    return status ?: kAudio_ParamError;
}

// Copies up to `capacity` connections of `node`, or of the whole graph for `node` 0, and counts all of them.
static OSStatus copy_connections(AUGraph graph, AUNode node, AudioUnitNodeConnection *connections, UInt32 capacity,
                                 UInt32 *count) {
    UInt32 interactions = 0;
    *count = 0;
    OSStatus status = AUGraphGetNumberOfInteractions(graph, &interactions);
    for (UInt32 index = 0; !status && index < interactions; ++index) {
        AUNodeInteraction interaction;
        status = AUGraphGetInteractionInfo(graph, index, &interaction);
        const AudioUnitNodeConnection *connection = &interaction.nodeInteraction.connection;
        if (status || interaction.nodeInteractionType != kAUNodeInteraction_Connection ||
            (node && connection->sourceNode != node && connection->destNode != node)) {
            continue;
        }
        if (*count < capacity) {
            connections[*count] = *connection;
        }
        ++*count;
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AUGraphGetNumberOfConnections(AUGraph graph, UInt32 *count) {
    return copy_connections(graph, 0, NULL, 0, count);
}

SWIPTERM_EXPORT OSStatus AUGraphGetConnectionInfo(AUGraph graph, UInt32 index, AUNode *source, UInt32 *output,
                                                  AUNode *destination, UInt32 *input) {
    UInt32 count;
    OSStatus status = copy_connections(graph, 0, NULL, 0, &count);
    if (status || index >= count) {
        return status ?: kAudio_ParamError;
    }
    AudioUnitNodeConnection *connections = calloc(count, sizeof(*connections));
    status = copy_connections(graph, 0, connections, count, &count);
    if (!status) {
        *source = connections[index].sourceNode;
        *output = connections[index].sourceOutputNumber;
        *destination = connections[index].destNode;
        *input = connections[index].destInputNumber;
    }
    free(connections);
    return status;
}

SWIPTERM_EXPORT OSStatus AUGraphCountNodeConnections(AUGraph graph, AUNode node, UInt32 *count) {
    OSStatus status = AUGraphNodeInfo(graph, node, NULL, NULL);
    return status ?: copy_connections(graph, node, NULL, 0, count);
}

SWIPTERM_EXPORT OSStatus AUGraphGetNodeConnections(AUGraph graph, AUNode node, AudioUnitNodeConnection *connections,
                                                   UInt32 *count) {
    OSStatus status = AUGraphNodeInfo(graph, node, NULL, NULL);
    UInt32 capacity = *count;
    status = status ?: copy_connections(graph, node, connections, capacity, count);
    if (*count > capacity) {
        *count = capacity;
    }
    return status;
}

SWIPTERM_EXPORT OSStatus MusicSequenceLoadSMFWithFlags(MusicSequence sequence, const FSRef *ref,
                                                       MusicSequenceLoadFlags flags) {
    CFURLRef url;
    OSStatus status = copy_url(ref, NULL, &url);
    if (!status) {
        status = MusicSequenceFileLoad(sequence, url, kMusicSequenceFile_MIDIType, flags);
        CFRelease(url);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus MusicSequenceLoadSMFDataWithFlags(MusicSequence sequence, CFDataRef data,
                                                           MusicSequenceLoadFlags flags) {
    return MusicSequenceFileLoadData(sequence, data, kMusicSequenceFile_MIDIType, flags);
}

SWIPTERM_EXPORT OSStatus MusicSequenceSaveMIDIFile(MusicSequence sequence, const FSRef *parent, CFStringRef name,
                                                   UInt16 resolution, UInt32 flags) {
    CFURLRef url;
    OSStatus status = name ? copy_url(parent, name, &url) : kAudio_ParamError;
    if (!status) {
        status = MusicSequenceFileCreate(sequence, url, kMusicSequenceFile_MIDIType, flags, (SInt16)resolution);
        CFRelease(url);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus MusicSequenceSaveSMFData(MusicSequence sequence, CFDataRef *data, UInt16 resolution) {
    return MusicSequenceFileCreateData(sequence, kMusicSequenceFile_MIDIType, 0, (SInt16)resolution, data);
}

SWIPTERM_EXPORT OSStatus NewMusicTrackFrom(MusicTrack source, MusicTimeStamp start, MusicTimeStamp end,
                                           MusicTrack *track) {
    // The new track belongs to no sequence of the caller, who has no way to dispose of it either.
    MusicSequence sequence;
    OSStatus status = NewMusicSequence(&sequence);
    if (status) {
        return status;
    }
    status = MusicSequenceNewTrack(sequence, track);
    status = status ?: MusicTrackCopyInsert(source, start, end, *track, start);
    if (status) {
        DisposeMusicSequence(sequence);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus MusicTrackNewExtendedControlEvent(MusicTrack track, MusicTimeStamp time,
                                                           const ExtendedControlEvent *event) {
    ParameterEvent parameter = {event->controlID, kAudioUnitScope_Group, event->groupID, event->value};
    return MusicTrackNewParameterEvent(track, time, &parameter);
}

SWIPTERM_EXPORT OSStatus MusicDevicePrepareInstrument(MusicDeviceComponent unit, MusicDeviceInstrumentID instrument) {
    return badComponentSelector;
}

SWIPTERM_EXPORT OSStatus MusicDeviceReleaseInstrument(MusicDeviceComponent unit, MusicDeviceInstrumentID instrument) {
    return badComponentSelector;
}

SWIPTERM_EXPORT Boolean AudioHardwareServiceHasProperty(AudioObjectID object,
                                                        const AudioObjectPropertyAddress *address) {
    return AudioObjectHasProperty(object, address);
}

SWIPTERM_EXPORT OSStatus AudioHardwareServiceIsPropertySettable(AudioObjectID object,
                                                                const AudioObjectPropertyAddress *address,
                                                                Boolean *settable) {
    return AudioObjectIsPropertySettable(object, address, settable);
}

SWIPTERM_EXPORT OSStatus AudioHardwareServiceGetPropertyDataSize(AudioObjectID object,
                                                                 const AudioObjectPropertyAddress *address,
                                                                 UInt32 qualifier_size, const void *qualifier,
                                                                 UInt32 *size) {
    return AudioObjectGetPropertyDataSize(object, address, qualifier_size, qualifier, size);
}

SWIPTERM_EXPORT OSStatus AudioHardwareServiceGetPropertyData(AudioObjectID object,
                                                             const AudioObjectPropertyAddress *address,
                                                             UInt32 qualifier_size, const void *qualifier, UInt32 *size,
                                                             void *data) {
    return AudioObjectGetPropertyData(object, address, qualifier_size, qualifier, size, data);
}

SWIPTERM_EXPORT OSStatus AudioHardwareServiceSetPropertyData(AudioObjectID object,
                                                             const AudioObjectPropertyAddress *address,
                                                             UInt32 qualifier_size, const void *qualifier, UInt32 size,
                                                             const void *data) {
    return AudioObjectSetPropertyData(object, address, qualifier_size, qualifier, size, data);
}

SWIPTERM_EXPORT OSStatus AudioHardwareServiceAddPropertyListener(AudioObjectID object,
                                                                 const AudioObjectPropertyAddress *address,
                                                                 AudioObjectPropertyListenerProc listener,
                                                                 void *context) {
    return AudioObjectAddPropertyListener(object, address, listener, context);
}

SWIPTERM_EXPORT OSStatus AudioHardwareServiceRemovePropertyListener(AudioObjectID object,
                                                                    const AudioObjectPropertyAddress *address,
                                                                    AudioObjectPropertyListenerProc listener,
                                                                    void *context) {
    return AudioObjectRemovePropertyListener(object, address, listener, context);
}
