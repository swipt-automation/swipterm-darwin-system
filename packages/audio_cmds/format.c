#include "format.h"

#include <ctype.h>
#include <libkern/OSByteOrder.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool parse_code(const char *text, UInt32 *code) {
    size_t length = strlen(text);
    if (length == 0 || length > 4) {
        return false;
    }
    char characters[4] = {' ', ' ', ' ', ' '};
    memcpy(characters, text, length);
    *code = OSReadBigInt32(characters, 0);
    return true;
}

static bool parse_pcm(const char **text, data_format *format) {
    const char *cursor = *text;
    AudioFormatFlags flags = kAudioFormatFlagIsPacked;
    if (*cursor == '-') {
        flags |= kAudioFormatFlagIsNonInterleaved;
        ++cursor;
    }
    if (strncasecmp(cursor, "BE", 2) == 0 || strncasecmp(cursor, "LE", 2) == 0) {
        format->has_order = true;
        flags |= toupper(*cursor) == 'B' ? kAudioFormatFlagIsBigEndian : 0;
        cursor += 2;
    }
    if (toupper(*cursor) == 'F') {
        flags |= kAudioFormatFlagIsFloat;
        ++cursor;
    } else if (strncasecmp(cursor, "UI", 2) == 0) {
        cursor += 2;
    } else if (toupper(*cursor) == 'I') {
        flags |= kAudioFormatFlagIsSignedInteger;
        ++cursor;
    } else {
        return false;
    }
    char *end;
    unsigned long bits = strtoul(cursor, &end, 10);
    if (end == cursor || (*end && !strchr("@/#", *end)) ||
        (bits != 8 && bits != 16 && bits != 24 && bits != 32 && bits != 64)) {
        return false;
    }
    *text = end;
    format->description.mFormatID = kAudioFormatLinearPCM;
    format->description.mFormatFlags = flags;
    format->description.mBitsPerChannel = (UInt32)bits;
    return true;
}

bool parse_data_format(const char *text, data_format *format) {
    *format = (data_format){};
    if (!parse_pcm(&text, format)) {
        size_t length = strcspn(text, "@/#");
        char code[5] = {};
        if (length > 4) {
            return false;
        }
        memcpy(code, text, length);
        if (!parse_code(code, &format->description.mFormatID)) {
            return false;
        }
        text += length;
    }
    while (*text) {
        char *end;
        char kind = *text++;
        if (kind == '@') {
            format->description.mSampleRate = strtod(text, &end);
        } else if (kind == '/') {
            format->description.mFormatFlags = (UInt32)strtoul(text, &end, 16);
        } else if (kind == '#') {
            format->description.mFramesPerPacket = (UInt32)strtoul(text, &end, 10);
        } else {
            return false;
        }
        if (end == text) {
            return false;
        }
        text = end;
    }
    return true;
}

static void *copy_global(AudioFilePropertyID property, UInt32 specifier_size, void *specifier, UInt32 *size) {
    if (AudioFileGetGlobalInfoSize(property, specifier_size, specifier, size) || *size == 0) {
        *size = 0;
        return nullptr;
    }
    void *data = malloc(*size);
    if (AudioFileGetGlobalInfo(property, specifier_size, specifier, size, data)) {
        free(data);
        *size = 0;
        return nullptr;
    }
    return data;
}

UInt32 *copy_file_types(UInt32 *count) {
    UInt32 size;
    UInt32 *types = copy_global(kAudioFileGlobalInfo_WritableTypes, 0, nullptr, &size);
    *count = size / sizeof(*types);
    return types;
}

UInt32 *copy_data_formats(AudioFileTypeID type, UInt32 *count) {
    UInt32 size;
    UInt32 *formats = copy_global(kAudioFileGlobalInfo_AvailableFormatIDs, sizeof(type), &type, &size);
    *count = size / sizeof(*formats);
    return formats;
}

AudioStreamBasicDescription *copy_descriptions(AudioFileTypeID type, UInt32 format, UInt32 *count) {
    AudioFileTypeAndFormatID specifier = {type, format};
    UInt32 size;
    AudioStreamBasicDescription *descriptions =
        copy_global(kAudioFileGlobalInfo_AvailableStreamDescriptionsForFormat, sizeof(specifier), &specifier, &size);
    *count = size / sizeof(*descriptions);
    return descriptions;
}

void file_type_name(AudioFileTypeID type, char *name, size_t size) {
    CFStringRef string = nullptr;
    UInt32 length = sizeof(string);
    name[0] = '\0';
    if (!AudioFileGetGlobalInfo(kAudioFileGlobalInfo_FileTypeName, sizeof(type), &type, &length, &string) && string) {
        CFStringGetCString(string, name, (CFIndex)size, kCFStringEncodingUTF8);
        CFRelease(string);
    }
}

