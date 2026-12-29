#include <libgen.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "format.h"

static const char usage[] =
    "\n    Audio File Convert\n    Specify -h (-help) for command options\n\n"
    "Usage:\nafconvert [option...] input_file [output_file]\n"
    "    Options may appear before or after the direct arguments. If output_file\n"
    "    is not specified, a name is generated programmatically and the file\n"
    "    is written into the same directory as input_file.\n"
    "afconvert input_file [-o output_file [option...]]...\n"
    "    Output file options apply to the previous output_file. Other options\n    may appear anywhere.\n";

static const char help[] =
    "\nGeneral options:\n"
    "    { -d | --data } data_format[@sample_rate][/format_flags][#frames_per_packet]\n"
    "        [-][BE|LE]{F|[U]I}{8|16|24|32|64}          (PCM)\n            e.g.   BEI16   F32@44100\n"
    "        or a data format appropriate to file format (see -hf)\n"
    "        format_flags: hex digits, e.g. '80'\n"
    "        Frames per packet can be specified for some encoders, e.g.: samr#12\n"
    "        A format of \"0\" specifies the same format as the source file,\n"
    "            with packets copied exactly.\n"
    "        A format of \"N\" specifies the destination format should be the\n"
    "            native format of the lossless encoded source file (alac, FLAC only)\n"
    "    { -c | --channels } number_of_channels\n        add/remove channels without regard to order\n"
    "    { -m | --channelmap } list of input channels in output\n"
    "        channel number starts at zero. -1 makes a silent output channel.\n"
    "        For example, to reverse a stereo stream: -m 1 0\n"
    "    { -l | --channellayout } layout_tag\n"
    "        layout_tag: number of a constant from CoreAudioTypes.h, or one of Mono, Stereo, Quadraphonic,\n"
    "        MPEG_5_1_A, MPEG_5_1_C, MPEG_7_1_A, AAC_5_1, AAC_7_1\n"
    "    { -b | --bitrate } total_bit_rate_bps\n"
    "    { -q | --quality } codec_quality\n        codec_quality: 0-127\n"
    "    { -r | --src-quality } src_quality\n"
    "        src_quality (sample rate converter quality): 0-127 (default is 127)\n"
    "    { --src-complexity } src_complexity\n        line, norm, bats, minp\n"
    "    { -s | --strategy } strategy\n"
    "        0 for CBR, 1 for ABR, 2 for VBR_constrained, 3 for VBR\n"
    "    --prime-method method\n        decode priming method (see AudioConverter.h)\n"
    "    --no-filler\n        don't page-align audio data in the output file\n"
    "    --codec-manuf codec_manuf\n"
    "    --dither algorithm\n        algorithm: 1-2\n"
    "    --mix\n        enable channel downmixing\n"
    "    { -u | --userproperty } property value\n"
    "        set an arbitrary AudioConverter property to a given value\n"
    "\nInput file options:\n"
    "    --read-track track_index\n"
    "    --offset number_of_frames\n"
    "\nOutput file options:\n"
    "    -o filename\n        specify an (additional) output file.\n"
    "    { -f | --file } file_format\n        use -hf for a complete list of supported file/data formats\n"
    "\nOther options:\n    { -v | --verbose }\n        print progress verbosely\n"
    "\nHelp options:\n    { -hf | --help-formats }\n        print a list of supported file/data formats\n"
    "    { -h | --help }\n        print this help\n";

typedef struct {
    UInt32 property;
    UInt32 value;
} converter_property;

typedef struct {
    const char *path;
    AudioFileTypeID type;
    data_format format;
    bool has_format;
    bool copies_packets;
    bool native;
    UInt32 channels;
    AudioChannelLayoutTag layout;
    UInt32 bit_rate;
    SInt32 quality;
    SInt32 strategy;
    bool no_filler;
} output_options;

