#import <AVFAudio/AVFAudio.h>
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>
#include <getopt.h>
#include <libgen.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

#include "format.h"

static const char usage[] = "Usage: say [-v voice] [-o out] [-f in | message]\n";

@interface NSSpeechSynthesizer (Buffers)
- (BOOL)_startSpeakingString:(NSString *)string buffers:(void (^)(AVAudioPCMBuffer *))handler;
@end

@interface Speaker : NSObject <NSSpeechSynthesizerDelegate>
@end

typedef struct {
    const char *path;
    AudioFileTypeID type;
    data_format format;
    UInt32 channels;
    UInt32 bit_rate;
    SInt32 quality;
} output_options;

static output_options output = {.quality = -1};
static NSString *highlight;
static bool shows_progress;
static NSSpeechSynthesizer *synthesizer;

[[noreturn]] static void fail(NSString *message) {
    fprintf(stderr, "%s\n", message.UTF8String);
    exit(1);
}

static void check(OSStatus status, const char *operation) {
    if (status) {
        fail([NSString stringWithFormat:@"%s failed: %s", operation, status_name(status).text]);
    }
}

@implementation Speaker {
    BOOL _finished;
    NSString *_line;
    NSUInteger _printed;
}

- (void)speak:(NSString *)text {
    ExtAudioFileRef __block file = nullptr;
    void (^write)(AVAudioPCMBuffer *) = ^(AVAudioPCMBuffer *buffer) {
        if (!file) {
            file = [self openFileFor:buffer.format];
        }
        check(ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList), "Writing the audio file");
    };
    _finished = NO;
    _line = text;
    _printed = 0;
    if (![synthesizer _startSpeakingString:text buffers:output.path ? write : nil]) {
        return;
    }
    while (!_finished) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantFuture];
    }
    if (highlight) {
        NSCharacterSet *newlines = NSCharacterSet.newlineCharacterSet;
        printf("\r%s\n", [[text substringFromIndex:_printed] stringByTrimmingCharactersInSet:newlines].UTF8String);
    }
    if (shows_progress) {
        fprintf(stderr, "\r100%%\n");
    }
    if (file) {
        check(ExtAudioFileDispose(file), "Closing the audio file");
    }
}

- (ExtAudioFileRef)openFileFor:(AVAudioFormat *)source {
    AudioStreamBasicDescription format;
    data_format wanted = output.format;
    wanted.description.mChannelsPerFrame = output.channels;
    check(resolve_data_format(output.type, &wanted, source.streamDescription, 16, &format), "The data format");
    ExtAudioFileRef file;
    CFURLRef url =
        (__bridge CFURLRef)[NSURL fileURLWithFileSystemRepresentation:output.path isDirectory:NO relativeToURL:nil];
    check(ExtAudioFileCreateWithURL(url, output.type, &format, nullptr, kAudioFileFlags_EraseFile, &file),
          "Opening output file");
    const AudioStreamBasicDescription *client = source.streamDescription;
    check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof(*client), client),
          "The data format");
    AudioConverterRef converter = nullptr;
    UInt32 size = sizeof(converter);
    ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter);
    if (converter) {
        if (output.bit_rate) {
            check(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, sizeof(output.bit_rate),
                                            &output.bit_rate),
                  "The bit rate");
        }
        if (output.quality >= 0) {
            UInt32 quality = (UInt32)output.quality;
            AudioConverterSetProperty(converter, kAudioConverterCodecQuality, sizeof(quality), &quality);
            AudioConverterSetProperty(converter, kAudioConverterSampleRateConverterQuality, sizeof(quality), &quality);
        }
        CFArrayRef config = nullptr;
        check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig, sizeof(config), &config),
              "The data format");
    }
    return file;
}

- (void)speechSynthesizer:(NSSpeechSynthesizer *)sender didFinishSpeaking:(BOOL)finished {
    _finished = YES;
}

