#import <AVFAudio/AVFAudio.h>
#include <math.h>
#import "audio.h"
#import "swipterm.h"

#define SPEECH_CONSTANT(name, value) SWIPTERM_EXPORT NSString *const name = value

SPEECH_CONSTANT(NSVoiceName, @"VoiceName");
SPEECH_CONSTANT(NSVoiceIdentifier, @"VoiceIdentifier");
SPEECH_CONSTANT(NSVoiceAge, @"VoiceAge");
SPEECH_CONSTANT(NSVoiceGender, @"VoiceGender");
SPEECH_CONSTANT(NSVoiceDemoText, @"VoiceDemoText");
SPEECH_CONSTANT(NSVoiceLanguage, @"VoiceLanguage");
SPEECH_CONSTANT(NSVoiceLocaleIdentifier, @"VoiceLocaleIdentifier");
SPEECH_CONSTANT(NSVoiceSupportedCharacters, @"VoiceSupportedCharacters");
SPEECH_CONSTANT(NSVoiceIndividuallySpokenCharacters, @"VoiceIndividuallySpokenCharacters");
SPEECH_CONSTANT(NSVoiceGenderNeuter, @"VoiceGenderNeuter");
SPEECH_CONSTANT(NSVoiceGenderMale, @"VoiceGenderMale");
SPEECH_CONSTANT(NSVoiceGenderFemale, @"VoiceGenderFemale");
SPEECH_CONSTANT(NSVoiceGenderNeutral, @"VoiceGenderNeutral");
SPEECH_CONSTANT(NSSpeechDictionaryLocaleIdentifier, @"LocaleIdentifier");
SPEECH_CONSTANT(NSSpeechDictionaryModificationDate, @"ModificationDate");
SPEECH_CONSTANT(NSSpeechDictionaryPronunciations, @"Pronunciations");
SPEECH_CONSTANT(NSSpeechDictionaryAbbreviations, @"Abbreviations");
SPEECH_CONSTANT(NSSpeechDictionaryEntrySpelling, @"Spelling");
SPEECH_CONSTANT(NSSpeechDictionaryEntryPhonemes, @"Phonemes");
SPEECH_CONSTANT(NSSpeechStatusProperty, @"stat");
SPEECH_CONSTANT(NSSpeechErrorsProperty, @"erro");
SPEECH_CONSTANT(NSSpeechInputModeProperty, @"inpt");
SPEECH_CONSTANT(NSSpeechCharacterModeProperty, @"char");
SPEECH_CONSTANT(NSSpeechNumberModeProperty, @"nmbr");
SPEECH_CONSTANT(NSSpeechRateProperty, @"rate");
SPEECH_CONSTANT(NSSpeechPitchBaseProperty, @"pbas");
SPEECH_CONSTANT(NSSpeechPitchModProperty, @"pmod");
SPEECH_CONSTANT(NSSpeechVolumeProperty, @"volm");
SPEECH_CONSTANT(NSSpeechSynthesizerInfoProperty, @"vers");
SPEECH_CONSTANT(NSSpeechRecentSyncProperty, @"sync");
SPEECH_CONSTANT(NSSpeechPhonemeSymbolsProperty, @"phsy");
SPEECH_CONSTANT(NSSpeechCurrentVoiceProperty, @"cvox");
SPEECH_CONSTANT(NSSpeechCommandDelimiterProperty, @"dlim");
SPEECH_CONSTANT(NSSpeechResetProperty, @"rset");
SPEECH_CONSTANT(NSSpeechOutputToFileURLProperty, @"opaf");
SPEECH_CONSTANT(NSSpeechModeText, @"TEXT");
SPEECH_CONSTANT(NSSpeechModePhoneme, @"PHON");
SPEECH_CONSTANT(NSSpeechModeNormal, @"NORM");
SPEECH_CONSTANT(NSSpeechModeLiteral, @"LTRL");
SPEECH_CONSTANT(NSSpeechStatusOutputBusy, @"OutputBusy");
SPEECH_CONSTANT(NSSpeechStatusOutputPaused, @"OutputPaused");
SPEECH_CONSTANT(NSSpeechStatusNumberOfCharactersLeft, @"NumberOfCharactersLeft");
SPEECH_CONSTANT(NSSpeechStatusPhonemeCode, @"PhonemeCode");
SPEECH_CONSTANT(NSSpeechErrorCount, @"Count");
SPEECH_CONSTANT(NSSpeechErrorOldestCode, @"OldestCode");
SPEECH_CONSTANT(NSSpeechErrorOldestCharacterOffset, @"OldestCharacterOffset");
SPEECH_CONSTANT(NSSpeechErrorNewestCode, @"NewestCode");
SPEECH_CONSTANT(NSSpeechErrorNewestCharacterOffset, @"NewestCharacterOffset");
SPEECH_CONSTANT(NSSpeechSynthesizerInfoIdentifier, @"Identifier");
SPEECH_CONSTANT(NSSpeechSynthesizerInfoVersion, @"Version");
SPEECH_CONSTANT(NSSpeechPhonemeInfoOpcode, @"Opcode");
SPEECH_CONSTANT(NSSpeechPhonemeInfoSymbol, @"Symbol");
SPEECH_CONSTANT(NSSpeechPhonemeInfoExample, @"Example");
SPEECH_CONSTANT(NSSpeechPhonemeInfoHiliteStart, @"HiliteStart");
SPEECH_CONSTANT(NSSpeechPhonemeInfoHiliteEnd, @"HiliteEnd");
SPEECH_CONSTANT(NSSpeechCommandPrefix, @"Prefix");
SPEECH_CONSTANT(NSSpeechCommandSuffix, @"Suffix");