typedef struct {
    const char *input;
    output_options outputs[16];
    UInt32 output_count;
    SInt32 map[64];
    UInt32 map_count;
    UInt32 rate_quality;
    UInt32 rate_complexity;
    SInt32 prime_method;
    UInt32 dither;
    UInt32 manufacturer;
    converter_property properties[16];
    UInt32 property_count;
    SInt32 track;
    SInt64 offset;
    bool mixes;
    bool verbose;
} arguments;

[[noreturn, gnu::format(printf, 1, 2)]] static void fail(const char *format, ...) {
    va_list values;
    va_start(values, format);
    fputs("Error: ", stderr);
    vfprintf(stderr, format, values);
    fputc('\n', stderr);
    va_end(values);
    exit(1);
}

static void check(OSStatus status, const char *operation) {
    if (status) {
        fail("%s failed (%s)", operation, status_name(status).text);
    }
}

[[noreturn]] static void misuse(const char *message, const char *argument) {
    fprintf(stderr, "%s%s\n%s", message, argument, usage);
    exit(2);
}

static void print_formats(void) {
    UInt32 type_count;
    UInt32 *types = copy_file_types(&type_count);
    puts("Audio file and data formats:");
    for (UInt32 index = 0; index < type_count; ++index) {
        char name[128], extensions[128];
        file_type_name(types[index], name, sizeof(name));
        file_type_extensions(types[index], ", ", extensions, sizeof(extensions));
        printf("    '%s' = %s (%s)\n               data_formats: ", code_name(types[index]).text, name, extensions);
        UInt32 format_count;
        UInt32 *formats = copy_data_formats(types[index], &format_count);
        int column = 0;
        for (UInt32 format = 0; format < format_count; ++format) {
            UInt32 count = 1;
            AudioStreamBasicDescription *descriptions = nullptr;
            if (formats[format] == kAudioFormatLinearPCM) {
                descriptions = copy_descriptions(types[index], formats[format], &count);
            }
            for (UInt32 item = 0; item < count; ++item) {
                char text[32];
                if (descriptions) {
                    name_pcm(&descriptions[item], text, sizeof(text));
                } else {
                    snprintf(text, sizeof(text), "'%s'", code_name(formats[format]).text);
                }
                if (column + (int)strlen(text) > 48) {
                    printf("\n                             ");
                    column = 0;
                }
                column += printf("%s ", text);
            }
            free(descriptions);
        }
        putchar('\n');
        free(formats);
    }
    free(types);
}

static AudioChannelLayoutTag parse_layout(const char *text) {
    static const struct {
        const char *name;
        AudioChannelLayoutTag tag;
    } names[] = {
        {"Mono", kAudioChannelLayoutTag_Mono},
        {"Stereo", kAudioChannelLayoutTag_Stereo},
        {"StereoHeadphones", kAudioChannelLayoutTag_StereoHeadphones},
        {"Quadraphonic", kAudioChannelLayoutTag_Quadraphonic},
        {"MPEG_3_0_A", kAudioChannelLayoutTag_MPEG_3_0_A},
        {"MPEG_4_0_A", kAudioChannelLayoutTag_MPEG_4_0_A},
        {"MPEG_5_0_A", kAudioChannelLayoutTag_MPEG_5_0_A},
        {"MPEG_5_1_A", kAudioChannelLayoutTag_MPEG_5_1_A},
        {"MPEG_5_1_B", kAudioChannelLayoutTag_MPEG_5_1_B},
        {"MPEG_5_1_C", kAudioChannelLayoutTag_MPEG_5_1_C},
        {"MPEG_5_1_D", kAudioChannelLayoutTag_MPEG_5_1_D},
        {"MPEG_7_1_A", kAudioChannelLayoutTag_MPEG_7_1_A},
        {"MPEG_7_1_C", kAudioChannelLayoutTag_MPEG_7_1_C},
        {"AAC_5_0", kAudioChannelLayoutTag_AAC_5_0},
        {"AAC_5_1", kAudioChannelLayoutTag_AAC_5_1},
        {"AAC_6_1", kAudioChannelLayoutTag_AAC_6_1},
        {"AAC_7_1", kAudioChannelLayoutTag_AAC_7_1},
    };

    static const char prefix[] = "kAudioChannelLayoutTag_";
    if (strncmp(text, prefix, strlen(prefix)) == 0) {
        text += strlen(prefix);
    }
    for (size_t index = 0; index < sizeof(names) / sizeof(*names); ++index) {
        if (strcmp(names[index].name, text) == 0) {
            return names[index].tag;
        }
    }
    char *end;
    AudioChannelLayoutTag tag = (AudioChannelLayoutTag)strtoul(text, &end, 0);
    if (end == text || *end) {
        misuse("Unknown channel layout: ", text);
    }
    return tag;
}

