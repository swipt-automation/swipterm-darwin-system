#include <AudioToolbox/AudioToolbox.h>
#include "cf_file_url.h"

#define HOST_FRAMEWORK "Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox"
#include "host_framework.h"

static OSStatus with_file(CFURLRef url, bool create, OSStatus (^operation)(CFURLRef)) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        if (errno == ENOENT || errno == ENOTDIR) {
            return kAudio_FileNotFoundError;
        }
        if (errno == EACCES || errno == EPERM || errno == EROFS) {
            return kAudio_FilePermissionError;
        }
        return kAudio_ParamError;
    }
    void *creation = create ? creation_begin(target) : nullptr;
    OSStatus status = operation(target);
    swipterm_creation_end(creation);
    CFRelease(target);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioFileOpenURL(CFURLRef url, AudioFilePermissions permissions, AudioFileTypeID hint,
                                         AudioFileID *file) {
    return with_file(url, false, ^OSStatus(CFURLRef target) {
        return HOST(AudioFileOpenURL)(target, permissions, hint, file);
    });
}

SWIPTERM_EXPORT OSStatus AudioFileCreateWithURL(CFURLRef url, AudioFileTypeID type,
                                               const AudioStreamBasicDescription *format, AudioFileFlags flags,
                                               AudioFileID *file) {
    return with_file(url, true, ^OSStatus(CFURLRef target) {
        return HOST(AudioFileCreateWithURL)(target, type, format, flags, file);
    });
}

SWIPTERM_EXPORT OSStatus ExtAudioFileOpenURL(CFURLRef url, ExtAudioFileRef *file) {
    return with_file(url, false, ^OSStatus(CFURLRef target) {
        return HOST(ExtAudioFileOpenURL)(target, file);
    });
}

SWIPTERM_EXPORT OSStatus ExtAudioFileCreateWithURL(CFURLRef url, AudioFileTypeID type,
                                                  const AudioStreamBasicDescription *format,
                                                  const AudioChannelLayout *layout, UInt32 flags,
                                                  ExtAudioFileRef *file) {
    return with_file(url, true, ^OSStatus(CFURLRef target) {
        return HOST(ExtAudioFileCreateWithURL)(target, type, format, layout, flags, file);
    });
}

SWIPTERM_EXPORT OSStatus MusicSequenceFileLoad(MusicSequence sequence, CFURLRef url, MusicSequenceFileTypeID hint,
                                              MusicSequenceLoadFlags flags) {
    return with_file(url, false, ^OSStatus(CFURLRef target) {
        return HOST(MusicSequenceFileLoad)(sequence, target, hint, flags);
    });
}

SWIPTERM_EXPORT OSStatus MusicSequenceFileCreate(MusicSequence sequence, CFURLRef url, MusicSequenceFileTypeID type,
                                                MusicSequenceFileFlags flags, SInt16 resolution) {
    return with_file(url, true, ^OSStatus(CFURLRef target) {
        return HOST(MusicSequenceFileCreate)(sequence, target, type, flags, resolution);
    });
}

SWIPTERM_EXPORT OSStatus CopyNameFromSoundBank(CFURLRef url, CFStringRef *name) {
    return with_file(url, false, ^OSStatus(CFURLRef target) {
        return HOST(CopyNameFromSoundBank)(target, name);
    });
}

SWIPTERM_EXPORT OSStatus CopyInstrumentInfoFromSoundBank(CFURLRef url, CFArrayRef *instruments) {
    return with_file(url, false, ^OSStatus(CFURLRef target) {
        return HOST(CopyInstrumentInfoFromSoundBank)(target, instruments);
    });
}

SWIPTERM_EXPORT OSStatus AudioServicesCreateSystemSoundID(CFURLRef url, SystemSoundID *sound) {
    return with_file(url, false, ^OSStatus(CFURLRef target) {
        return HOST(AudioServicesCreateSystemSoundID)(target, sound);
    });
}