typedef struct {
    float rate;
    float volume;
    float pitch;
    BOOL spells;
    BOOL digits;
} SpeechSettings;

// What the voices of the host write.
static const double voice_sample_rate = 22050;

static const SpeechSettings default_settings = {.rate = 175, .volume = 1, .pitch = 44};

// The part of a text between two embedded commands.
@interface SpeechSegment : NSObject {
  @public
    AVSpeechUtterance *utterance;
    // Where in the text of the caller each character of the utterance is.
    NSMutableData *locations;
    NSString *sync;
}
@end

@implementation SpeechSegment
@end

// AVSpeechUtterance has a scale of its own. These are the points at which its voices take as long for a text as those
// of macOS at a number of words per minute.
static float utterance_rate(float words_per_minute) {
    static const float points[][2] = {{0, 0}, {175, 0.5}, {250, 0.56}, {350, 0.65}, {500, 0.76}, {815, 1}};
    for (size_t index = 1; index < sizeof(points) / sizeof(*points); ++index) {
        const float *from = points[index - 1];
        const float *to = points[index];
        if (words_per_minute <= to[0]) {
            return from[1] + (fmaxf(words_per_minute, 0) - from[0]) * (to[1] - from[1]) / (to[0] - from[0]);
        }
    }
    return 1;
}

SWIPTERM_EXPORT
@interface NSSpeechSynthesizer : NSObject <AVSpeechSynthesizerDelegate>
@property(nonatomic, weak) id delegate;
@property(nonatomic) float rate;
@property(nonatomic) float volume;
@property(nonatomic) BOOL usesFeedbackWindow;
@property(class, readonly, copy) NSString *defaultVoice;
- (void)stopSpeaking;
@end

@interface NSObject (NSSpeechSynthesizerDelegate)
- (void)speechSynthesizer:(NSSpeechSynthesizer *)sender didFinishSpeaking:(BOOL)finished;
- (void)speechSynthesizer:(NSSpeechSynthesizer *)sender willSpeakWord:(NSRange)range ofString:(NSString *)string;
- (void)speechSynthesizer:(NSSpeechSynthesizer *)sender didEncounterSyncMessage:(NSString *)message;
@end

static NSUInteger speaking_count;

static AVSpeechSynthesisVoice *find_voice(NSString *name) {
    Class class = audio_class(@"AVSpeechSynthesisVoice");
    if (!name) {
        return [class voiceWithLanguage:nil];
    }
    AVSpeechSynthesisVoice *voice = [class voiceWithIdentifier:name];
    static NSString *const classic = @"com.apple.speech.synthesis.voice.";
    if (voice || ![name hasPrefix:classic]) {
        return voice;
    }
    NSString *root = [name substringFromIndex:classic.length].stringByDeletingPathExtension;
    for (AVSpeechSynthesisVoice *candidate in [class speechVoices]) {
        if ([candidate.name caseInsensitiveCompare:root] == NSOrderedSame) {
            return candidate;
        }
    }
    return nil;
}

