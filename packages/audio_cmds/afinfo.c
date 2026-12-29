#include <getopt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "format.h"

static const char usage[] =
    "\t Audio File Info\n\t Specify -h (-help) for command options\n\n"
    "Usage:\nafinfo [option...] audio_file(s)\n\n"
    "Options: (may appear before or after arguments)\n"
    "  {-h --help}\n    print help\n"
    "  {-b --brief}\n    print a brief (one line) description of the audio file\n"
    "  {-r --real}\n    get the estimated duration after obtaining the real packet count\n"
    "  { -i --info }\n      print contents of the InfoDictionary\n"
    "  { -u --userprop } 4-cc\n"
    "      find and print a property or user data property (as hex string) [does not print to xml]\n"
    "  { -c --chunkdata } 4-cc\n      find and print a chunk (as hex string) [does not print to xml]\n"
    "  { -x --xml }\n      print output in xml format\n"
    "  { --warnings }\n"
    "      print warnings if any (by default warnings are not printed in non-xml output mode)\n";

static bool brief, real, info, xml, warnings;
static UInt32 user_property, chunk;

typedef struct {
    AudioFileID file;
    const char *path;
    AudioFileTypeID type;
    AudioStreamBasicDescription format;
    double duration;
    UInt64 bytes;
    UInt64 packets;
    UInt32 bit_rate;
    UInt32 packet_bound;
    UInt32 packet_size;
    SInt64 offset;
    UInt32 optimized;
    SInt32 source_depth;
    bool has_table;
    AudioFilePacketTableInfo table;
} audio_info;

static bool get(AudioFileID file, AudioFilePropertyID property, void *value, UInt32 size) {
    OSStatus status = AudioFileGetProperty(file, property, &size, value);
    if (status && warnings) {
        fprintf(stderr, "Warning: AudioFileGetProperty '%s' failed (%s)\n", code_name(property).text,
                status_name(status).text);
    }
    return status == noErr;
}

static void *copy(AudioFileID file, AudioFilePropertyID property, UInt32 *size) {
    if (AudioFileGetPropertyInfo(file, property, size, nullptr) || *size == 0) {
        return nullptr;
    }
    void *data = malloc(*size);
    if (AudioFileGetProperty(file, property, size, data)) {
        free(data);
        return nullptr;
    }
    return data;
}

static bool layout_name(const AudioChannelLayout *layout, UInt32 size, char *name, size_t capacity) {
    CFStringRef string = nullptr;
    UInt32 length = sizeof(string);
    if (!layout || AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutName, size, layout, &length, &string) ||
        !string) {
        return false;
    }
    CFStringGetCString(string, name, (CFIndex)capacity, kCFStringEncodingUTF8);
    CFRelease(string);
    return true;
}

static void print_hex(const char *kind, UInt32 code, const UInt8 *data, UInt32 size) {
    printf("%s '%s', %u bytes:\n", kind, code_name(code).text, size);
    for (UInt32 index = 0; index < size; ++index) {
        printf("%02x%s", data[index], index % 32 == 31 || index + 1 == size ? "\n" : index % 4 == 3 ? " " : "");
    }
}

static void print_user_data(AudioFileID file, UInt32 code) {
    UInt32 size = 0;
    if (AudioFileGetUserDataSize(file, code, 0, &size)) {
        printf("no chunk '%s'\n", code_name(code).text);
        return;
    }
    UInt8 *data = malloc(size);
    if (!AudioFileGetUserData(file, code, 0, &size, data)) {
        print_hex("chunk", code, data, size);
    }
    free(data);
}

static void print_dictionary(AudioFileID file) {
    CFDictionaryRef dictionary = nullptr;
    if (!get(file, kAudioFilePropertyInfoDictionary, &dictionary, sizeof(dictionary)) || !dictionary) {
        return;
    }
    CFIndex count = CFDictionaryGetCount(dictionary);
    const void *keys[count + 1], *values[count + 1];
    CFDictionaryGetKeysAndValues(dictionary, keys, values);
    printf("info dictionary:\n");
    for (CFIndex index = 0; index < count; ++index) {
        char key[256];
        char value[4096];
        CFStringRef description = CFStringCreateWithFormat(nullptr, nullptr, CFSTR("%@"), values[index]);
        CFStringGetCString(keys[index], key, sizeof(key), kCFStringEncodingUTF8);
        CFStringGetCString(description, value, sizeof(value), kCFStringEncodingUTF8);
        CFRelease(description);
        printf("    %-32s : \"%s\"\n", key, value);
    }
    putchar('\n');
    CFRelease(dictionary);
}