static bool matches(const char *argument, const char *short_name, const char *long_name) {
    return (short_name && strcmp(argument, short_name) == 0) || (long_name && strcmp(argument, long_name) == 0);
}

static bool is_number(const char *text) {
    char *end;
    strtol(text, &end, 10);
    return end != text && !*end;
}

static arguments parse_arguments(int argc, char **argv) {
    arguments result = {.rate_quality = 127, .prime_method = -1, .track = -1};
    // The options before the first output apply to each.
    output_options common = {.quality = -1, .strategy = -1};
    output_options *current = &common;
    const char *output = nullptr;
    for (int index = 1; index < argc; ++index) {
        const char *argument = argv[index];
#define NEXT() (index + 1 < argc ? argv[++index] : (misuse("Missing argument of ", argument), nullptr))
        if (argument[0] != '-' || !argument[1]) {
            if (!result.input) {
                result.input = argument;
            } else if (!output && result.output_count == 0) {
                output = argument;
            } else {
                misuse("Unexpected argument: ", argument);
            }
        } else if (matches(argument, "-h", "--help") || matches(argument, "-help", nullptr)) {
            printf("%s%s", usage, help);
            exit(0);
        } else if (matches(argument, "-hf", "--help-formats")) {
            print_formats();
            exit(0);
        } else if (matches(argument, "-o", nullptr)) {
            if (result.output_count == sizeof(result.outputs) / sizeof(*result.outputs)) {
                misuse("Too many outputs: ", argument);
            }
            current = &result.outputs[result.output_count++];
            *current = common;
            current->path = NEXT();
        } else if (matches(argument, "-d", "--data")) {
            const char *format = NEXT();
            current->has_format = true;
            current->copies_packets = strcmp(format, "0") == 0;
            current->native = strncmp(format, "N", 1) == 0 && (!format[1] || format[1] == '@');
            if (current->native) {
                current->format = (data_format){.description.mSampleRate = format[1] ? strtod(format + 2, nullptr) : 0};
            } else if (!current->copies_packets && !parse_data_format(format, &current->format)) {
                misuse("Bad data format: ", format);
            }
        } else if (matches(argument, "-f", "--file")) {
            const char *type = NEXT();
            if (!parse_code(type, &current->type)) {
                misuse("Bad file format: ", type);
            }
        } else if (matches(argument, "-c", "--channels")) {
            current->channels = (UInt32)strtoul(NEXT(), nullptr, 10);
        } else if (matches(argument, "-m", "--channelmap")) {
            while (index + 1 < argc && is_number(argv[index + 1]) &&
                   result.map_count < sizeof(result.map) / sizeof(*result.map)) {
                result.map[result.map_count++] = atoi(argv[++index]);
            }
        } else if (matches(argument, "-l", "--channellayout")) {
            current->layout = parse_layout(NEXT());
        } else if (matches(argument, "-b", "--bitrate")) {
            current->bit_rate = (UInt32)strtoul(NEXT(), nullptr, 10);
        } else if (matches(argument, "-q", "--quality")) {
            current->quality = atoi(NEXT());
        } else if (matches(argument, "-r", "--src-quality")) {
            result.rate_quality = (UInt32)strtoul(NEXT(), nullptr, 10);
        } else if (matches(argument, nullptr, "--src-complexity")) {
            if (!parse_code(NEXT(), &result.rate_complexity)) {
                misuse("Bad complexity: ", argv[index]);
            }
        } else if (matches(argument, "-s", "--strategy")) {
            current->strategy = atoi(NEXT());
        } else if (matches(argument, nullptr, "--prime-method")) {
            result.prime_method = atoi(NEXT());
        } else if (matches(argument, nullptr, "--no-filler")) {
            current->no_filler = true;
        } else if (matches(argument, nullptr, "--codec-manuf")) {
            if (!parse_code(NEXT(), &result.manufacturer)) {
                misuse("Bad manufacturer: ", argv[index]);
            }
        } else if (matches(argument, nullptr, "--dither")) {
            result.dither = (UInt32)strtoul(NEXT(), nullptr, 10);
        } else if (matches(argument, nullptr, "--mix")) {
            result.mixes = true;
        } else if (matches(argument, "-u", "--userproperty")) {
            const char *name = NEXT();
            const char *value = NEXT();
            if (result.property_count == sizeof(result.properties) / sizeof(*result.properties)) {
                misuse("Too many properties: ", name);
            }
            converter_property *property = &result.properties[result.property_count++];
            if (!parse_code(name, &property->property)) {
                misuse("Bad property: ", name);
            }
            if (strchr(value, '.')) {
                float number = strtof(value, nullptr);
                memcpy(&property->value, &number, sizeof(number));
            } else {
                property->value = (UInt32)strtol(value, nullptr, 0);
            }
        } else if (matches(argument, nullptr, "--read-track")) {
            result.track = atoi(NEXT());
        } else if (matches(argument, nullptr, "--offset")) {
            result.offset = strtoll(NEXT(), nullptr, 10);
        } else if (matches(argument, "-v", "--verbose")) {
            result.verbose = true;
        } else if (!matches(argument, nullptr, "--leaks") && !matches(argument, nullptr, "--profile")) {
            misuse("Unknown option: ", argument);
        }
#undef NEXT
    }
    if (!result.input) {
        misuse("No input file specified.", "");
    }
    if (result.output_count == 0) {
        result.outputs[0] = common;
        result.outputs[0].path = output;
        result.output_count = 1;
    }
    for (UInt32 index = 0; index < result.output_count; ++index) {
        if (!result.outputs[index].has_format && !result.outputs[index].type) {
            misuse("No output file or data format specified.", "");
        }
    }
    return result;
}