void file_type_extensions(AudioFileTypeID type, const char *separator, char *extensions, size_t size) {
    CFArrayRef array = nullptr;
    UInt32 length = sizeof(array);
    extensions[0] = '\0';
    if (AudioFileGetGlobalInfo(kAudioFileGlobalInfo_ExtensionsForType, sizeof(type), &type, &length, &array) ||
        !array) {
        return;
    }
    for (CFIndex index = 0; index < CFArrayGetCount(array); ++index) {
        char extension[16];
        if (index && !separator) {
            break;
        }
        CFStringGetCString(CFArrayGetValueAtIndex(array, index), extension, sizeof(extension), kCFStringEncodingUTF8);
        strlcat(extensions, index ? separator : "", size);
        strlcat(extensions, ".", size);
        strlcat(extensions, extension, size);
    }
    CFRelease(array);
}

static bool is_pcm(const data_format *format) {
    return format && format->description.mFormatID == kAudioFormatLinearPCM;
}

// Whether the file type holds the PCM, in the byte order it names, and if so in which.
static bool pcm_order(AudioFileTypeID type, const data_format *format, bool *big) {
    UInt32 count;
    AudioStreamBasicDescription *available = copy_descriptions(type, kAudioFormatLinearPCM, &count);
    const AudioStreamBasicDescription *wanted = &format->description;
    AudioFormatFlags sample = kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger;
    AudioFormatFlags order = wanted->mBitsPerChannel == 8 ? 0 : kAudioFormatFlagIsBigEndian;
    bool found = false;
    for (UInt32 index = 0; index < count && !found; ++index) {
        const AudioStreamBasicDescription *candidate = &available[index];
        found = candidate->mBitsPerChannel == wanted->mBitsPerChannel &&
                (candidate->mFormatFlags & sample) == (wanted->mFormatFlags & sample) &&
                (!format->has_order || (candidate->mFormatFlags & order) == (wanted->mFormatFlags & order));
        *big = found && (candidate->mFormatFlags & order);
    }
    free(available);
    return found;
}

AudioFileTypeID type_for_path(const char *path, const data_format *format) {
    const char *dot = strrchr(path, '.');
    if (!dot || strchr(dot, '/')) {
        return 0;
    }
    CFStringRef extension = CFStringCreateWithCString(nullptr, dot + 1, kCFStringEncodingUTF8);
    UInt32 size;
    AudioFileTypeID *types =
        copy_global(kAudioFileGlobalInfo_TypesForExtension, sizeof(extension), (void *)&extension, &size);
    CFRelease(extension);
    // Several types share an extension. The older ones hold less, and are what other programs expect.
    static const AudioFileTypeID preferred[] = {kAudioFileWAVEType, kAudioFileAIFFType, kAudioFileAIFCType};
    AudioFileTypeID type = size ? types[0] : 0;
    for (size_t choice = 0; choice < sizeof(preferred) / sizeof(*preferred); ++choice) {
        for (UInt32 index = 0; index < size / sizeof(*types); ++index) {
            bool big;
            if (types[index] == preferred[choice] &&
                (types[index] != kAudioFileAIFFType || !format || !format->description.mFormatID ||
                 (is_pcm(format) && pcm_order(types[index], format, &big)))) {
                type = types[index];
                choice = sizeof(preferred) / sizeof(*preferred);
                break;
            }
        }
    }
    free(types);
    return type;
}

OSStatus resolve_data_format(AudioFileTypeID type, const data_format *format, const AudioStreamBasicDescription *source,
                             UInt32 source_depth, AudioStreamBasicDescription *result) {
    data_format wanted = *format;
    AudioStreamBasicDescription *description = &wanted.description;
    if (!description->mFormatID) {
        UInt32 count;
        UInt32 *formats = copy_data_formats(type, &count);
        description->mFormatID = count ? formats[0] : 0;
        for (UInt32 index = 0; index < count; ++index) {
            if (formats[index] == kAudioFormatMPEG4AAC ||
                (formats[index] == kAudioFormatLinearPCM && type != kAudioFileM4AType && type != kAudioFileMPEG4Type)) {
                description->mFormatID = formats[index];
                break;
            }
        }
        free(formats);
        if (is_pcm(&wanted)) {
            description->mBitsPerChannel = 16;
            description->mFormatFlags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsSignedInteger;
        }
    }
    description->mSampleRate = description->mSampleRate ?: source->mSampleRate;
    description->mChannelsPerFrame = description->mChannelsPerFrame ?: source->mChannelsPerFrame;
    if (!is_pcm(&wanted)) {
        bool lossless =
            description->mFormatID == kAudioFormatAppleLossless || description->mFormatID == kAudioFormatFLAC;
        if (lossless && !description->mFormatFlags) {
            description->mFormatFlags = source_depth <= 16   ? kAppleLosslessFormatFlag_16BitSourceData
                                        : source_depth <= 20 ? kAppleLosslessFormatFlag_20BitSourceData
                                        : source_depth <= 24 ? kAppleLosslessFormatFlag_24BitSourceData
                                                             : kAppleLosslessFormatFlag_32BitSourceData;
        }
        if (description->mFormatID == kAudioFormatOpus && !description->mFramesPerPacket) {
            description->mFramesPerPacket = (UInt32)(description->mSampleRate / 50);
        }
        UInt32 size = sizeof(*description);
        OSStatus status = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, description);
        *result = *description;
        return status;
    }
    bool big;
    if (!pcm_order(type, &wanted, &big)) {
        return kAudioFileUnsupportedDataFormatError;
    }
    if (!wanted.has_order && big) {
        description->mFormatFlags |= kAudioFormatFlagIsBigEndian;
    }
    bool interleaved = !(description->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    description->mBytesPerFrame = description->mBitsPerChannel / 8 * (interleaved ? description->mChannelsPerFrame : 1);
    description->mFramesPerPacket = 1;
    description->mBytesPerPacket = description->mBytesPerFrame;
    *result = *description;
    return noErr;
}