static const char *source_depth(SInt32 depth, char *text, size_t size) {
    snprintf(text, size, "%s%d", depth < 0 ? "F" : "I", abs(depth));
    return text;
}

static void print_text(const audio_info *audio) {
    char text[256];
    describe_format(&audio->format, text, sizeof(text));
    if (brief) {
        printf("%s, %s, Num Tracks:     1\n----\n%.3f sec, format: %s\n", audio->path, code_name(audio->type).text,
               audio->duration, text);
        return;
    }
    printf("File:           %s\nFile type ID:   %s\nNum Tracks:     1\n----\n", audio->path,
           code_name(audio->type).text);
    printf("Data format:     %s\n", text + 2);
    UInt32 size = 0;
    AudioChannelLayout *layout = copy(audio->file, kAudioFilePropertyChannelLayout, &size);
    if (layout_name(layout, size, text, sizeof(text))) {
        printf("Channel layout: %s\n", text);
    } else {
        printf("                no channel layout.\n");
    }
    free(layout);
    if (!real) {
        printf("estimated duration: %.6f sec\n", audio->duration);
    }
    printf("audio bytes: %llu\naudio packets: %llu\n", audio->bytes, audio->packets);
    if (real) {
        printf("estimated duration: %.3f sec\n", audio->duration);
    }
    printf("bit rate: %u bits per second\npacket size upper bound: %u\nmaximum packet size: %u\n", audio->bit_rate,
           audio->packet_bound, audio->packet_size);
    printf("audio data file offset: %lld\n%soptimized\n", audio->offset, audio->optimized ? "" : "not ");
    if (audio->has_table) {
        const AudioFilePacketTableInfo *table = &audio->table;
        printf("audio %lld valid frames + %d priming + %d remainder = %lld\n", table->mNumberValidFrames,
               table->mPrimingFrames, table->mRemainderFrames,
               table->mNumberValidFrames + table->mPrimingFrames + table->mRemainderFrames);
    }
    if (audio->source_depth) {
        printf("source bit depth: %s\n", source_depth(audio->source_depth, text, sizeof(text)));
    }
    // Only the layers of AAC have several formats.
    bool layered = audio->format.mFormatID >> 8 == kAudioFormatMPEG4AAC >> 8;
    AudioFormatListItem *formats = layered ? copy(audio->file, kAudioFilePropertyFormatList, &size) : nullptr;
    if (formats) {
        printf("format list:\n");
        for (UInt32 index = 0; index < size / sizeof(*formats); ++index) {
            describe_format(&formats[index].mASBD, text, sizeof(text));
            printf("[%2u] format:\t%s\n", index, text);
            AudioChannelLayout tag = {.mChannelLayoutTag = formats[index].mChannelLayoutTag};
            if (layout_name(&tag, sizeof(tag), text, sizeof(text))) {
                printf("Channel layout: %s\n", text);
            }
        }
        free(formats);
    }
    if (info) {
        print_dictionary(audio->file);
    }
    if (user_property) {
        UInt8 *data = copy(audio->file, user_property, &size);
        if (data) {
            print_hex("property", user_property, data, size);
            free(data);
        } else {
            print_user_data(audio->file, user_property);
        }
    }
    if (chunk) {
        print_user_data(audio->file, chunk);
    }
    printf("----\n");
}

static void print_escaped(const char *text) {
    for (; *text; ++text) {
        switch (*text) {
        case '&':
            fputs("&amp;", stdout);
            break;
        case '<':
            fputs("&lt;", stdout);
            break;
        case '>':
            fputs("&gt;", stdout);
            break;
        default:
            putchar(*text);
        }
    }
}