static CFURLRef copy_url(const char *path) {
    return CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8 *)path, (CFIndex)strlen(path), false);
}

static void choose_type(output_options *output, UInt32 source_format) {
    if (output->type) {
        return;
    }
    if (output->path) {
        output->type =
            type_for_path(output->path, output->copies_packets || output->native ? nullptr : &output->format);
    }
    if (!output->type) {
        UInt32 format = output->copies_packets ? source_format : output->format.description.mFormatID;
        output->type = format == kAudioFormatMPEG4AAC || format == kAudioFormatAppleLossless ? kAudioFileM4AType
                                                                                             : kAudioFileCAFType;
    }
}

static char *output_path(const arguments *arguments, const output_options *output) {
    if (output->path) {
        return strdup(output->path);
    }
    char extension[32];
    file_type_extensions(output->type, nullptr, extension, sizeof(extension));
    const char *slash = strrchr(arguments->input, '/');
    const char *dot = strrchr(arguments->input, '.');
    int stem = (int)(dot && (!slash || dot > slash) ? (size_t)(dot - arguments->input) : strlen(arguments->input));
    char *path = nullptr;
    asprintf(&path, "%.*s%s", stem, arguments->input, extension);
    if (strcmp(path, arguments->input) == 0) {
        free(path);
        asprintf(&path, "%.*s-1%s", stem, arguments->input, extension);
    }
    return path;
}