- (void)speechSynthesizer:(NSSpeechSynthesizer *)sender willSpeakWord:(NSRange)word ofString:(NSString *)string {
    if (shows_progress) {
        fprintf(stderr, "\r%3lu%%", word.location * 100 / string.length);
    }
    if (highlight) {
        // Only the line of the word is redrawn, as the lines before it may have scrolled away.
        NSRange line = [string lineRangeForRange:word];
        if (line.location > _printed) {
            NSRange passed = NSMakeRange(_printed, line.location - _printed);
            printf("\r%s", [string substringWithRange:passed].UTF8String);
            _printed = line.location;
        }
        NSString *before = [string substringWithRange:NSMakeRange(line.location, word.location - line.location)];
        NSRange rest = NSMakeRange(NSMaxRange(word), NSMaxRange(line) - NSMaxRange(word));
        NSString *after =
            [[string substringWithRange:rest] stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
        printf("\r%s\033[%sm%s\033[0m%s", before.UTF8String, highlight.UTF8String,
               [string substringWithRange:word].UTF8String, after.UTF8String);
        fflush(stdout);
    }
}

@end

static NSString *parse_markup(NSString *markup) {
    if (!markup) {
        return @"7";
    }
    NSDictionary<NSString *, NSString *> *capabilities = @{
        @"smso" : @"7",
        @"rev" : @"7",
        @"bold" : @"1",
        @"dim" : @"2",
        @"sitm" : @"3",
        @"smul" : @"4",
        @"blink" : @"5",
    };
    if (capabilities[markup]) {
        return capabilities[markup];
    }
    NSArray<NSString *> *words = [markup componentsSeparatedByString:@" "];
    if (words.count == 2 && ([words[0] isEqual:@"setaf"] || [words[0] isEqual:@"setab"])) {
        return [NSString stringWithFormat:@"%d", ([words[0] isEqual:@"setaf"] ? 30 : 40) + words[1].intValue];
    }
    NSArray<NSString *> *colors = @[ @"black", @"red", @"green", @"yellow", @"blue", @"magenta", @"cyan", @"white" ];
    NSMutableArray<NSString *> *codes = [NSMutableArray array];
    NSArray<NSString *> *sides = [markup componentsSeparatedByString:@"/"];
    for (NSUInteger side = 0; side < sides.count; ++side) {
        NSUInteger color = [colors indexOfObject:sides[side]];
        if (sides[side].length && (color == NSNotFound || side > 1)) {
            fail([NSString stringWithFormat:@"Unknown markup `%@'", markup]);
        }
        if (sides[side].length) {
            [codes addObject:[NSString stringWithFormat:@"%lu", (side ? 40 : 30) + color]];
        }
    }
    return [codes componentsJoinedByString:@";"];
}

static NSString *voice_name(NSString *identifier) {
    return [NSSpeechSynthesizer attributesForVoice:identifier][NSVoiceName];
}

static NSString *find_voice(NSString *name) {
    NSString *partial = nil;
    for (NSString *identifier in NSSpeechSynthesizer.availableVoices) {
        NSString *candidate = voice_name(identifier);
        if ([identifier isEqual:name] || [candidate caseInsensitiveCompare:name] == NSOrderedSame) {
            return identifier;
        }
        if (!partial && [candidate.lowercaseString hasPrefix:name.lowercaseString]) {
            partial = identifier;
        }
    }
    return partial;
}

static void print_voices(void) {
    NSArray<NSString *> *voices =
        [NSSpeechSynthesizer.availableVoices sortedArrayUsingComparator:^(NSString *left, NSString *right) {
            return [voice_name(left) localizedCaseInsensitiveCompare:voice_name(right)];
        }];
    for (NSString *identifier in voices) {
        NSDictionary *attributes = [NSSpeechSynthesizer attributesForVoice:identifier];
        NSString *name = [attributes[NSVoiceName] stringByPaddingToLength:MAX(19ul, [attributes[NSVoiceName] length])
                                                               withString:@" "
                                                          startingAtIndex:0];
        printf("%s %-8s # %s\n", name.UTF8String, [attributes[NSVoiceLocaleIdentifier] UTF8String],
               [attributes[NSVoiceDemoText] UTF8String]);
    }
}

static NSString *object_name(AudioObjectID object) {
    AudioObjectPropertyAddress address = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    CFStringRef name = nullptr;
    UInt32 size = sizeof(name);
    AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &name);
    return CFBridgingRelease(name) ?: @"";
}