static void print_xml_format(const AudioStreamBasicDescription *format, const char *layout, const char *indent) {
    printf("%s<num_channels>%u</num_channels>\n", indent, format->mChannelsPerFrame);
    printf("%s<channel_layout>", indent);
    print_escaped(layout);
    printf("</channel_layout>\n%s<sample_rate units=\"Hz\">%.0f</sample_rate>\n", indent, format->mSampleRate);
    printf("%s<format_type>%s</format_type>\n", indent, code_name(format->mFormatID).text);
    printf("%s<format_flags>0x%08X</format_flags>\n", indent, format->mFormatFlags);
    printf("%s<bit_depth units=\"bits\">%u</bit_depth>\n", indent, format->mBitsPerChannel);
    printf("%s<bytes_per_packet>%u</bytes_per_packet>\n", indent, format->mBytesPerPacket);
    printf("%s<frames_per_packet>%u</frames_per_packet>\n", indent, format->mFramesPerPacket);
    printf("%s<bytes_per_frame>%u</bytes_per_frame>\n", indent, format->mBytesPerFrame);
}

static void print_xml(const audio_info *audio, int index) {
    static const char track[] = "\t\t\t\t";
    char layout_text[256] = "NA";
    UInt32 size = 0;
    AudioChannelLayout *layout = copy(audio->file, kAudioFilePropertyChannelLayout, &size);
    layout_name(layout, size, layout_text, sizeof(layout_text));
    free(layout);
    UInt32 restricted = 0;
    get(audio->file, kAudioFilePropertyRestrictsRandomAccess, &restricted, sizeof(restricted));

    printf("\t<audio_file audio_file_id=\"%d\">\n\t\t<file_name>", index);
    print_escaped(audio->path);
    printf("</file_name>\n\t\t<file_type>'%s'</file_type>\n\t\t<tracks>\n\t\t\t<track track_id=\"1\">\n",
           code_name(audio->type).text);
    print_xml_format(&audio->format, layout_text, track);
    printf("%s<audio_bytes units=\"bytes\">%llu</audio_bytes>\n", track, audio->bytes);
    printf("%s<audio_packets>%llu</audio_packets>\n", track, audio->packets);
    printf("%s<restricts_random_access>%s</restricts_random_access>\n", track, restricted ? "true" : "false");
    printf("%s<duration units=\"sec\">%.6f</duration>\n", track, audio->duration);
    printf("%s<bit_rate units=\"bps\">%u</bit_rate>\n", track, audio->bit_rate);
    printf("%s<max_packet_size_bound units=\"bytes\">%u</max_packet_size_bound>\n", track, audio->packet_bound);
    printf("%s<max_packet_size units=\"bytes\">%u</max_packet_size>\n", track, audio->packet_size);
    printf("%s<data_offset units=\"bytes\">%lld</data_offset>\n", track, audio->offset);
    printf("%s<optimized>%s</optimized>\n", track, audio->optimized ? "true" : "false");
    if (audio->has_table) {
        const AudioFilePacketTableInfo *table = &audio->table;
        printf("%s<packet_table_info>\n", track);
        printf("%s\t<total_frames>%lld</total_frames>\n", track,
               table->mNumberValidFrames + table->mPrimingFrames + table->mRemainderFrames);
        printf("%s\t<valid_frames>%lld</valid_frames>\n", track, table->mNumberValidFrames);
        printf("%s\t<priming_frames>%d</priming_frames>\n", track, table->mPrimingFrames);
        printf("%s\t<remainder_frames>%d</remainder_frames>\n", track, table->mRemainderFrames);
        printf("%s</packet_table_info>\n", track);
    }
    if (audio->source_depth) {
        printf("%s<source_info>\n%s\t<data_type>%s</data_type>\n%s\t<bit_depth>%d</bit_depth>\n%s</source_info>\n",
               track, track, audio->source_depth < 0 ? "float" : "integer", track, abs(audio->source_depth), track);
    }
    AudioFormatListItem *formats = copy(audio->file, kAudioFilePropertyFormatList, &size);
    if (formats) {
        printf("%s<format_list>\n", track);
        for (UInt32 item = 0; item < size / sizeof(*formats); ++item) {
            char name[256] = "NA";
            AudioChannelLayout tag = {.mChannelLayoutTag = formats[item].mChannelLayoutTag};
            layout_name(&tag, sizeof(tag), name, sizeof(name));
            printf("%s\t<format format_id=\"%u\">\n", track, item);
            print_xml_format(&formats[item].mASBD, name, "\t\t\t\t\t\t");
            printf("%s\t</format>\n", track);
        }
        printf("%s</format_list>\n", track);
        free(formats);
    }
    printf("%s<alerts>\n%s</alerts>\n\t\t\t</track>\n\t\t</tracks>\n\t\t<alerts>\n\t\t</alerts>\n\t</audio_file>\n",
           track, track);
}