static void optimize(const arguments *arguments, AudioFileTypeID type, const char *path, CFURLRef url) {
    // AudioFileOptimize() leaves a FLAC file that claims to be as long as its last packet.
    if (type == kAudioFileFLACType) {
        return;
    }
    AudioFileID file;
    UInt32 optimized = 1;
    UInt32 size = sizeof(optimized);
    if (AudioFileOpenURL(url, kAudioFileReadWritePermission, 0, &file)) {
        return;
    }
    if (!AudioFileGetProperty(file, kAudioFilePropertyIsOptimized, &size, &optimized) && !optimized) {
        if (arguments->verbose) {
            printf("Optimizing %s... ", path);
        }
        AudioFileOptimize(file);
        if (arguments->verbose) {
            puts("done");
        }
    }
    AudioFileClose(file);
}

static void copy_property(AudioFileID source, AudioFileID destination, AudioFilePropertyID property) {
    UInt32 size;
    if (AudioFileGetPropertyInfo(source, property, &size, nullptr) || !size) {
        return;
    }
    void *data = malloc(size);
    if (!AudioFileGetProperty(source, property, &size, data)) {
        AudioFileSetProperty(destination, property, size, data);
    }
    free(data);
}

static AudioFileID open_input(const arguments *arguments, AudioStreamBasicDescription *format) {
    AudioFileID file;
    CFURLRef url = copy_url(arguments->input);
    check(AudioFileOpenURL(url, kAudioFileReadPermission, 0, &file), "AudioFileOpenURL");
    CFRelease(url);
    if (arguments->track >= 0) {
        UInt32 track = (UInt32)arguments->track;
        check(AudioFileSetProperty(file, kAudioFilePropertyUseAudioTrack, sizeof(track), &track), "UseAudioTrack");
    }
    UInt32 size = sizeof(*format);
    check(AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, format), "GetDataFormat");
    return file;
}

static void copy_packets(const arguments *arguments, const output_options *output, CFURLRef url) {
    AudioStreamBasicDescription format;
    AudioFileID source = open_input(arguments, &format);
    AudioFileID destination;
    AudioFileFlags flags = kAudioFileFlags_EraseFile | (output->no_filler ? kAudioFileFlags_DontPageAlignAudioData : 0);
    check(AudioFileCreateWithURL(url, output->type, &format, flags, &destination), "AudioFileCreateWithURL");
    copy_property(source, destination, kAudioFilePropertyMagicCookieData);
    copy_property(source, destination, kAudioFilePropertyChannelLayout);

    UInt32 bound = 0;
    UInt32 size = sizeof(bound);
    check(AudioFileGetProperty(source, kAudioFilePropertyPacketSizeUpperBound, &size, &bound), "PacketSizeUpperBound");
    UInt32 capacity = bound > 0x10000 ? 1 : 0x10000 / bound;
    void *data = malloc((size_t)bound * capacity);
    AudioStreamPacketDescription *descriptions = malloc(sizeof(*descriptions) * capacity);
    for (SInt64 packet = 0;;) {
        UInt32 packets = capacity;
        UInt32 bytes = bound * capacity;
        OSStatus status = AudioFileReadPacketData(source, false, &bytes, descriptions, packet, &packets, data);
        if (status && status != kAudioFileEndOfFileError) {
            check(status, "AudioFileReadPacketData");
        }
        if (!packets) {
            break;
        }
        check(AudioFileWritePackets(destination, false, bytes, format.mBytesPerPacket ? nullptr : descriptions, packet,
                                    &packets, data),
              "AudioFileWritePackets");
        packet += packets;
    }
    free(descriptions);
    free(data);
    if (format.mFormatID != kAudioFormatLinearPCM) {
        copy_property(source, destination, kAudioFilePropertyPacketTableInfo);
        copy_property(source, destination, kAudioFilePropertyMagicCookieData);
    }
    AudioFileClose(destination);
    AudioFileClose(source);
}

static void set_converter(AudioConverterRef converter, AudioConverterPropertyID property, UInt32 value,
                          const char *name) {
    check(AudioConverterSetProperty(converter, property, sizeof(value), &value), name);
}

static AudioConverterRef file_converter(ExtAudioFileRef file) {
    AudioConverterRef converter = nullptr;
    UInt32 size = sizeof(converter);
    ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter);
    return converter;
}

