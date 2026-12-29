#import <AVFAudio/AVFAudio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <dlfcn.h>
#import "audio.h"
#import "swipterm.h"

typedef NSString *NSPasteboardType;

@interface NSPasteboard : NSObject
- (NSData *)dataForType:(NSPasteboardType)type;
- (BOOL)setData:(NSData *)data forType:(NSPasteboardType)type;
- (NSInteger)declareTypes:(NSArray<NSPasteboardType> *)types owner:(id)owner;
- (NSArray<NSPasteboardType> *)types;
@end

SWIPTERM_EXPORT NSPasteboardType const NSSoundPboardType = @"NSSoundPboardType";

void *audio_library(void) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(
        &once, ^{ library = dlopen("/System/Library/Frameworks/AVFAudio.framework/Versions/A/AVFAudio", RTLD_LAZY); });
    return library;
}

Class audio_class(NSString *name) {
    return audio_library() ? NSClassFromString(name) : Nil;
}

SWIPTERM_EXPORT void NSBeep(void) {
    __typeof__(&AudioServicesPlaySystemSound) play =
        audio_library() ? dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSound") : nullptr;
    if (play) {
        play(kSystemSoundID_UserPreferredAlert);
    }
}

static NSArray<NSString *> *sound_extensions(void) {
    return @[ @"aiff", @"aif", @"aifc", @"wav", @"caf", @"mp3", @"m4a", @"aac", @"au", @"snd" ];
}

@implementation NSBundle (NSBundleSoundExtensions)

- (NSString *)pathForSoundResource:(NSString *)name {
    if (name.pathExtension.length) {
        NSString *path = [self pathForResource:name ofType:nil];
        if (path) {
            return path;
        }
    }
    for (NSString *extension in sound_extensions()) {
        NSString *path = [self pathForResource:name ofType:extension];
        if (path) {
            return path;
        }
    }
    return nil;
}

@end

SWIPTERM_EXPORT
@interface NSSound : NSObject <NSCopying, NSSecureCoding, AVAudioPlayerDelegate>
@property(nonatomic, readonly, copy) NSString *name;
@property(nonatomic, weak) id delegate;
@property(nonatomic) float volume;
@property(nonatomic) BOOL loops;
@property(nonatomic) NSTimeInterval currentTime;
@property(nonatomic, copy) NSString *playbackDeviceIdentifier;
@property(nonatomic, copy) NSArray *channelMapping;
@end

@interface NSObject (NSSoundDelegate)
- (void)sound:(NSSound *)sound didFinishPlaying:(BOOL)finished;
@end

@implementation NSSound {
    AVAudioPlayer *_player;
    NSURL *_url;
    NSData *_data;
    BOOL _paused;
    // A sound that plays stays alive until it ends.
    NSSound *_playing;
}

static NSMutableDictionary<NSString *, NSSound *> *named_sounds(void) {
    static NSMutableDictionary *sounds;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sounds = [NSMutableDictionary dictionary]; });
    return sounds;
}

+ (NSSound *)soundNamed:(NSString *)name {
    if (name.length == 0) {
        return nil;
    }
    NSMutableDictionary<NSString *, NSSound *> *sounds = named_sounds();
    @synchronized(sounds) {
        NSSound *sound = sounds[name];
        if (sound) {
            return sound;
        }
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        NSString *resource = [NSBundle.mainBundle pathForSoundResource:name];
        if (resource) {
            [candidates addObject:resource];
        }
        for (NSString *library in NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSAllDomainsMask, YES)) {
            NSString *path = [[library stringByAppendingPathComponent:@"Sounds"] stringByAppendingPathComponent:name];
            for (NSString *extension in sound_extensions()) {
                [candidates addObject:[path stringByAppendingPathExtension:extension]];
            }
        }
        for (NSString *path in candidates) {
            if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
                sound = [[self alloc] initWithContentsOfFile:path byReference:YES];
                if (sound && [sound setName:name]) {
                    return sound;
                }
            }
        }
        return nil;
    }
}

+ (NSArray<NSString *> *)soundUnfilteredTypes {
    return @[
        @"public.aiff-audio",
        @"public.aifc-audio",
        @"com.microsoft.waveform-audio",
        @"public.ulaw-audio",
        @"public.mp3",
        @"com.apple.protected-mpeg-4-audio",
        @"public.mpeg-4-audio",
        @"com.apple.coreaudio-format",
        @"com.apple.cocoa.pasteboard.sound",
    ];
}

+ (NSArray *)soundUnfilteredFileTypes {
    return sound_extensions();
}

+ (NSArray *)soundUnfilteredPasteboardTypes {
    return @[ NSSoundPboardType ];
}

+ (NSArray<NSString *> *)readableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return self.soundUnfilteredTypes;
}

+ (BOOL)canInitWithPasteboard:(NSPasteboard *)pasteboard {
    NSMutableSet *types = [NSMutableSet setWithArray:self.soundUnfilteredTypes];
    [types addObject:NSSoundPboardType];
    return [types intersectsSet:[NSSet setWithArray:pasteboard.types ?: @[]]];
}