static bool inspect(const char *path, int index) {
    audio_info audio = {.path = path};
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8 *)path, (CFIndex)strlen(path), false);
    OSStatus status = AudioFileOpenURL(url, kAudioFileReadPermission, 0, &audio.file);
    CFRelease(url);
    if (status) {
        fprintf(stderr, "Fail: AudioFileOpenURL failed\nFile:           %s\n", path);
        return false;
    }
    AudioFileID file = audio.file;
    get(file, kAudioFilePropertyFileFormat, &audio.type, sizeof(audio.type));
    get(file, kAudioFilePropertyDataFormat, &audio.format, sizeof(audio.format));
    get(file, kAudioFilePropertyAudioDataByteCount, &audio.bytes, sizeof(audio.bytes));
    if (real || !brief) {
        get(file, kAudioFilePropertyAudioDataPacketCount, &audio.packets, sizeof(audio.packets));
    }
    get(file, kAudioFilePropertyEstimatedDuration, &audio.duration, sizeof(audio.duration));
    get(file, kAudioFilePropertyBitRate, &audio.bit_rate, sizeof(audio.bit_rate));
    get(file, kAudioFilePropertyPacketSizeUpperBound, &audio.packet_bound, sizeof(audio.packet_bound));
    get(file, kAudioFilePropertyMaximumPacketSize, &audio.packet_size, sizeof(audio.packet_size));
    get(file, kAudioFilePropertyDataOffset, &audio.offset, sizeof(audio.offset));
    get(file, kAudioFilePropertyIsOptimized, &audio.optimized, sizeof(audio.optimized));
    get(file, kAudioFilePropertySourceBitDepth, &audio.source_depth, sizeof(audio.source_depth));
    audio.has_table = get(file, kAudioFilePropertyPacketTableInfo, &audio.table, sizeof(audio.table));
    if (xml) {
        print_xml(&audio, index);
    } else {
        print_text(&audio);
    }
    AudioFileClose(file);
    return true;
}

int main(int argc, char **argv) {
    static const struct option options[] = {
        {"help", no_argument, nullptr, 'h'},
        {"brief", no_argument, nullptr, 'b'},
        {"real", no_argument, nullptr, 'r'},
        {"leaks", no_argument, nullptr, 'l'},
        {"info", no_argument, nullptr, 'i'},
        {"userprop", required_argument, nullptr, 'u'},
        {"chunkdata", required_argument, nullptr, 'c'},
        {"xml", no_argument, nullptr, 'x'},
        {"warnings", no_argument, nullptr, 'w'},
        {},
    };
    for (int option; (option = getopt_long_only(argc, argv, "hbriu:c:x", options, nullptr)) != -1;) {
        switch (option) {
        case 'h':
            fputs(usage, stdout);
            return 0;
        case 'b':
            brief = true;
            break;
        case 'r':
            real = true;
            break;
        case 'i':
            info = true;
            break;
        case 'x':
            xml = true;
            break;
        case 'w':
            warnings = true;
            break;
        case 'l':
            break;
        case 'u':
        case 'c':
            if (!parse_code(optarg, option == 'u' ? &user_property : &chunk)) {
                fprintf(stderr, "Error: '%s' is not a four-character code\n", optarg);
                return 1;
            }
            break;
        default:
            fputs(usage, stderr);
            return 1;
        }
    }
    if (optind == argc) {
        fputs(usage, stderr);
        return 1;
    }
    if (xml) {
        printf("<?xml version=\"1.0\" encoding=\"UTF8\"?>\n"
               "<audio_info xmlns=\"http://apple.com/core_audio/audio_info\">\n");
    }
    bool succeeded = true;
    for (int index = optind; index < argc; ++index) {
        succeeded = inspect(argv[index], index - optind) && succeeded;
    }
    if (xml) {
        printf("</audio_info>\n");
    }
    return succeeded ? 0 : 1;
}