code_text code_name(UInt32 code) {
    code_text name = {};
    char characters[4];
    OSWriteBigInt32(characters, 0, code);
    for (int index = 0; index < 4; ++index) {
        unsigned char character = (unsigned char)characters[index];
        size_t used = strlen(name.text);
        snprintf(name.text + used, sizeof(name.text) - used, isprint(character) ? "%c" : "\\x%02x", character);
    }
    return name;
}

code_text status_name(OSStatus status) {
    code_text name = {};
    char code[4];
    OSWriteBigInt32(code, 0, status);
    bool printable = true;
    for (int index = 0; index < 4; ++index) {
        printable = printable && isprint((unsigned char)code[index]);
    }
    if (printable) {
        snprintf(name.text, sizeof(name.text), "'%.4s'", code);
    } else {
        snprintf(name.text, sizeof(name.text), "%d", (int)status);
    }
    return name;
}

void name_pcm(const AudioStreamBasicDescription *format, char *text, size_t size) {
    AudioFormatFlags flags = format->mFormatFlags;
    snprintf(text, size, "%s%s%u",
             format->mBitsPerChannel <= 8          ? ""
             : flags & kAudioFormatFlagIsBigEndian ? "BE"
                                                   : "LE",
             flags & kAudioFormatFlagIsFloat           ? "F"
             : flags & kAudioFormatFlagIsSignedInteger ? "I"
                                                       : "UI",
             format->mBitsPerChannel);
}

void describe_format(const AudioStreamBasicDescription *format, char *text, size_t size) {
    int used = snprintf(text, size, "%3u ch, %6.0f Hz, ", format->mChannelsPerFrame, format->mSampleRate);
    text += used;
    size -= (size_t)used;
    AudioFormatFlags flags = format->mFormatFlags;
    code_text name = code_name(format->mFormatID);
    if (format->mFormatID == kAudioFormatLinearPCM) {
        bool native = (flags & kAudioFormatFlagIsBigEndian) == kAudioFormatFlagsNativeEndian;
        bool packed = flags & kAudioFormatFlagIsPacked;
        bool deinterleaved = flags & kAudioFormatFlagIsNonInterleaved;
        const char *layout = format->mChannelsPerFrame < 2 ? "" : deinterleaved ? ", deinterleaved" : ", interleaved";
        if (native && packed && flags & kAudioFormatFlagIsFloat) {
            snprintf(text, size, "Float%u%s", format->mBitsPerChannel, layout);
        } else if (native && packed && flags & kAudioFormatFlagIsSignedInteger &&
                   (format->mBitsPerChannel == 16 || format->mBitsPerChannel == 32)) {
            snprintf(text, size, "Int%u%s", format->mBitsPerChannel, layout);
        } else {
            snprintf(text, size, "%s (0x%08X) %u-bit%s%s%s%s", name.text, flags, format->mBitsPerChannel,
                     format->mBitsPerChannel <= 8          ? ""
                     : flags & kAudioFormatFlagIsBigEndian ? " big-endian"
                                                           : " little-endian",
                     flags & kAudioFormatFlagIsFloat           ? ""
                     : flags & kAudioFormatFlagIsSignedInteger ? " signed"
                                                               : " unsigned",
                     flags & kAudioFormatFlagIsFloat ? " floating-point" : " integer",
                     deinterleaved ? ", deinterleaved" : "");
        }
    } else if (format->mFormatID == kAudioFormatAppleLossless || format->mFormatID == kAudioFormatFLAC) {
        static const UInt32 depths[] = {0, 16, 20, 24, 32};
        UInt32 depth = flags < sizeof(depths) / sizeof(*depths) ? depths[flags] : 0;
        char source[32] = "from UNKNOWN source";
        if (depth) {
            snprintf(source, sizeof(source), "from %u-bit source", depth);
        }
        snprintf(text, size, "%s (0x%08X) %s, %u frames/packet", name.text, flags, source, format->mFramesPerPacket);
    } else {
        snprintf(text, size, "%s (0x%08X) %u bits/channel, %u bytes/packet, %u frames/packet, %u bytes/frame",
                 name.text, flags, format->mBitsPerChannel, format->mBytesPerPacket, format->mFramesPerPacket,
                 format->mBytesPerFrame);
    }
}