static void apply_config(ExtAudioFileRef file) {
    CFArrayRef config = nullptr;
    check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig, sizeof(config), &config),
          "ConverterConfig");
}

static void print_format(const char *title, const AudioStreamBasicDescription *format) {
    char text[256];
    describe_format(format, text, sizeof(text));
    printf("  %-13s %s\n", title, text);
}

static AudioStreamBasicDescription client_format(Float64 rate, UInt32 channels, UInt32 bits) {
    // Integers of more than 24 bits do not fit into a 32-bit float.
    bool wide = bits > 24;
    UInt32 bytes = wide ? sizeof(Float64) : sizeof(Float32);
    return (AudioStreamBasicDescription){
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = bytes * channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = bytes * channels,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = bytes * 8,
    };
}

// Negative for floating point.
static SInt32 source_depth(AudioFileID file, const AudioStreamBasicDescription *source) {
    SInt32 depth = 0;
    UInt32 size = sizeof(depth);
    if (AudioFileGetProperty(file, kAudioFilePropertySourceBitDepth, &size, &depth) || !depth) {
        depth = source->mBitsPerChannel ? (SInt32)source->mBitsPerChannel : 16;
    }
    return depth;
}

// The format that a losslessly encoded file was made from.
static data_format native_format(SInt32 depth, Float64 rate) {
    return (data_format){
        .description =
            {
                .mSampleRate = rate,
                .mFormatID = kAudioFormatLinearPCM,
                .mFormatFlags =
                    kAudioFormatFlagIsPacked | (depth < 0 ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger),
                .mBitsPerChannel = (UInt32)(abs(depth) + 7) / 8 * 8,
            },
    };
}