// Lists the output devices for `?`, or ends the program if no device matches.
static void choose_device(NSString *wanted) {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr, &size);
    AudioDeviceID devices[size / sizeof(AudioDeviceID) + 1];
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, devices);
    BOOL lists = [wanted isEqual:@"?"];
    for (UInt32 index = 0; index < size / sizeof(AudioDeviceID); ++index) {
        AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput,
                                              kAudioObjectPropertyElementMain};
        UInt32 length = 0;
        AudioObjectGetPropertyDataSize(devices[index], &streams, 0, nullptr, &length);
        if (!length) {
            continue;
        }
        NSString *name = object_name(devices[index]);
        if (lists) {
            printf("%5u %s\n", devices[index], name.UTF8String);
        } else if (devices[index] == (AudioDeviceID)wanted.integerValue ||
                   [name.lowercaseString hasPrefix:wanted.lowercaseString]) {
            return;
        }
    }
    if (lists) {
        exit(0);
    }
    fail([NSString stringWithFormat:@"Found no Audio Output Device matching `%@'", wanted]);
}

static bool can_encode(UInt32 format) {
    UInt32 size = 0;
    return format == kAudioFormatLinearPCM ||
           (!AudioFormatGetPropertyInfo(kAudioFormatProperty_Encoders, sizeof(format), &format, &size) && size);
}