@implementation NSSpeechSynthesizer {
    AVSpeechSynthesizer *_synthesizer;
    AVSpeechSynthesisVoice *_voice;
    SpeechSettings _settings;
    float _pitchModulation;
    NSURL *_output;

    NSString *_string;
    NSMutableArray<SpeechSegment *> *_segments;
    // Silence that follows the last segment.
    NSTimeInterval _trailing;
    NSUInteger _position;
    NSString *_sync;
    BOOL _paused;
    void (^_handler)(AVAudioPCMBuffer *);
    // One that speaks stays alive until it has finished.
    NSSpeechSynthesizer *_speaking;
}

+ (NSString *)defaultVoice {
    return find_voice(nil).identifier;
}

+ (NSArray<NSString *> *)availableVoices {
    return [[audio_class(@"AVSpeechSynthesisVoice") speechVoices] valueForKey:@"identifier"] ?: @[];
}

+ (BOOL)isAnyApplicationSpeaking {
    return speaking_count != 0;
}

+ (NSDictionary<NSString *, id> *)attributesForVoice:(NSString *)name {
    AVSpeechSynthesisVoice *voice = name ? find_voice(name) : nil;
    if (!voice) {
        return @{};
    }
    NSString *genders[] = {NSVoiceGenderNeuter, NSVoiceGenderMale, NSVoiceGenderFemale};
    NSArray *characters = @[ @{@"UnicodeCharBegin" : @33, @"UnicodeCharEnd" : @0xFFFF} ];
    return @{
        NSVoiceIdentifier : voice.identifier,
        NSVoiceName : voice.name,
        NSVoiceGender : (NSUInteger)voice.gender < 3 ? genders[voice.gender] : NSVoiceGenderNeuter,
        NSVoiceLanguage : voice.language,
        NSVoiceLocaleIdentifier : [voice.language stringByReplacingOccurrencesOfString:@"-" withString:@"_"],
        NSVoiceDemoText : [voice.language hasPrefix:@"en"] ? [NSString
                                                                 stringWithFormat:@"Hello! My name is %@.", voice.name]
                                                           : voice.name,
        NSVoiceSupportedCharacters : characters,
        NSVoiceIndividuallySpokenCharacters : characters,
    };
}

- (instancetype)init {
    return [self initWithVoice:nil];
}

- (instancetype)initWithVoice:(NSString *)voice {
    self = [super init];
    if (!self || !(_synthesizer = [audio_class(@"AVSpeechSynthesizer") new])) {
        return nil;
    }
    _synthesizer.delegate = self;
    _settings = default_settings;
    _pitchModulation = 20;
    return [self setVoice:voice] ? self : nil;
}

- (NSString *)voice {
    return _voice.identifier;
}

- (BOOL)setVoice:(NSString *)name {
    AVSpeechSynthesisVoice *voice = find_voice(name);
    if (_speaking || (name && !voice)) {
        return NO;
    }
    _voice = voice;
    return YES;
}

- (float)rate {
    return _settings.rate;
}

- (void)setRate:(float)rate {
    _settings.rate = rate;
}

- (float)volume {
    return _settings.volume;
}

- (void)setVolume:(float)volume {
    _settings.volume = fminf(fmaxf(volume, 0), 1);
}

- (void)addSpeechDictionary:(NSDictionary *)dictionary {
}

- (NSString *)phonemesFromText:(NSString *)text {
    return @"";
}

// MARK: - Text

- (void)addText:(NSRange)range
       settings:(const SpeechSettings *)settings
          delay:(NSTimeInterval)delay
           sync:(NSString *)sync {
    SpeechSegment *segment = [SpeechSegment new];
    segment->sync = sync;
    segment->locations = [NSMutableData data];
    NSString *text = [_string substringWithRange:range];
    NSMutableString *spoken = [NSMutableString string];
    for (NSUInteger index = 0; index < text.length; ++index) {
        unichar character = [text characterAtIndex:index];
        NSUInteger location = range.location + index;
        BOOL digit = character >= '0' && character <= '9';
        if ((settings->spells || (settings->digits && digit)) && spoken.length) {
            [spoken appendString:@" "];
            [segment->locations appendBytes:&location length:sizeof(location)];
        }
        [spoken appendFormat:@"%C", character];
        [segment->locations appendBytes:&location length:sizeof(location)];
    }

    AVSpeechUtterance *utterance = [audio_class(@"AVSpeechUtterance") speechUtteranceWithString:spoken];
    utterance.voice = _voice;
    utterance.rate = utterance_rate(settings->rate);
    utterance.volume = settings->volume;
    utterance.pitchMultiplier = fminf(fmaxf(exp2f((settings->pitch - default_settings.pitch) / 12), 0.5), 2);
    utterance.preUtteranceDelay = delay;
    segment->utterance = utterance;
    [_segments addObject:segment];
}