static void convert(const arguments *arguments, output_options *output) {
    AudioStreamBasicDescription source;
    AudioFileID input_file = open_input(arguments, &source);
    choose_type(output, source.mFormatID);
    char *path = output_path(arguments, output);
    CFURLRef url = copy_url(path);
    if (output->copies_packets) {
        AudioFileClose(input_file);
        copy_packets(arguments, output, url);
        optimize(arguments, output->type, path, url);
        CFRelease(url);
        free(path);
        return;
    }

    SInt32 depth = source_depth(input_file, &source);
    if (output->native) {
        output->format = native_format(depth, output->format.description.mSampleRate);
    }
    UInt32 channels = output->channels       ? output->channels
                      : arguments->map_count ? arguments->map_count
                      : output->layout       ? AudioChannelLayoutTag_GetNumberOfChannels(output->layout)
                                             : source.mChannelsPerFrame;
    output->format.description.mChannelsPerFrame = channels;
    AudioStreamBasicDescription format;
    check(resolve_data_format(output->type, &output->format, &source, (UInt32)abs(depth), &format), "Output format");

    ExtAudioFileRef input;
    check(ExtAudioFileWrapAudioFileID(input_file, false, &input), "ExtAudioFileWrapAudioFileID");
    // The input is only decoded. Its converter maps the channels, that of the output the sample rate.
    AudioStreamBasicDescription client = client_format(source.mSampleRate, channels, (UInt32)abs(depth));
    check(ExtAudioFileSetProperty(input, kExtAudioFileProperty_ClientDataFormat, sizeof(client), &client),
          "Input client format");
    AudioConverterRef decoder = file_converter(input);
    if (decoder) {
        if (arguments->map_count) {
            check(AudioConverterSetProperty(decoder, kAudioConverterChannelMap,
                                            arguments->map_count * (UInt32)sizeof(*arguments->map), arguments->map),
                  "Channel map");
        }
        if (arguments->mixes) {
            set_converter(decoder, kAudioConverterPropertyPerformDownmix, 1, "Mix");
        }
        if (arguments->prime_method >= 0) {
            set_converter(decoder, kAudioConverterPrimeMethod, (UInt32)arguments->prime_method, "Prime method");
        }
        apply_config(input);
    }
    if (arguments->offset) {
        check(ExtAudioFileSeek(input, arguments->offset), "Offset");
    }

    UInt32 flags = kAudioFileFlags_EraseFile | (output->no_filler ? kAudioFileFlags_DontPageAlignAudioData : 0);
    AudioChannelLayout named = {.mChannelLayoutTag = output->layout};
    UInt32 layout_size = 0;
    AudioChannelLayout *layout = output->layout ? &named : nullptr;
    AudioChannelLayout *source_layout = nullptr;
    if (!layout && !arguments->map_count && channels == source.mChannelsPerFrame &&
        !AudioFileGetPropertyInfo(input_file, kAudioFilePropertyChannelLayout, &layout_size, nullptr) && layout_size) {
        source_layout = malloc(layout_size);
        if (!AudioFileGetProperty(input_file, kAudioFilePropertyChannelLayout, &layout_size, source_layout)) {
            layout = source_layout;
        }
    }
    ExtAudioFileRef file;
    check(ExtAudioFileCreateWithURL(url, output->type, &format, layout, flags, &file), "ExtAudioFileCreateWithURL");
    free(source_layout);
    if (arguments->manufacturer) {
        check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_CodecManufacturer, sizeof(arguments->manufacturer),
                                      &arguments->manufacturer),
              "Codec manufacturer");
    }
    check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof(client), &client),
          "Output client format");
    AudioConverterRef encoder = file_converter(file);
    if (encoder) {
        if (client.mSampleRate != format.mSampleRate) {
            set_converter(encoder, kAudioConverterSampleRateConverterQuality, arguments->rate_quality, "SRC quality");
            if (arguments->rate_complexity) {
                set_converter(encoder, kAudioConverterSampleRateConverterComplexity, arguments->rate_complexity,
                              "SRC complexity");
            }
        }
        if (output->strategy >= 0) {
            set_converter(encoder, kAudioCodecPropertyBitRateControlMode, (UInt32)output->strategy, "Strategy");
        }
        if (output->bit_rate) {
            set_converter(encoder, kAudioConverterEncodeBitRate, output->bit_rate, "Bit rate");
        }
        if (output->quality >= 0) {
            set_converter(encoder, kAudioConverterCodecQuality, (UInt32)output->quality, "Codec quality");
        }
        if (arguments->dither) {
            set_converter(encoder, kAudioConverterPropertyDithering, arguments->dither, "Dither");
        }
        for (UInt32 index = 0; index < arguments->property_count; ++index) {
            const converter_property *property = &arguments->properties[index];
            set_converter(encoder, property->property, property->value, code_name(property->property).text);
        }
        apply_config(file);
    }
    if (arguments->verbose) {
        SInt64 frames = 0;
        UInt32 size = sizeof(frames);
        ExtAudioFileGetProperty(input, kExtAudioFileProperty_FileLengthFrames, &size, &frames);
        printf("Input file: %s, %lld frames\nFormats:\n", basename((char *)arguments->input), frames);
        print_format("Input file", &source);
        print_format("Client", &client);
        print_format("Output file", &format);
    }

    enum { block_frames = 8192 };

    void *data = malloc((size_t)block_frames * client.mBytesPerFrame);
    for (;;) {
        UInt32 frames = block_frames;
        AudioBufferList list = {1, {{channels, frames * client.mBytesPerFrame, data}}};
        check(ExtAudioFileRead(input, &frames, &list), "ExtAudioFileRead");
        if (!frames) {
            break;
        }
        check(ExtAudioFileWrite(file, frames, &list), "ExtAudioFileWrite");
    }
    free(data);
    check(ExtAudioFileDispose(file), "Closing the output");
    ExtAudioFileDispose(input);
    AudioFileClose(input_file);
    optimize(arguments, output->type, path, url);
    if (arguments->verbose) {
        printf("Output file: %s\n", basename(path));
    }
    CFRelease(url);
    free(path);
}

int main(int argc, char **argv) {
    arguments arguments = parse_arguments(argc, argv);
    for (UInt32 index = 0; index < arguments.output_count; ++index) {
        convert(&arguments, &arguments.outputs[index]);
    }
    return 0;
}