- (instancetype)initWithPlayer:(AVAudioPlayer *)player {
    self = [super init];
    if (!self || !player) {
        return nil;
    }
    _player = player;
    _volume = 1;
    player.delegate = self;
    return self;
}

- (instancetype)initWithData:(NSData *)data {
    AVAudioPlayer *player = data.length ? [[audio_class(@"AVAudioPlayer") alloc] initWithData:data error:nil] : nil;
    self = [self initWithPlayer:player];
    if (self) {
        _data = [data copy];
    }
    return self;
}

- (instancetype)initWithContentsOfURL:(NSURL *)url byReference:(BOOL)byReference {
    if (!byReference || !url.isFileURL) {
        return [self initWithData:url ? [NSData dataWithContentsOfURL:url] : nil];
    }
    self = [self initWithPlayer:[[audio_class(@"AVAudioPlayer") alloc] initWithContentsOfURL:url error:nil]];
    if (self) {
        _url = [url copy];
    }
    return self;
}

- (instancetype)initWithContentsOfFile:(NSString *)path byReference:(BOOL)byReference {
    return [self initWithContentsOfURL:path ? [NSURL fileURLWithPath:path] : nil byReference:byReference];
}

- (instancetype)initWithPasteboard:(NSPasteboard *)pasteboard {
    for (NSString *type in [NSSound.soundUnfilteredTypes arrayByAddingObject:NSSoundPboardType]) {
        NSData *data = [pasteboard dataForType:type];
        if (data) {
            return [self initWithData:data];
        }
    }
    return nil;
}

- (instancetype)initWithPasteboardPropertyList:(id)propertyList ofType:(NSString *)type {
    return [self initWithData:[propertyList isKindOfClass:NSData.class] ? propertyList : nil];
}

- (NSData *)soundData {
    return _data ?: [NSData dataWithContentsOfURL:_url];
}

- (void)writeToPasteboard:(NSPasteboard *)pasteboard {
    [pasteboard declareTypes:@[ NSSoundPboardType ] owner:nil];
    [pasteboard setData:self.soundData forType:NSSoundPboardType];
}

- (NSArray<NSString *> *)writableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return @[ @"com.apple.cocoa.pasteboard.sound" ];
}

- (id)pasteboardPropertyListForType:(NSString *)type {
    return self.soundData;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    if (_url) {
        [coder encodeObject:_url forKey:@"NSURL"];
    } else {
        [coder encodeObject:_data forKey:@"NSData"];
    }
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSURL *url = [coder decodeObjectOfClass:NSURL.class forKey:@"NSURL"];
    return url ? [self initWithContentsOfURL:url byReference:YES]
               : [self initWithData:[coder decodeObjectOfClass:NSData.class forKey:@"NSData"]];
}

- (id)copyWithZone:(NSZone *)zone {
    NSSound *copy = _url ? [[self.class alloc] initWithContentsOfURL:_url byReference:YES]
                         : [[self.class alloc] initWithData:_data];
    copy.volume = _volume;
    copy.loops = _loops;
    copy.playbackDeviceIdentifier = _playbackDeviceIdentifier;
    return copy;
}

- (BOOL)setName:(NSString *)name {
    NSMutableDictionary<NSString *, NSSound *> *sounds = named_sounds();
    @synchronized(sounds) {
        if (name && sounds[name] && sounds[name] != self) {
            return NO;
        }
        if (_name) {
            [sounds removeObjectForKey:_name];
        }
        _name = [name copy];
        if (name) {
            sounds[name] = self;
        }
        return YES;
    }
}

- (NSTimeInterval)duration {
    return _player.duration;
}

- (NSTimeInterval)currentTime {
    return _player.currentTime;
}

- (void)setCurrentTime:(NSTimeInterval)time {
    _player.currentTime = time;
}

- (void)setVolume:(float)volume {
    _volume = volume;
    _player.volume = volume;
}

- (void)setLoops:(BOOL)loops {
    _loops = loops;
    _player.numberOfLoops = loops ? -1 : 0;
}

- (BOOL)isPlaying {
    return _playing != nil;
}

- (BOOL)play {
    if (_playing || ![_player play]) {
        return NO;
    }
    _playing = self;
    return YES;
}

- (BOOL)pause {
    if (!_playing || _paused) {
        return NO;
    }
    [_player pause];
    _paused = YES;
    return YES;
}

- (BOOL)resume {
    if (!_paused || ![_player play]) {
        return NO;
    }
    _paused = NO;
    return YES;
}

- (void)endPlaying:(BOOL)finished {
    NSSound *sound = self;
    _playing = nil;
    _paused = NO;
    id delegate = _delegate;
    if ([delegate respondsToSelector:@selector(sound:didFinishPlaying:)]) {
        [delegate sound:sound didFinishPlaying:finished];
    }
}

- (BOOL)stop {
    if (!_playing) {
        return NO;
    }
    [_player stop];
    _player.currentTime = 0;
    [self endPlaying:NO];
    return YES;
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)successful {
    if (_playing) {
        [self endPlaying:successful];
    }
}

@end