static void adjust(float *value, NSString *argument) {
    BOOL relative = [argument hasPrefix:@"+"] || [argument hasPrefix:@"-"];
    *value = (relative ? *value : 0) + argument.floatValue;
}

- (void)parse {
    _segments = [NSMutableArray array];
    SpeechSettings settings = _settings;
    NSTimeInterval delay = 0;
    NSString *sync = nil;
    NSCharacterSet *blanks = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    for (NSUInteger start = 0; start < _string.length;) {
        NSRange rest = NSMakeRange(start, _string.length - start);
        NSRange open = [_string rangeOfString:@"[[" options:NSLiteralSearch range:rest];
        NSRange close = open.length
                            ? [_string rangeOfString:@"]]"
                                             options:NSLiteralSearch
                                               range:NSMakeRange(open.location, NSMaxRange(rest) - open.location)]
                            : open;
        NSRange text = NSMakeRange(start, (close.length ? open.location : _string.length) - start);
        if ([[_string substringWithRange:text] stringByTrimmingCharactersInSet:blanks].length) {
            [self addText:text settings:&settings delay:delay sync:sync];
            delay = 0;
            sync = nil;
        }
        if (!close.length) {
            break;
        }
        start = NSMaxRange(close);
        NSRange body = NSMakeRange(NSMaxRange(open), close.location - NSMaxRange(open));
        for (NSString *command in [[_string substringWithRange:body] componentsSeparatedByString:@";"]) {
            NSString *trimmed = [command stringByTrimmingCharactersInSet:blanks];
            if (trimmed.length < 4) {
                continue;
            }
            NSString *name = [trimmed substringToIndex:4].lowercaseString;
            NSString *argument = [[trimmed substringFromIndex:4] stringByTrimmingCharactersInSet:blanks];
            if ([name isEqualToString:@"slnc"]) {
                delay += argument.doubleValue / 1000;
            } else if ([name isEqualToString:NSSpeechRateProperty]) {
                adjust(&settings.rate, argument);
            } else if ([name isEqualToString:NSSpeechVolumeProperty]) {
                adjust(&settings.volume, argument);
            } else if ([name isEqualToString:NSSpeechPitchBaseProperty]) {
                adjust(&settings.pitch, argument);
            } else if ([name isEqualToString:NSSpeechCharacterModeProperty]) {
                settings.spells = [argument caseInsensitiveCompare:NSSpeechModeLiteral] == NSOrderedSame;
            } else if ([name isEqualToString:NSSpeechNumberModeProperty]) {
                settings.digits = [argument caseInsensitiveCompare:NSSpeechModeLiteral] == NSOrderedSame;
            } else if ([name isEqualToString:NSSpeechResetProperty]) {
                settings = _settings;
            } else if ([name isEqualToString:NSSpeechRecentSyncProperty]) {
                sync = argument;
            }
        }
    }
    _trailing = delay;
}

// MARK: - Speaking

- (BOOL)isSpeaking {
    return _speaking != nil;
}

- (void)finish:(BOOL)finished {
    if (!_speaking) {
        return;
    }
    NSSpeechSynthesizer *synthesizer = self;
    _speaking = nil;
    _handler = nil;
    _segments = nil;
    _paused = NO;
    --speaking_count;
    id delegate = _delegate;
    if ([delegate respondsToSelector:@selector(speechSynthesizer:didFinishSpeaking:)]) {
        [delegate speechSynthesizer:synthesizer didFinishSpeaking:finished];
    }
}

- (void)writeSilence:(NSTimeInterval)duration format:(AVAudioFormat *)format {
    AVAudioFrameCount frames = (AVAudioFrameCount)(duration * format.sampleRate);
    if (!frames) {
        return;
    }
    AVAudioPCMBuffer *silence = [[audio_class(@"AVAudioPCMBuffer") alloc] initWithPCMFormat:format
                                                                              frameCapacity:frames];
    silence.frameLength = frames;
    for (UInt32 index = 0; index < silence.mutableAudioBufferList->mNumberBuffers; ++index) {
        AudioBuffer *buffer = &silence.mutableAudioBufferList->mBuffers[index];
        memset(buffer->mData, 0, buffer->mDataByteSize);
    }
    _handler(silence);
}

