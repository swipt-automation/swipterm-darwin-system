#include <getopt.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#include "format.h"

static const char usage[] =
    "\n    Audio File Play\n    Specify -h (-help) for command options\n\n"
    "Usage:\nafplay [option...] audio_file\n\n"
    "Options: (may appear before or after arguments)\n"
    "  {-v | --volume} VOLUME\n    set the volume for playback of the file\n"
    "  {-h | --help}\n    print help\n"
    "  {-t | --time} TIME\n    play for TIME seconds\n"
    "  {-r | --rate} RATE\n    play at playback rate\n"
    "  {-q | --rQuality} QUALITY\n"
    "    set the quality used for rate-scaled playback (default is 0 - low quality, 1 - high quality)\n"
    "  {-d | --debug}\n    debug print output\n";

typedef struct {
    ExtAudioFileRef file;
    AudioStreamBasicDescription format;
    // Frames of the file still to play.
    double left;
    bool ended;
} player;

static void check(OSStatus status, const char *operation) {
    if (status) {
        fprintf(stderr, "Error: %s failed (%s)\n", operation, status_name(status).text);
        exit(1);
    }
}

static void fill(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    player *player = context;
    if (player->ended) {
        return;
    }
    UInt32 frames = buffer->mAudioDataBytesCapacity / player->format.mBytesPerFrame;
    if (player->left < frames) {
        frames = (UInt32)player->left;
    }
    AudioBufferList list = {
        1, {{player->format.mChannelsPerFrame, frames * player->format.mBytesPerFrame, buffer->mAudioData}}};
    if (frames) {
        check(ExtAudioFileRead(player->file, &frames, &list), "ExtAudioFileRead");
    }
    if (!frames) {
        player->ended = true;
        AudioQueueStop(queue, false);
        return;
    }
    player->left -= frames;
    buffer->mAudioDataByteSize = frames * player->format.mBytesPerFrame;
    check(AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr), "AudioQueueEnqueueBuffer");
}

static void running_changed(void *, AudioQueueRef queue, AudioQueuePropertyID) {
    UInt32 running = 1;
    UInt32 size = sizeof(running);
    AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size);
    if (!running) {
        CFRunLoopStop(CFRunLoopGetMain());
    }
}

int main(int argc, char **argv) {
    static const struct option options[] = {
        {"volume", required_argument, nullptr, 'v'}, {"help", no_argument, nullptr, 'h'},
        {"leaks", no_argument, nullptr, 'l'},        {"time", required_argument, nullptr, 't'},
        {"rate", required_argument, nullptr, 'r'},   {"rQuality", required_argument, nullptr, 'q'},
        {"debug", no_argument, nullptr, 'd'},        {},
    };
    float volume = 1;
    float rate = 1;
    double time = INFINITY;
    bool precise = false;
    bool debug = false;
    for (int option; (option = getopt_long_only(argc, argv, "v:ht:r:q:d", options, nullptr)) != -1;) {
        switch (option) {
        case 'v':
            volume = strtof(optarg, nullptr);
            break;
        case 't':
            time = strtod(optarg, nullptr);
            break;
        case 'r':
            rate = strtof(optarg, nullptr);
            break;
        case 'q':
            precise = atoi(optarg) != 0;
            break;
        case 'd':
            debug = true;
            break;
        case 'l':
            break;
        case 'h':
            fputs(usage, stdout);
            return 0;
        default:
            fputs(usage, stderr);
            return 1;
        }
    }
    if (optind != argc - 1) {
        fputs(usage, stderr);
        return 1;
    }

    const char *path = argv[optind];
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8 *)path, (CFIndex)strlen(path), false);
    static player player;
    check(ExtAudioFileOpenURL(url, &player.file), "AudioFileOpen");
    AudioStreamBasicDescription file;
    UInt32 size = sizeof(file);
    check(ExtAudioFileGetProperty(player.file, kExtAudioFileProperty_FileDataFormat, &size, &file), "GetProperty");
    if (debug) {
        char text[256];
        describe_format(&file, text, sizeof(text));
        printf("Playing file: %s\nPlaying format: AudioStreamBasicDescription: %s\n", path, text);
    }

    UInt32 channels = file.mChannelsPerFrame > 2 ? 2 : file.mChannelsPerFrame;
    player.format = (AudioStreamBasicDescription){
        .mSampleRate = file.mSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = channels * sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = channels * sizeof(Float32),
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32,
    };
    player.left = time * file.mSampleRate * rate;
    check(ExtAudioFileSetProperty(player.file, kExtAudioFileProperty_ClientDataFormat, sizeof(player.format),
                                  &player.format),
          "SetClientFormat");

    AudioQueueRef queue;
    check(AudioQueueNewOutput(&player.format, fill, &player, CFRunLoopGetMain(), kCFRunLoopCommonModes, 0, &queue),
          "AudioQueueNew");
    check(AudioQueueAddPropertyListener(queue, kAudioQueueProperty_IsRunning, running_changed, nullptr),
          "AudioQueueAddPropertyListener");
    if (rate != 1) {
        UInt32 enabled = 1;
        UInt32 algorithm = precise ? kAudioQueueTimePitchAlgorithm_Spectral : kAudioQueueTimePitchAlgorithm_TimeDomain;
        check(AudioQueueSetProperty(queue, kAudioQueueProperty_EnableTimePitch, &enabled, sizeof(enabled)),
              "EnableTimePitch");
        check(AudioQueueSetProperty(queue, kAudioQueueProperty_TimePitchAlgorithm, &algorithm, sizeof(algorithm)),
              "TimePitchAlgorithm");
        check(AudioQueueSetParameter(queue, kAudioQueueParam_PlayRate, rate), "PlayRate");
    }
    check(AudioQueueSetParameter(queue, kAudioQueueParam_Volume, volume), "Volume");

    UInt32 bytes = (UInt32)(player.format.mSampleRate / 4) * player.format.mBytesPerFrame;
    if (debug) {
        printf("Buffer Byte Size: %u, Num Packets to Read: %u\n", bytes, bytes / player.format.mBytesPerFrame);
    }
    check(AudioQueueStart(queue, nullptr), "AudioQueueStart");
    for (int index = 0; index < 3; ++index) {
        AudioQueueBufferRef buffer;
        check(AudioQueueAllocateBuffer(queue, bytes, &buffer), "AudioQueueAllocateBuffer");
        fill(&player, queue, buffer);
    }
    CFRunLoopRun();
    AudioQueueDispose(queue, true);
    ExtAudioFileDispose(player.file);
    CFRelease(url);
    return 0;
}