static void print_file_formats(void) {
    UInt32 count;
    UInt32 *types = copy_file_types(&count);
    for (UInt32 index = 0; index < count; ++index) {
        char name[128], extensions[128];
        file_type_name(types[index], name, sizeof(name));
        file_type_extensions(types[index], ",", extensions, sizeof(extensions));
        NSMutableArray<NSString *> *formats = [NSMutableArray array];
        UInt32 format_count;
        UInt32 *identifiers = copy_data_formats(types[index], &format_count);
        for (UInt32 format = 0; format < format_count; ++format) {
            if (can_encode(identifiers[format])) {
                [formats addObject:[@(code_name(identifiers[format]).text)
                                       stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
            }
        }
        free(identifiers);
        if (!formats.count) {
            continue;
        }
        printf("%s  %-20s (%s) [%s]\n", code_name(types[index]).text, name, extensions,
               [formats componentsJoinedByString:@","].UTF8String);
    }
    free(types);
}

static void print_data_formats(void) {
    UInt32 count;
    UInt32 *formats = copy_data_formats(output.type, &count);
    for (UInt32 index = 0; index < count; ++index) {
        if (!can_encode(formats[index])) {
            continue;
        }
        AudioStreamBasicDescription format = {.mFormatID = formats[index]};
        CFStringRef name = nullptr;
        UInt32 size = sizeof(name);
        AudioFormatGetProperty(kAudioFormatProperty_FormatName, sizeof(format), &format, &size, &name);
        printf("%s  %s\n", code_name(formats[index]).text, [CFBridgingRelease(name) UTF8String] ?: "");
    }
    free(formats);
}

static void print_bit_rates(void) {
    UInt32 format = output.format.description.mFormatID ?: kAudioFormatMPEG4AAC;
    UInt32 size = 0;
    if (AudioFormatGetPropertyInfo(kAudioFormatProperty_AvailableEncodeBitRates, sizeof(format), &format, &size)) {
        return;
    }
    AudioValueRange *ranges = malloc(size);
    if (!AudioFormatGetProperty(kAudioFormatProperty_AvailableEncodeBitRates, sizeof(format), &format, &size, ranges)) {
        for (UInt32 index = 0; index < size / sizeof(*ranges); ++index) {
            if (ranges[index].mMinimum == ranges[index].mMaximum) {
                printf("%.0f\n", ranges[index].mMinimum);
            } else {
                printf("%.0f-%.0f\n", ranges[index].mMinimum, ranges[index].mMaximum);
            }
        }
    }
    free(ranges);
}

static void prepare_output(void) {
    if (output.path) {
        output.type = output.type ?: type_for_path(output.path, &output.format);
        const char *name = strrchr(output.path, '/') ?: output.path;
        if (!strrchr(name, '.')) {
            char extension[32] = ".aiff";
            if (output.type) {
                file_type_extensions(output.type, nullptr, extension, sizeof(extension));
            }
            output.path = [@(output.path) stringByAppendingString:@(extension)].UTF8String;
        }
    }
    output.type = output.type ?: kAudioFileAIFFType;
}

int main(int argc, char **argv) {
    enum { file_format = 256, data_format_option, channels, bit_rate, quality, progress };
    static const struct option options[] = {
        {"voice", required_argument, nullptr, 'v'},
        {"rate", required_argument, nullptr, 'r'},
        {"input-file", required_argument, nullptr, 'f'},
        {"output-file", required_argument, nullptr, 'o'},
        {"network-send", required_argument, nullptr, 'n'},
        {"audio-device", required_argument, nullptr, 'a'},
        {"progress", no_argument, nullptr, progress},
        {"interactive", optional_argument, nullptr, 'i'},
        {"file-format", required_argument, nullptr, file_format},
        {"data-format", required_argument, nullptr, data_format_option},
        {"channels", required_argument, nullptr, channels},
        {"bit-rate", required_argument, nullptr, bit_rate},
        {"quality", required_argument, nullptr, quality},
        {},
    };
    @autoreleasepool {
        NSString *voice = nil;
        NSString *input = nil;
        float rate = 0;
        bool lists_data_formats = false;
        bool lists_bit_rates = false;
        for (int option; (option = getopt_long(argc, argv, "v:r:f:o:n:a:i", options, nullptr)) != -1;) {
            switch (option) {
            case 'v':
                voice = @(optarg);
                break;
            case 'r':
                rate = strtof(optarg, nullptr);
                break;
            case 'f':
                input = @(optarg);
                break;
            case 'o':
                output.path = optarg;
                break;
            case 'n':
                fail(@"Sending the audio to the network is not supported");
            case 'a':
                choose_device(@(optarg));
                break;
            case 'i':
                highlight = parse_markup(optarg ? @(optarg) : nil);
                break;
            case progress:
                shows_progress = true;
                break;
            case file_format:
                if (strcmp(optarg, "?") == 0) {
                    print_file_formats();
                    return 0;
                }
                if (!parse_code(optarg, &output.type)) {
                    fail([NSString stringWithFormat:@"Unknown file format `%s'", optarg]);
                }
                break;
            case data_format_option:
                if (strcmp(optarg, "?") == 0) {
                    lists_data_formats = true;
                } else if (!parse_data_format(optarg, &output.format)) {
                    fail([NSString stringWithFormat:@"Unknown data format `%s'", optarg]);
                }
                break;
            case channels:
                output.channels = (UInt32)strtoul(optarg, nullptr, 10);
                break;
            case bit_rate:
                lists_bit_rates = strcmp(optarg, "?") == 0;
                output.bit_rate = (UInt32)strtoul(optarg, nullptr, 10);
                break;
            case quality:
                output.quality = atoi(optarg);
                break;
            default:
                fputs(usage, stderr);
                return 1;
            }
        }
        if ([voice isEqual:@"?"]) {
            print_voices();
            return 0;
        }
        prepare_output();
        if (lists_data_formats || lists_bit_rates) {
            lists_data_formats ? print_data_formats() : print_bit_rates();
            return 0;
        }

        NSString *identifier = voice ? find_voice(voice) : nil;
        if (voice && !identifier) {
            fail([NSString stringWithFormat:@"Voice `%@' not found.", voice]);
        }
        synthesizer = [[NSSpeechSynthesizer alloc] initWithVoice:identifier];
        if (!synthesizer) {
            fail(@"No speech synthesizer is available.");
        }
        if (rate) {
            synthesizer.rate = rate;
        }
        Speaker *speaker = [Speaker new];
        synthesizer.delegate = speaker;

        if (optind < argc && !input) {
            NSMutableArray<NSString *> *words = [NSMutableArray array];
            for (int index = optind; index < argc; ++index) {
                [words addObject:@(argv[index]) ?: @""];
            }
            [speaker speak:[words componentsJoinedByString:@" "]];
            return 0;
        }
        FILE *file = stdin;
        if (input && ![input isEqual:@"-"] && !(file = fopen(input.fileSystemRepresentation, "r"))) {
            perror(input.fileSystemRepresentation);
            return 1;
        }
        bool by_line = isatty(fileno(file));
        NSMutableData *text = [NSMutableData data];
        char *line = nullptr;
        size_t capacity = 0;
        for (ssize_t length; (length = getline(&line, &capacity, file)) > 0;) {
            [text appendBytes:line length:(size_t)length];
            if (by_line) {
                [speaker speak:[[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] ?: @""];
                text.length = 0;
            }
        }
        NSString *contents = [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding]
                                 ?: [[NSString alloc] initWithData:text encoding:NSMacOSRomanStringEncoding];
        if (contents.length) {
            [speaker speak:contents];
        }
    }
    return 0;
}