- (BOOL)_startSpeakingString:(NSString *)string buffers:(void (^)(AVAudioPCMBuffer *))handler {
    [self stopSpeaking];
    if (!string.length) {
        return NO;
    }
    _string = [string copy];
    _position = 0;
    [self parse];
    _handler = [handler copy];
    _speaking = self;
    ++speaking_count;
    if (!_segments.count) {
        [self finishAfter:handler ? 0 : _trailing];
        return YES;
    }
    if (!handler) {
        for (SpeechSegment *segment in _segments) {
            [_synthesizer speakUtterance:segment->utterance];
        }
        return YES;
    }
    __weak NSSpeechSynthesizer *weak = self;
    __block AVAudioFormat *format;
    for (SpeechSegment *segment in _segments) {
        __block BOOL started = NO;
        [_synthesizer writeUtterance:segment->utterance
                    toBufferCallback:^(AVAudioBuffer *buffer) {
                        NSSpeechSynthesizer *self = weak;
                        AVAudioPCMBuffer *samples = (AVAudioPCMBuffer *)buffer;
                        if (!self || !self->_handler || !samples.frameLength) {
                            return;
                        }
                        format = samples.format;
                        if (!started) {
                            started = YES;
                            [self writeSilence:segment->utterance.preUtteranceDelay format:format];
                        }
                        self->_handler(samples);
                    }];
    }
    return YES;
}

- (void)finishAfter:(NSTimeInterval)delay {
    // Not a timer, which does not end -[NSRunLoop runMode:beforeDate:].
    NSMutableArray *segments = _segments;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_segments == segments) {
            [self finish:YES];
        }
    });
}

- (BOOL)startSpeakingString:(NSString *)string {
    NSURL *output = _output;
    _output = nil;
    return output ? [self startSpeakingString:string toURL:output] : [self _startSpeakingString:string buffers:nil];
}

- (BOOL)startSpeakingString:(NSString *)string toURL:(NSURL *)url {
    if (!url || !_voice) {
        return NO;
    }
    __block AVAudioFile *file;
    AudioStreamBasicDescription description = {
        .mSampleRate = voice_sample_rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2,
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 16,
    };
    AVAudioFormat *format = [[audio_class(@"AVAudioFormat") alloc] initWithStreamDescription:&description];
    file = [[audio_class(@"AVAudioFile") alloc] initForWriting:url
                                                      settings:format.settings
                                                  commonFormat:AVAudioPCMFormatFloat32
                                                   interleaved:NO
                                                         error:nil];
    if (!file) {
        return NO;
    }
    return [self _startSpeakingString:string
                              buffers:^(AVAudioPCMBuffer *buffer) { [file writeFromBuffer:buffer error:nil]; }];
}

static AVSpeechBoundary speech_boundary(NSUInteger boundary) {
    return boundary == 0 ? AVSpeechBoundaryImmediate : AVSpeechBoundaryWord;
}

- (void)stopSpeaking {
    [self stopSpeakingAtBoundary:0];
}

- (void)stopSpeakingAtBoundary:(NSUInteger)boundary {
    if (_speaking) {
        [_synthesizer stopSpeakingAtBoundary:speech_boundary(boundary)];
        [self finish:NO];
    }
}

- (void)pauseSpeakingAtBoundary:(NSUInteger)boundary {
    _paused = [_synthesizer pauseSpeakingAtBoundary:speech_boundary(boundary)];
}

- (void)continueSpeaking {
    [_synthesizer continueSpeaking];
    _paused = NO;
}

- (SpeechSegment *)segmentOf:(AVSpeechUtterance *)utterance {
    for (SpeechSegment *segment in _segments) {
        if (segment->utterance == utterance) {
            return segment;
        }
    }
    return nil;
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didStartSpeechUtterance:(AVSpeechUtterance *)utterance {
    SpeechSegment *segment = [self segmentOf:utterance];
    if (segment && segment->sync) {
        _sync = segment->sync;
        id delegate = _delegate;
        if ([delegate respondsToSelector:@selector(speechSynthesizer:didEncounterSyncMessage:)]) {
            [delegate speechSynthesizer:self didEncounterSyncMessage:_sync];
        }
    }
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer
    willSpeakRangeOfSpeechString:(NSRange)range
                       utterance:(AVSpeechUtterance *)utterance {
    SpeechSegment *segment = [self segmentOf:utterance];
    const NSUInteger *locations = segment ? segment->locations.bytes : nullptr;
    if (!range.length || !locations || NSMaxRange(range) > segment->locations.length / sizeof(*locations)) {
        return;
    }
    NSUInteger first = locations[range.location];
    NSRange word = NSMakeRange(first, locations[NSMaxRange(range) - 1] + 1 - first);
    _position = NSMaxRange(word);
    id delegate = _delegate;
    if ([delegate respondsToSelector:@selector(speechSynthesizer:willSpeakWord:ofString:)]) {
        [delegate speechSynthesizer:self willSpeakWord:word ofString:_string];
    }
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didFinishSpeechUtterance:(AVSpeechUtterance *)utterance {
    SpeechSegment *last = _segments.lastObject;
    if (!last || last->utterance != utterance) {
        return;
    }
    if (_handler) {
        [self writeSilence:_trailing
                    format:[[audio_class(@"AVAudioFormat") alloc] initStandardFormatWithSampleRate:voice_sample_rate
                                                                                          channels:1]];
        [self finish:YES];
    } else {
        [self finishAfter:_trailing];
    }
}

// MARK: - Properties

static BOOL property_error(NSError **error) {
    if (error) {
        *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:paramErr userInfo:nil];
    }
    return NO;
}

- (id)objectForProperty:(NSString *)property error:(NSError **)error {
    if ([property isEqualToString:NSSpeechStatusProperty]) {
        return @{
            NSSpeechStatusOutputBusy : @(_speaking != nil),
            NSSpeechStatusOutputPaused : @(_paused),
            NSSpeechStatusNumberOfCharactersLeft : _speaking ? @(_string.length - _position) : @0,
            NSSpeechStatusPhonemeCode : @-1,
        };
    }
    if ([property isEqualToString:NSSpeechInputModeProperty]) {
        return NSSpeechModeText;
    }
    if ([property isEqualToString:NSSpeechCharacterModeProperty]) {
        return _settings.spells ? NSSpeechModeLiteral : NSSpeechModeNormal;
    }
    if ([property isEqualToString:NSSpeechNumberModeProperty]) {
        return _settings.digits ? NSSpeechModeLiteral : NSSpeechModeNormal;
    }
    if ([property isEqualToString:NSSpeechRateProperty]) {
        return @(_settings.rate);
    }
    if ([property isEqualToString:NSSpeechPitchBaseProperty]) {
        return @(_settings.pitch);
    }
    if ([property isEqualToString:NSSpeechPitchModProperty]) {
        return @(_pitchModulation);
    }
    if ([property isEqualToString:NSSpeechVolumeProperty]) {
        return @(_settings.volume);
    }
    if ([property isEqualToString:NSSpeechRecentSyncProperty] && _sync) {
        return _sync;
    }
    property_error(error);
    return nil;
}

- (BOOL)setObject:(id)object forProperty:(NSString *)property error:(NSError **)error {
    if ([property isEqualToString:NSSpeechCharacterModeProperty]) {
        _settings.spells = [object isEqual:NSSpeechModeLiteral];
    } else if ([property isEqualToString:NSSpeechNumberModeProperty]) {
        _settings.digits = [object isEqual:NSSpeechModeLiteral];
    } else if ([property isEqualToString:NSSpeechRateProperty]) {
        self.rate = [object floatValue];
    } else if ([property isEqualToString:NSSpeechPitchBaseProperty]) {
        _settings.pitch = [object floatValue];
    } else if ([property isEqualToString:NSSpeechPitchModProperty]) {
        _pitchModulation = [object floatValue];
    } else if ([property isEqualToString:NSSpeechVolumeProperty]) {
        self.volume = [object floatValue];
    } else if ([property isEqualToString:NSSpeechResetProperty]) {
        _settings = default_settings;
        _pitchModulation = 20;
    } else if ([property isEqualToString:NSSpeechOutputToFileURLProperty]) {
        _output = [object copy];
    } else {
        return property_error(error);
    }
    return YES;
}

@end
