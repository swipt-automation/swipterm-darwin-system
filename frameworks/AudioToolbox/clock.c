#include <AudioToolbox/AudioToolbox.h>
#include <AudioToolbox/CoreAudioClock.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreMIDI/CoreMIDI.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include "swipterm.h"

typedef struct listener {
    CAClockListenerProc proc;
    void *context;
    struct listener *next;
} listener;

typedef struct {
    MIDIEndpointRef *endpoints;
    UInt32 count;
    // The next message to send, in units of the timeline: 24 for each beat of the clock, 4 for each frame of the code.
    SInt64 next;
} destinations;

struct OpaqueCAClock {
    os_unfair_lock lock;

    CAClockTimebase timebase;
    AudioDeviceID device;
    AudioUnit unit;
    Float64 device_rate;

    CAClockSyncMode sync_mode;
    MIDIEndpointRef sync_source;
    CAClockSeconds freewheel;

    CAClockSMPTEFormat smpte_format;
    CAClockSeconds smpte_offset;

    CATempoMapEntry *tempos;
    UInt32 tempo_count;
    CAMeterTrackEntry *meters;
    UInt32 meter_count;
    CFStringRef name;

    destinations beat_clock;
    destinations time_code;
    UInt32 sends_song_position;

    bool armed;
    bool running;
    Float64 rate;
    CAClockSeconds start;
    // Where the timeline was at a moment of the timebase while the clock runs.
    CAClockSeconds anchor;
    CAClockSeconds anchor_host;
    CAClockSamples anchor_sample;
    bool anchor_on_device;

    bool tempo_overridden;
    CAClockTempo override_tempo;
    CAClockBeats override_beats;
    CAClockSeconds override_seconds;

    // The state of the external transport.
    bool beat_clock_pending;
    CAClockBeats song_position;
    UInt64 ticks;
    CAClockSeconds last_tick;
    CAClockSeconds tick_interval;
    UInt8 quarter_frames[8];
    UInt32 quarter_count;
    CAClockSeconds last_code;
    CAClockSeconds last_code_time;
    bool reported_format;

    MIDIClientRef midi_client;
    MIDIPortRef midi_input;
    MIDIPortRef midi_output;

    dispatch_queue_t queue;
    dispatch_source_t timer;
    listener *listeners;
};

typedef struct {
    CAClockMessage items[4];
    UInt32 count;
} messages;

static const UInt64 timer_interval = 5 * NSEC_PER_MSEC;
static const CAClockSeconds send_ahead = 0.02;

static Float64 ticks_per_second(void) {
    static Float64 value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_timebase_info_data_t info;
        mach_timebase_info(&info);
        value = 1e9 * info.denom / info.numer;
    });
    return value;
}

static CAClockSeconds host_seconds(UInt64 time) {
    return (Float64)time / ticks_per_second();
}

static UInt64 host_ticks(CAClockSeconds time) {
    return time > 0 ? (UInt64)(time * ticks_per_second()) : 0;
}

static CAClockSeconds now(void) {
    return host_seconds(mach_absolute_time());
}

// MARK: - CoreMIDI

static struct {
    __typeof__(&MIDIClientCreate) client_create;
    __typeof__(&MIDIClientDispose) client_dispose;
    __typeof__(&MIDIInputPortCreate) input_create;
    __typeof__(&MIDIOutputPortCreate) output_create;
    __typeof__(&MIDIPortConnectSource) connect;
    __typeof__(&MIDIPortDisconnectSource) disconnect;
    __typeof__(&MIDISend) send;
    __typeof__(&MIDIReceived) received;
    __typeof__(&MIDIObjectGetIntegerProperty) get_integer;
    __typeof__(&MIDIObjectFindByUniqueID) find;
    const CFStringRef *unique_id;
} midi;

static bool load_midi(void) {
    static bool loaded;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *library = dlopen("/System/Library/Frameworks/CoreMIDI.framework/Versions/A/CoreMIDI", RTLD_LAZY);
        if (library == nullptr) {
            return;
        }
        midi.client_create = dlsym(library, "MIDIClientCreate");
        midi.client_dispose = dlsym(library, "MIDIClientDispose");
        midi.input_create = dlsym(library, "MIDIInputPortCreate");
        midi.output_create = dlsym(library, "MIDIOutputPortCreate");
        midi.connect = dlsym(library, "MIDIPortConnectSource");
        midi.disconnect = dlsym(library, "MIDIPortDisconnectSource");
        midi.send = dlsym(library, "MIDISend");
        midi.received = dlsym(library, "MIDIReceived");
        midi.get_integer = dlsym(library, "MIDIObjectGetIntegerProperty");
        midi.find = dlsym(library, "MIDIObjectFindByUniqueID");
        midi.unique_id = dlsym(library, "kMIDIPropertyUniqueID");
        loaded = true;
    });
    return loaded;
}

static void midi_received(const MIDIPacketList *packets, void *context, void *) {
    CAClockParseMIDI(context, packets);
}

static OSStatus midi_client(CAClockRef clock) {
    if (!load_midi()) {
        return kAudio_UnimplementedError;
    }
    return clock->midi_client ? noErr : midi.client_create(CFSTR("CAClock"), nullptr, nullptr, &clock->midi_client);
}

static OSStatus set_sync_source(CAClockRef clock, MIDIEndpointRef source) {
    OSStatus status = midi_client(clock);
    if (!status && !clock->midi_input) {
        status = midi.input_create(clock->midi_client, CFSTR("CAClock"), midi_received, clock, &clock->midi_input);
    }
    if (status) {
        return status;
    }
    if (clock->sync_source) {
        midi.disconnect(clock->midi_input, clock->sync_source);
        clock->sync_source = 0;
    }
    if (source) {
        status = midi.connect(clock->midi_input, source, nullptr);
        if (!status) {
            clock->sync_source = source;
        }
    }
    return status ? kCAClock_InvalidSyncSourceError : noErr;
}

static void send(CAClockRef clock, const destinations *to, CAClockSeconds time, const UInt8 *bytes, UInt16 length) {
    MIDIPacketList list = {.numPackets = 1};
    MIDIPacket *packet = list.packet;
    packet->timeStamp = host_ticks(time);
    packet->length = length;
    memcpy(packet->data, bytes, length);
    for (UInt32 index = 0; index < to->count; ++index) {
        MIDIEndpointRef endpoint = to->endpoints[index];
        SInt32 identifier = 0;
        MIDIObjectRef object;
        MIDIObjectType type = kMIDIObjectType_Destination;
        if (!midi.get_integer(endpoint, *midi.unique_id, &identifier)) {
            midi.find(identifier, &object, &type);
        }
        if (type == kMIDIObjectType_Source) {
            midi.received(endpoint, &list);
        } else {
            midi.send(clock->midi_output, endpoint, &list);
        }
    }
}

// MARK: - The timeline

static CAClockTempo tempo_at(CAClockRef clock, CAClockBeats beats, CAClockBeats *since) {
    if (clock->tempo_overridden && beats >= clock->override_beats) {
        *since = clock->override_beats;
        return clock->override_tempo;
    }
    const CATempoMapEntry *entry = clock->tempos;
    for (UInt32 index = 1; index < clock->tempo_count && clock->tempos[index].beats <= beats; ++index) {
        entry = &clock->tempos[index];
    }
    *since = entry->beats;
    return entry->tempoBPM;
}

static CAClockSeconds beats_to_seconds(CAClockRef clock, CAClockBeats beats) {
    if (clock->tempo_overridden && beats >= clock->override_beats) {
        return clock->override_seconds + (beats - clock->override_beats) * 60 / clock->override_tempo;
    }
    CAClockSeconds seconds = 0;
    CAClockBeats from = 0;
    CAClockTempo tempo = clock->tempos[0].tempoBPM;
    for (UInt32 index = 1; index < clock->tempo_count && clock->tempos[index].beats < beats; ++index) {
        seconds += (clock->tempos[index].beats - from) * 60 / tempo;
        from = clock->tempos[index].beats;
        tempo = clock->tempos[index].tempoBPM;
    }
    return seconds + (beats - from) * 60 / tempo;
}

static CAClockBeats seconds_to_beats(CAClockRef clock, CAClockSeconds seconds) {
    if (clock->tempo_overridden && seconds >= clock->override_seconds) {
        return clock->override_beats + (seconds - clock->override_seconds) * clock->override_tempo / 60;
    }
    CAClockSeconds from = 0;
    CAClockBeats beats = 0;
    CAClockTempo tempo = clock->tempos[0].tempoBPM;
    for (UInt32 index = 1; index < clock->tempo_count; ++index) {
        CAClockSeconds change = from + (clock->tempos[index].beats - beats) * 60 / tempo;
        if (change >= seconds) {
            break;
        }
        from = change;
        beats = clock->tempos[index].beats;
        tempo = clock->tempos[index].tempoBPM;
    }
    return beats + (seconds - from) * tempo / 60;
}

static bool device_time(CAClockRef clock, const AudioTimeStamp *time, AudioTimeStamp *translated) {
    return clock->timebase != kCAClockTimebase_HostTime && clock->device != kAudioObjectUnknown &&
           AudioDeviceTranslateTime(clock->device, time, translated) == noErr;
}

static bool device_sample(CAClockRef clock, CAClockSeconds host, CAClockSamples *sample) {
    AudioTimeStamp time = {.mHostTime = host_ticks(host), .mFlags = kAudioTimeStampHostTimeValid};
    AudioTimeStamp translated = {.mFlags = kAudioTimeStampSampleTimeValid};
    if (!device_time(clock, &time, &translated)) {
        return false;
    }
    *sample = translated.mSampleTime;
    return true;
}

static void set_anchor(CAClockRef clock, CAClockSeconds position, CAClockSeconds host) {
    clock->anchor = position;
    clock->anchor_host = host;
    clock->anchor_on_device = device_sample(clock, host, &clock->anchor_sample);
}

static CAClockSeconds position_at(CAClockRef clock, CAClockSeconds host) {
    if (!clock->running) {
        return clock->start + (host - now()) * clock->rate;
    }
    CAClockSamples sample;
    CAClockSeconds elapsed = clock->anchor_on_device && device_sample(clock, host, &sample)
                                 ? (sample - clock->anchor_sample) / clock->device_rate
                                 : host - clock->anchor_host;
    return clock->anchor + elapsed * clock->rate;
}

static CAClockSeconds host_at(CAClockRef clock, CAClockSeconds position) {
    if (!clock->running) {
        return now() + (position - clock->start) / clock->rate;
    }
    CAClockSeconds elapsed = (position - clock->anchor) / clock->rate;
    if (clock->anchor_on_device) {
        AudioTimeStamp time = {
            .mSampleTime = clock->anchor_sample + elapsed * clock->device_rate,
            .mFlags = kAudioTimeStampSampleTimeValid,
        };
        AudioTimeStamp translated = {.mFlags = kAudioTimeStampHostTimeValid};
        if (device_time(clock, &time, &translated)) {
            return host_seconds(translated.mHostTime);
        }
    }
    return clock->anchor_host + elapsed;
}

// MARK: - SMPTE

typedef struct {
    UInt32 frames;
    bool drops;
    bool slowed;
} smpte_rate;

static const smpte_rate smpte_rates[] = {
    [kSMPTETimeType24] = {24, false, false},    [kSMPTETimeType25] = {25, false, false},
    [kSMPTETimeType30Drop] = {30, true, false}, [kSMPTETimeType30] = {30, false, false},
    [kSMPTETimeType2997] = {30, false, true},   [kSMPTETimeType2997Drop] = {30, true, true},
    [kSMPTETimeType60] = {60, false, false},    [kSMPTETimeType5994] = {60, false, true},
    [kSMPTETimeType60Drop] = {60, true, false}, [kSMPTETimeType5994Drop] = {60, true, true},
    [kSMPTETimeType50] = {50, false, false},    [kSMPTETimeType2398] = {24, false, true},
};

static Float64 frames_per_second(CAClockSMPTEFormat format) {
    return smpte_rates[format].slowed ? smpte_rates[format].frames * 1000 / 1001.0 : smpte_rates[format].frames;
}

static OSStatus seconds_to_smpte(CAClockSMPTEFormat format, CAClockSeconds seconds, UInt16 divisor, SMPTETime *time) {
    if (divisor == 0) {
        return kCAClock_InvalidSMPTEFormatError;
    }
    const smpte_rate *rate = &smpte_rates[format];
    // Drop frame codes skip the first two numbers, four at 60 frames, of each minute that is not a multiple of ten.
    SInt64 dropped = rate->drops ? rate->frames / 15 : 0;
    SInt64 minute = rate->frames * 60 - dropped;
    SInt64 ten_minutes = minute * 10 + dropped;
    SInt64 day = ten_minutes * 6 * 24;
    SInt64 units = (SInt64)floor(seconds * frames_per_second(format) * divisor + 1e-6);
    SInt64 frame = units / divisor - (units % divisor < 0);
    SInt64 subframe = units - frame * divisor;
    frame = (frame % day + day) % day;
    if (dropped) {
        SInt64 rest = frame % ten_minutes;
        frame += frame / ten_minutes * 9 * dropped;
        if (rest >= minute + dropped) {
            frame += (rest - dropped) / minute * dropped;
        }
    }
    *time = (SMPTETime){
        .mSubframes = (SInt16)subframe,
        .mSubframeDivisor = (SInt16)divisor,
        .mType = format,
        .mFlags = kSMPTETimeValid,
        .mHours = (SInt16)(frame / rate->frames / 3600),
        .mMinutes = (SInt16)(frame / rate->frames / 60 % 60),
        .mSeconds = (SInt16)(frame / rate->frames % 60),
        .mFrames = (SInt16)(frame % rate->frames),
    };
    return noErr;
}

static CAClockSeconds smpte_to_seconds(CAClockSMPTEFormat format, const SMPTETime *time) {
    const smpte_rate *rate = &smpte_rates[format];
    SInt64 minutes = time->mHours * 60 + time->mMinutes;
    SInt64 frames = (minutes * 60 + time->mSeconds) * rate->frames + time->mFrames;
    if (rate->drops) {
        frames -= (minutes - minutes / 10) * (rate->frames / 15);
    }
    Float64 subframes = time->mSubframeDivisor ? (Float64)time->mSubframes / time->mSubframeDivisor : 0;
    return ((Float64)frames + subframes) / frames_per_second(format);
}

// MARK: - Conversion

static OSStatus to_position(CAClockRef clock, const CAClockTime *time, CAClockSeconds *position) {
    switch (time->format) {
    case kCAClockTimeFormat_HostTime:
        *position = position_at(clock, host_seconds(time->time.hostTime));
        return noErr;
    case kCAClockTimeFormat_AbsoluteSeconds:
        *position = position_at(clock, time->time.seconds);
        return noErr;
    case kCAClockTimeFormat_Samples:
        if (clock->timebase == kCAClockTimebase_HostTime) {
            *position = time->time.samples / ticks_per_second();
        } else {
            AudioTimeStamp sample = {.mSampleTime = time->time.samples, .mFlags = kAudioTimeStampSampleTimeValid};
            AudioTimeStamp host = {.mFlags = kAudioTimeStampHostTimeValid};
            if (!device_time(clock, &sample, &host)) {
                return kCAClock_InvalidUnitError;
            }
            *position = position_at(clock, host_seconds(host.mHostTime));
        }
        return noErr;
    case kCAClockTimeFormat_Beats:
        *position = beats_to_seconds(clock, time->time.beats);
        return noErr;
    case kCAClockTimeFormat_Seconds:
        *position = time->time.seconds;
        return noErr;
    case kCAClockTimeFormat_SMPTESeconds:
        *position = time->time.seconds - clock->smpte_offset;
        return noErr;
    case kCAClockTimeFormat_SMPTETime:
        *position = smpte_to_seconds(clock->smpte_format, &time->time.smpte) - clock->smpte_offset;
        return noErr;
    default:
        return kCAClock_InvalidTimeFormatError;
    }
}

static OSStatus from_position(CAClockRef clock, CAClockSeconds position, CAClockTimeFormat format, CAClockTime *time) {
    CAClockTime result = {.format = format};
    switch (format) {
    case kCAClockTimeFormat_HostTime:
        result.time.hostTime = host_ticks(host_at(clock, position));
        break;
    case kCAClockTimeFormat_AbsoluteSeconds:
        result.time.seconds = host_at(clock, position);
        break;
    case kCAClockTimeFormat_Samples:
        if (clock->timebase == kCAClockTimebase_HostTime) {
            result.time.samples = position * ticks_per_second();
        } else if (!device_sample(clock, host_at(clock, position), &result.time.samples)) {
            return kCAClock_InvalidUnitError;
        }
        break;
    case kCAClockTimeFormat_Beats:
        result.time.beats = seconds_to_beats(clock, position);
        break;
    case kCAClockTimeFormat_Seconds:
        result.time.seconds = position;
        break;
    case kCAClockTimeFormat_SMPTESeconds:
        result.time.seconds = position + clock->smpte_offset;
        break;
    case kCAClockTimeFormat_SMPTETime: {
        OSStatus status = seconds_to_smpte(clock->smpte_format, position + clock->smpte_offset, 80, &result.time.smpte);
        if (status) {
            return status;
        }
        break;
    }
    default:
        return kCAClock_InvalidTimeFormatError;
    }
    *time = result;
    return noErr;
}

// MARK: - Transport

static void add_message(messages *pending, CAClockMessage message) {
    pending->items[pending->count++] = message;
}

static void unlock_and_send(CAClockRef clock, const messages *pending) {
    UInt32 count = 0;
    for (const listener *item = clock->listeners; pending->count && item; item = item->next) {
        ++count;
    }
    listener called[count + 1];
    count = 0;
    for (const listener *item = clock->listeners; pending->count && item; item = item->next) {
        called[count++] = *item;
    }
    os_unfair_lock_unlock(&clock->lock);
    const void *no_parameter = nullptr;
    for (UInt32 message = 0; message < pending->count; ++message) {
        for (UInt32 index = 0; index < count; ++index) {
            called[index].proc(called[index].context, pending->items[message], no_parameter);
        }
    }
}

static void send_full_code(CAClockRef clock, CAClockSeconds position, CAClockSeconds time) {
    SMPTETime code;
    if (clock->time_code.count == 0 ||
        seconds_to_smpte(clock->smpte_format, position + clock->smpte_offset, 1, &code)) {
        return;
    }
    const smpte_rate *rate = &smpte_rates[clock->smpte_format];
    UInt8 type = rate->drops ? 2 : rate->frames == 24 ? 0 : rate->frames == 25 ? 1 : 3;
    UInt8 bytes[] = {
        0xF0,
        0x7F,
        0x7F,
        0x01,
        0x01,
        (UInt8)(type << 5 | code.mHours),
        (UInt8)code.mMinutes,
        (UInt8)code.mSeconds,
        (UInt8)code.mFrames,
        0xF7,
    };
    send(clock, &clock->time_code, time, bytes, sizeof(bytes));
}

static void send_quarter_frame(CAClockRef clock, SInt64 quarter, CAClockSeconds time) {
    // The eight messages together describe the frame at which the first of them is sent.
    UInt8 piece = (UInt8)(quarter & 7);
    SMPTETime code;
    seconds_to_smpte(clock->smpte_format,
                     (Float64)(quarter - piece) / 4 / frames_per_second(clock->smpte_format) + 1e-6, 1, &code);
    const smpte_rate *rate = &smpte_rates[clock->smpte_format];
    UInt8 type = rate->drops ? 2 : rate->frames == 24 ? 0 : rate->frames == 25 ? 1 : 3;
    UInt8 values[] = {
        code.mFrames & 15,  (UInt8)(code.mFrames >> 4),  code.mSeconds & 15, (UInt8)(code.mSeconds >> 4),
        code.mMinutes & 15, (UInt8)(code.mMinutes >> 4), code.mHours & 15,   (UInt8)(type << 1 | code.mHours >> 4),
    };
    send(clock, &clock->time_code, time, (const UInt8[]){0xF1, (UInt8)(piece << 4 | values[piece])}, 2);
}

static void transmit(CAClockRef clock) {
    CAClockSeconds until = position_at(clock, now() + send_ahead);
    if (clock->beat_clock.count) {
        SInt64 last = (SInt64)floor(seconds_to_beats(clock, until) * 24);
        for (; clock->beat_clock.next <= last; ++clock->beat_clock.next) {
            CAClockSeconds time = host_at(clock, beats_to_seconds(clock, (Float64)clock->beat_clock.next / 24));
            send(clock, &clock->beat_clock, time, (const UInt8[]){0xF8}, 1);
        }
    }
    if (clock->time_code.count && smpte_rates[clock->smpte_format].frames <= 30) {
        Float64 quarters = frames_per_second(clock->smpte_format) * 4;
        SInt64 last = (SInt64)floor((until + clock->smpte_offset) * quarters);
        for (; clock->time_code.next <= last; ++clock->time_code.next) {
            CAClockSeconds position = (Float64)clock->time_code.next / quarters - clock->smpte_offset;
            send_quarter_frame(clock, clock->time_code.next, host_at(clock, position));
        }
    }
}

static void seek_transmission(CAClockRef clock, CAClockSeconds position) {
    Float64 quarters = frames_per_second(clock->smpte_format) * 4;
    clock->beat_clock.next = (SInt64)ceil(seconds_to_beats(clock, position) * 24 - 1e-6);
    clock->time_code.next = (SInt64)ceil((position + clock->smpte_offset) * quarters - 1e-6);
}

// The timer only fires while there is something to send or an external transport to lose.
static void update_timer(CAClockRef clock) {
    bool needed = clock->running && (clock->beat_clock.count || clock->time_code.count ||
                                     clock->sync_mode == kCAClockSyncMode_MTCTransport);
    dispatch_source_set_timer(clock->timer, needed ? DISPATCH_TIME_NOW : DISPATCH_TIME_FOREVER,
                              needed ? timer_interval : DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
}

static void stop(CAClockRef clock, CAClockSeconds position, messages *pending) {
    clock->running = false;
    update_timer(clock);
    clock->start = position;
    clock->tempo_overridden = false;
    if (clock->beat_clock.count) {
        send(clock, &clock->beat_clock, now(), (const UInt8[]){0xFC}, 1);
    }
    add_message(pending, kCAClockMessage_Stopped);
}

static void tick(void *context) {
    CAClockRef clock = context;
    messages pending = {};
    os_unfair_lock_lock(&clock->lock);
    if (clock->running) {
        if (clock->sync_mode == kCAClockSyncMode_MTCTransport && now() - clock->last_code_time > clock->freewheel) {
            stop(clock, position_at(clock, now()), &pending);
        } else {
            transmit(clock);
        }
    }
    unlock_and_send(clock, &pending);
}

static void release_clock(void *context) {
    CAClockRef clock = context;
    dispatch_release(clock->timer);
    dispatch_release(clock->queue);
    for (listener *item = clock->listeners; item;) {
        listener *next = item->next;
        free(item);
        item = next;
    }
    free(clock->tempos);
    free(clock->meters);
    free(clock->beat_clock.endpoints);
    free(clock->time_code.endpoints);
    if (clock->name) {
        CFRelease(clock->name);
    }
    free(clock);
}

static void start(CAClockRef clock, CAClockSeconds position, CAClockSeconds host, messages *pending) {
    clock->running = true;
    update_timer(clock);
    clock->start = position;
    set_anchor(clock, position, host);
    seek_transmission(clock, position);
    if (clock->beat_clock.count) {
        CAClockBeats beats = seconds_to_beats(clock, position);
        if (beats > 0 && clock->sends_song_position) {
            UInt32 sixteenths = (UInt32)fmin(beats * 4, 0x3FFF);
            send(clock, &clock->beat_clock, host, (const UInt8[]){0xF2, sixteenths & 0x7F, (UInt8)(sixteenths >> 7)},
                 3);
        }
        send(clock, &clock->beat_clock, host, (const UInt8[]){beats > 0 ? 0xFB : 0xFA}, 1);
    }
    add_message(pending, kCAClockMessage_Started);
}

// MARK: - External synchronization

static void parse_beat_clock(CAClockRef clock, UInt8 status, UInt16 value, CAClockSeconds time, messages *pending) {
    switch (status) {
    case 0xF2:
        clock->song_position = value / 4.0;
        if (!clock->running) {
            clock->start = beats_to_seconds(clock, clock->song_position);
            add_message(pending, kCAClockMessage_StartTimeSet);
        }
        break;
    case 0xFA:
        clock->song_position = 0;
        clock->start = beats_to_seconds(clock, 0);
        add_message(pending, kCAClockMessage_StartTimeSet);
        [[fallthrough]];
    case 0xFB:
        clock->beat_clock_pending = true;
        break;
    case 0xFC:
        clock->beat_clock_pending = false;
        if (clock->running) {
            clock->song_position = seconds_to_beats(clock, position_at(clock, time));
            stop(clock, position_at(clock, time), pending);
        }
        break;
    case 0xF8: {
        CAClockSeconds interval = time - clock->last_tick;
        clock->last_tick = time;
        // Longer than at 10 beats per minute, the transport had paused.
        bool continues = interval > 0 && interval < 0.25;
        clock->tick_interval = !continues             ? 0
                               : clock->tick_interval ? clock->tick_interval * 0.9 + interval * 0.1
                                                      : interval;
        if (clock->beat_clock_pending && clock->armed) {
            clock->beat_clock_pending = false;
            clock->ticks = 0;
            clock->rate = 1;
            start(clock, beats_to_seconds(clock, clock->song_position), time, pending);
        } else if (clock->running && clock->tick_interval) {
            CAClockBeats beats = clock->song_position + (Float64)++clock->ticks / 24;
            CAClockBeats since;
            clock->rate = 60 / (clock->tick_interval * 24) / tempo_at(clock, beats, &since);
            set_anchor(clock, beats_to_seconds(clock, beats), time);
        }
        break;
    }
    }
}

static void follow_time_code(CAClockRef clock, UInt8 type, const SMPTETime *code, CAClockSeconds ahead,
                             CAClockSeconds time, bool runs, messages *pending) {
    const smpte_rate *rate = &smpte_rates[clock->smpte_format];
    UInt8 expected = rate->drops ? 2 : rate->frames == 24 ? 0 : rate->frames == 25 ? 1 : 3;
    if (rate->frames > 30 || type != expected) {
        if (!clock->reported_format) {
            add_message(pending, kCAClockMessage_WrongSMPTEFormat);
        }
        clock->reported_format = true;
        return;
    }
    clock->reported_format = false;
    CAClockSeconds position = smpte_to_seconds(clock->smpte_format, code) + ahead - clock->smpte_offset;
    CAClockSeconds elapsed = time - clock->last_code_time;
    CAClockSeconds advanced = position - clock->last_code;
    clock->last_code = position;
    clock->last_code_time = time;
    if (!runs || !clock->running) {
        if (runs && !clock->armed) {
            return;
        }
        clock->start = position;
        add_message(pending, kCAClockMessage_StartTimeSet);
        if (runs) {
            clock->rate = 1;
            start(clock, position, time, pending);
        }
        return;
    }
    if (elapsed > 0 && advanced > 0 && advanced < 1) {
        clock->rate = clock->rate * 0.5 + advanced / elapsed * 0.5;
    }
    set_anchor(clock, position, time);
}

static void parse_quarter_frame(CAClockRef clock, UInt8 value, CAClockSeconds time, messages *pending) {
    UInt32 piece = value >> 4 & 7;
    if (piece != clock->quarter_count) {
        clock->quarter_count = 0;
        if (piece != 0) {
            return;
        }
    }
    clock->quarter_frames[piece] = value & 15;
    if (++clock->quarter_count < 8) {
        return;
    }
    clock->quarter_count = 0;
    const UInt8 *pieces = clock->quarter_frames;
    SMPTETime code = {
        .mFrames = (SInt16)(pieces[0] | (pieces[1] & 1) << 4),
        .mSeconds = (SInt16)(pieces[2] | (pieces[3] & 3) << 4),
        .mMinutes = (SInt16)(pieces[4] | (pieces[5] & 3) << 4),
        .mHours = (SInt16)(pieces[6] | (pieces[7] & 1) << 4),
    };
    follow_time_code(clock, pieces[7] >> 1 & 3, &code, 1.75 / frames_per_second(clock->smpte_format), time, true,
                     pending);
}

SWIPTERM_EXPORT OSStatus CAClockParseMIDI(CAClockRef clock, const MIDIPacketList *packets) {
    const MIDIPacket *packet = packets->packet;
    for (UInt32 index = 0; index < packets->numPackets; ++index, packet = MIDIPacketNext(packet)) {
        CAClockSeconds time = packet->timeStamp ? host_seconds(packet->timeStamp) : now();
        for (UInt16 offset = 0; offset < packet->length; ++offset) {
            const UInt8 *bytes = packet->data + offset;
            UInt16 left = packet->length - offset;
            messages pending = {};
            os_unfair_lock_lock(&clock->lock);
            if (clock->sync_mode == kCAClockSyncMode_MIDIClockTransport) {
                if (bytes[0] == 0xF2 && left >= 3) {
                    parse_beat_clock(clock, bytes[0], (UInt16)(bytes[1] | bytes[2] << 7), time, &pending);
                } else if (bytes[0] >= 0xF8) {
                    parse_beat_clock(clock, bytes[0], 0, time, &pending);
                }
            } else if (clock->sync_mode == kCAClockSyncMode_MTCTransport) {
                if (bytes[0] == 0xF1 && left >= 2) {
                    parse_quarter_frame(clock, bytes[1], time, &pending);
                } else if (left >= 10 && bytes[0] == 0xF0 && bytes[1] == 0x7F && bytes[3] == 1 && bytes[4] == 1) {
                    SMPTETime code = {
                        .mHours = bytes[5] & 31,
                        .mMinutes = bytes[6],
                        .mSeconds = bytes[7],
                        .mFrames = bytes[8],
                    };
                    follow_time_code(clock, bytes[5] >> 5 & 3, &code, 0, time, false, &pending);
                }
            }
            unlock_and_send(clock, &pending);
        }
    }
    return noErr;
}

// MARK: - The clock

SWIPTERM_EXPORT OSStatus CAClockNew(UInt32 flags, CAClockRef *result) {
    if (flags != 0) {
        return kAudio_ParamError;
    }
    CAClockRef clock = calloc(1, sizeof(*clock));
    clock->lock = OS_UNFAIR_LOCK_INIT;
    clock->timebase = kCAClockTimebase_HostTime;
    clock->sync_mode = kCAClockSyncMode_Internal;
    clock->freewheel = 1;
    clock->smpte_format = kSMPTETimeType30;
    clock->tempos = malloc(sizeof(CATempoMapEntry));
    clock->tempos[0] = (CATempoMapEntry){0, 120};
    clock->tempo_count = 1;
    clock->meters = malloc(sizeof(CAMeterTrackEntry));
    clock->meters[0] = (CAMeterTrackEntry){0, 4, 4};
    clock->meter_count = 1;
    clock->name = CFSTR("");
    clock->sends_song_position = 1;
    clock->rate = 1;
    clock->queue = dispatch_queue_create("CAClock", DISPATCH_QUEUE_SERIAL);
    clock->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, clock->queue);
    dispatch_set_context(clock->timer, clock);
    dispatch_source_set_event_handler_f(clock->timer, tick);
    dispatch_source_set_cancel_handler_f(clock->timer, release_clock);
    dispatch_source_set_timer(clock->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(clock->timer);
    *result = clock;
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockDispose(CAClockRef clock) {
    if (clock->midi_client) {
        midi.client_dispose(clock->midi_client);
    }
    dispatch_source_cancel(clock->timer);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockAddListener(CAClockRef clock, CAClockListenerProc proc, void *context) {
    listener *item = malloc(sizeof(*item));
    os_unfair_lock_lock(&clock->lock);
    *item = (listener){proc, context, clock->listeners};
    clock->listeners = item;
    os_unfair_lock_unlock(&clock->lock);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockRemoveListener(CAClockRef clock, CAClockListenerProc proc, void *context) {
    os_unfair_lock_lock(&clock->lock);
    listener **link = &clock->listeners;
    while (*link && ((*link)->proc != proc || (*link)->context != context)) {
        link = &(*link)->next;
    }
    listener *found = *link;
    if (found) {
        *link = found->next;
    }
    os_unfair_lock_unlock(&clock->lock);
    free(found);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockSetCurrentTime(CAClockRef clock, const CAClockTime *time) {
    messages pending = {};
    os_unfair_lock_lock(&clock->lock);
    CAClockSeconds position;
    OSStatus status;
    switch (time->format) {
    case kCAClockTimeFormat_HostTime:
    case kCAClockTimeFormat_AbsoluteSeconds:
    case kCAClockTimeFormat_Samples:
        status = kCAClock_InvalidTimeFormatError;
        break;
    default:
        status = clock->running ? kCAClock_CannotSetTimeError : to_position(clock, time, &position);
        break;
    }
    if (!status) {
        clock->start = position;
        clock->song_position = seconds_to_beats(clock, position);
        send_full_code(clock, position, now());
        add_message(&pending, kCAClockMessage_StartTimeSet);
    }
    unlock_and_send(clock, &pending);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockGetCurrentTime(CAClockRef clock, CAClockTimeFormat format, CAClockTime *time) {
    os_unfair_lock_lock(&clock->lock);
    CAClockSeconds position = clock->running ? position_at(clock, now()) : clock->start;
    OSStatus status = from_position(clock, position, format, time);
    os_unfair_lock_unlock(&clock->lock);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockGetStartTime(CAClockRef clock, CAClockTimeFormat format, CAClockTime *time) {
    os_unfair_lock_lock(&clock->lock);
    OSStatus status = from_position(clock, clock->start, format, time);
    os_unfair_lock_unlock(&clock->lock);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockTranslateTime(CAClockRef clock, const CAClockTime *time, CAClockTimeFormat format,
                                              CAClockTime *result) {
    os_unfair_lock_lock(&clock->lock);
    CAClockSeconds position;
    OSStatus status = to_position(clock, time, &position);
    status = status ?: from_position(clock, position, format, result);
    os_unfair_lock_unlock(&clock->lock);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockStart(CAClockRef clock) {
    messages pending = {};
    OSStatus status = noErr;
    os_unfair_lock_lock(&clock->lock);
    if (clock->sync_mode != kCAClockSyncMode_Internal) {
        status = kCAClock_InvalidSyncModeError;
    } else if (clock->timebase == kCAClockTimebase_AudioOutputUnit && clock->device == kAudioObjectUnknown) {
        status = kCAClock_InvalidTimebaseSourceError;
    } else if (clock->running) {
        add_message(&pending, kCAClockMessage_Started);
    } else {
        start(clock, clock->start, now(), &pending);
    }
    unlock_and_send(clock, &pending);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockStop(CAClockRef clock) {
    messages pending = {};
    os_unfair_lock_lock(&clock->lock);
    if (clock->running) {
        stop(clock, clock->start, &pending);
    }
    unlock_and_send(clock, &pending);
    return noErr;
}

static OSStatus set_armed(CAClockRef clock, bool armed) {
    messages pending = {};
    os_unfair_lock_lock(&clock->lock);
    if (clock->armed != armed) {
        clock->armed = armed;
        clock->quarter_count = 0;
        add_message(&pending, armed ? kCAClockMessage_Armed : kCAClockMessage_Disarmed);
    }
    unlock_and_send(clock, &pending);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockArm(CAClockRef clock) {
    return set_armed(clock, true);
}

SWIPTERM_EXPORT OSStatus CAClockDisarm(CAClockRef clock) {
    return set_armed(clock, false);
}

SWIPTERM_EXPORT OSStatus CAClockSetPlayRate(CAClockRef clock, Float64 rate) {
    if (!(rate > 0)) {
        return kCAClock_InvalidPlayRateError;
    }
    os_unfair_lock_lock(&clock->lock);
    if (clock->running) {
        CAClockSeconds time = now();
        set_anchor(clock, position_at(clock, time), time);
    }
    clock->rate = rate;
    os_unfair_lock_unlock(&clock->lock);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockGetPlayRate(CAClockRef clock, Float64 *rate) {
    os_unfair_lock_lock(&clock->lock);
    *rate = clock->rate;
    os_unfair_lock_unlock(&clock->lock);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockGetCurrentTempo(CAClockRef clock, CAClockTempo *tempo, CAClockTime *timestamp) {
    os_unfair_lock_lock(&clock->lock);
    CAClockBeats since;
    CAClockSeconds position = clock->running ? position_at(clock, now()) : clock->start;
    *tempo = tempo_at(clock, seconds_to_beats(clock, position), &since);
    os_unfair_lock_unlock(&clock->lock);
    if (timestamp) {
        *timestamp = (CAClockTime){.format = kCAClockTimeFormat_Beats, .time.beats = since};
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockSetCurrentTempo(CAClockRef clock, CAClockTempo tempo, const CAClockTime *timestamp) {
    if (!(tempo > 0)) {
        return kAudio_ParamError;
    }
    os_unfair_lock_lock(&clock->lock);
    CAClockSeconds position = 0;
    OSStatus status = noErr;
    if (!clock->running) {
        status = kCAClock_CannotSetTimeError;
    } else if (timestamp) {
        status = to_position(clock, timestamp, &position);
    } else {
        position = position_at(clock, now());
    }
    if (!status) {
        clock->override_beats = seconds_to_beats(clock, position);
        clock->override_seconds = position;
        clock->override_tempo = tempo;
        clock->tempo_overridden = true;
    }
    os_unfair_lock_unlock(&clock->lock);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockSecondsToSMPTETime(CAClockRef clock, CAClockSeconds seconds, UInt16 divisor,
                                                   SMPTETime *time) {
    os_unfair_lock_lock(&clock->lock);
    OSStatus status = seconds_to_smpte(clock->smpte_format, seconds + clock->smpte_offset, divisor, time);
    os_unfair_lock_unlock(&clock->lock);
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockSMPTETimeToSeconds(CAClockRef clock, const SMPTETime *time, CAClockSeconds *seconds) {
    os_unfair_lock_lock(&clock->lock);
    *seconds = smpte_to_seconds(clock->smpte_format, time) - clock->smpte_offset;
    os_unfair_lock_unlock(&clock->lock);
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockBeatsToBarBeatTime(CAClockRef clock, CAClockBeats beats, UInt16 divisor,
                                                   CABarBeatTime *time) {
    os_unfair_lock_lock(&clock->lock);
    const CAMeterTrackEntry *meter = clock->meters;
    SInt32 bar = 1;
    for (UInt32 index = 1; index < clock->meter_count && clock->meters[index].beats <= beats; ++index) {
        bar += (SInt32)ceil((clock->meters[index].beats - meter->beats) * meter->meterDenom / 4 / meter->meterNumer);
        meter = &clock->meters[index];
    }
    CAClockBeats offset = beats - meter->beats;
    CAClockBeats unit = 4.0 / meter->meterDenom;
    CAClockBeats bars = floor(offset / (unit * meter->meterNumer));
    offset -= bars * unit * meter->meterNumer;
    CAClockBeats beat = floor(offset / unit);
    os_unfair_lock_unlock(&clock->lock);
    *time = (CABarBeatTime){
        .bar = bar + (SInt32)bars,
        .beat = (UInt16)(beat + 1),
        .subbeat = (UInt16)((offset - beat * unit) * divisor + 1e-6),
        .subbeatDivisor = divisor,
    };
    return noErr;
}

SWIPTERM_EXPORT OSStatus CAClockBarBeatTimeToBeats(CAClockRef clock, const CABarBeatTime *time, CAClockBeats *beats) {
    if (time->beat == 0) {
        return kAudio_ParamError;
    }
    os_unfair_lock_lock(&clock->lock);
    const CAMeterTrackEntry *meter = clock->meters;
    SInt32 bar = 1;
    for (UInt32 index = 1; index < clock->meter_count; ++index) {
        SInt32 next =
            bar + (SInt32)ceil((clock->meters[index].beats - meter->beats) * meter->meterDenom / 4 / meter->meterNumer);
        if (next > time->bar) {
            break;
        }
        bar = next;
        meter = &clock->meters[index];
    }
    CAClockBeats unit = 4.0 / meter->meterDenom;
    *beats = meter->beats + ((time->bar - bar) * meter->meterNumer + time->beat - 1) * unit;
    os_unfair_lock_unlock(&clock->lock);
    if (time->subbeatDivisor) {
        *beats += (CAClockBeats)time->subbeat / time->subbeatDivisor;
    }
    return noErr;
}

// MARK: - Properties

// Points to the value of the property, which stays valid while the clock is locked.
static OSStatus property(CAClockRef clock, CAClockPropertyID identifier, const void **value, UInt32 *size) {
    switch (identifier) {
    case kCAClockProperty_InternalTimebase:
        *value = &clock->timebase;
        *size = sizeof(clock->timebase);
        return noErr;
    case kCAClockProperty_TimebaseSource:
        if (clock->timebase == kCAClockTimebase_HostTime) {
            return kCAClock_InvalidTimebaseSourceError;
        }
        *value = clock->timebase == kCAClockTimebase_AudioDevice ? (void *)&clock->device : (void *)&clock->unit;
        *size = clock->timebase == kCAClockTimebase_AudioDevice ? sizeof(clock->device) : sizeof(clock->unit);
        return noErr;
    case kCAClockProperty_SyncMode:
        *value = &clock->sync_mode;
        *size = sizeof(clock->sync_mode);
        return noErr;
    case kCAClockProperty_SyncSource:
        if (clock->sync_mode == kCAClockSyncMode_Internal) {
            return kCAClock_InvalidSyncModeError;
        }
        *value = &clock->sync_source;
        *size = sizeof(clock->sync_source);
        return noErr;
    case kCAClockProperty_SMPTEFormat:
        *value = &clock->smpte_format;
        *size = sizeof(clock->smpte_format);
        return noErr;
    case kCAClockProperty_SMPTEOffset:
        *value = &clock->smpte_offset;
        *size = sizeof(clock->smpte_offset);
        return noErr;
    case kCAClockProperty_MIDIClockDestinations:
        *value = clock->beat_clock.endpoints;
        *size = clock->beat_clock.count * sizeof(MIDIEndpointRef);
        return noErr;
    case kCAClockProperty_MTCDestinations:
        *value = clock->time_code.endpoints;
        *size = clock->time_code.count * sizeof(MIDIEndpointRef);
        return noErr;
    case kCAClockProperty_MTCFreewheelTime:
        *value = &clock->freewheel;
        *size = sizeof(clock->freewheel);
        return noErr;
    case kCAClockProperty_TempoMap:
        *value = clock->tempos;
        *size = clock->tempo_count * sizeof(CATempoMapEntry);
        return noErr;
    case kCAClockProperty_MeterTrack:
        *value = clock->meters;
        *size = clock->meter_count * sizeof(CAMeterTrackEntry);
        return noErr;
    case kCAClockProperty_Name:
        *value = &clock->name;
        *size = sizeof(clock->name);
        return noErr;
    case kCAClockProperty_SendMIDISPP:
        *value = &clock->sends_song_position;
        *size = sizeof(clock->sends_song_position);
        return noErr;
    default:
        return kCAClock_UnknownPropertyError;
    }
}

SWIPTERM_EXPORT OSStatus CAClockGetPropertyInfo(CAClockRef clock, CAClockPropertyID identifier, UInt32 *size,
                                                Boolean *writable) {
    const void *value;
    UInt32 length;
    os_unfair_lock_lock(&clock->lock);
    OSStatus status = property(clock, identifier, &value, &length);
    os_unfair_lock_unlock(&clock->lock);
    if (!status && size) {
        *size = length;
    }
    if (!status && writable) {
        *writable = true;
    }
    return status;
}

SWIPTERM_EXPORT OSStatus CAClockGetProperty(CAClockRef clock, CAClockPropertyID identifier, UInt32 *size, void *data) {
    const void *value;
    UInt32 length;
    os_unfair_lock_lock(&clock->lock);
    OSStatus status = property(clock, identifier, &value, &length);
    if (!status && *size < length) {
        status = kCAClock_InvalidPropertySizeError;
    }
    if (!status) {
        *size = length;
        if (length) {
            memcpy(data, value, length);
        }
    }
    os_unfair_lock_unlock(&clock->lock);
    return status;
}

static OSStatus set_device(CAClockRef clock, AudioDeviceID device) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    UInt32 size = sizeof(clock->device_rate);
    if (AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, &clock->device_rate)) {
        return kAudioHardwareBadDeviceError;
    }
    clock->device = device;
    return noErr;
}

static OSStatus set_timebase(CAClockRef clock, CAClockTimebase timebase) {
    clock->device = kAudioObjectUnknown;
    clock->unit = nullptr;
    clock->timebase = timebase;
    if (timebase != kCAClockTimebase_AudioDevice) {
        return noErr;
    }
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device);
    return status ?: set_device(clock, device);
}

static OSStatus set_timebase_source(CAClockRef clock, UInt32 size, const void *data) {
    AudioDeviceID device;
    switch (clock->timebase) {
    case kCAClockTimebase_AudioDevice:
        return size == sizeof(device) ? set_device(clock, *(const AudioDeviceID *)data)
                                      : kCAClock_InvalidPropertySizeError;
    case kCAClockTimebase_AudioOutputUnit: {
        if (size != sizeof(AudioUnit)) {
            return kCAClock_InvalidPropertySizeError;
        }
        AudioUnit unit = *(AudioUnit const *)data;
        UInt32 length = sizeof(device);
        OSStatus status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                               &device, &length);
        status = status ?: set_device(clock, device);
        if (!status) {
            clock->unit = unit;
        }
        return status ? kCAClock_InvalidTimebaseSourceError : noErr;
    }
    default:
        return kCAClock_InvalidTimebaseError;
    }
}

static OSStatus set_destinations(CAClockRef clock, destinations *to, UInt32 size, const void *data) {
    if (size % sizeof(MIDIEndpointRef)) {
        return kCAClock_InvalidPropertySizeError;
    }
    OSStatus status = size ? midi_client(clock) : noErr;
    if (size && !status && !clock->midi_output) {
        status = midi.output_create(clock->midi_client, CFSTR("CAClock"), &clock->midi_output);
    }
    if (status) {
        return status;
    }
    free(to->endpoints);
    to->endpoints = size ? malloc(size) : nullptr;
    to->count = size / sizeof(MIDIEndpointRef);
    if (size) {
        memcpy(to->endpoints, data, size);
    }
    if (clock->running) {
        seek_transmission(clock, position_at(clock, now()));
    }
    return noErr;
}

static OSStatus set_entries(void **entries, UInt32 *count, size_t entry_size, UInt32 size, const void *data) {
    if (size == 0 || size % entry_size) {
        return kCAClock_InvalidPropertySizeError;
    }
    free(*entries);
    *entries = malloc(size);
    memcpy(*entries, data, size);
    *count = (UInt32)(size / entry_size);
    return noErr;
}

static OSStatus set_scalar(CAClockRef clock, CAClockPropertyID identifier, const void *data) {
    UInt32 value = *(const UInt32 *)data;
    switch (identifier) {
    case kCAClockProperty_InternalTimebase:
        if (value != kCAClockTimebase_HostTime && value != kCAClockTimebase_AudioDevice &&
            value != kCAClockTimebase_AudioOutputUnit) {
            return kCAClock_InvalidTimebaseError;
        }
        return set_timebase(clock, value);
    case kCAClockProperty_SyncMode:
        if (value != kCAClockSyncMode_Internal && value != kCAClockSyncMode_MIDIClockTransport &&
            value != kCAClockSyncMode_MTCTransport) {
            return kCAClock_InvalidSyncModeError;
        }
        clock->sync_mode = value;
        clock->beat_clock_pending = false;
        clock->quarter_count = 0;
        return noErr;
    case kCAClockProperty_SyncSource:
        return set_sync_source(clock, value);
    case kCAClockProperty_SMPTEFormat:
        if (value >= sizeof(smpte_rates) / sizeof(*smpte_rates)) {
            return kCAClock_InvalidSMPTEFormatError;
        }
        clock->smpte_format = value;
        return noErr;
    case kCAClockProperty_SendMIDISPP:
        clock->sends_song_position = value;
        return noErr;
    case kCAClockProperty_SMPTEOffset:
        clock->smpte_offset = *(const CAClockSeconds *)data;
        return noErr;
    case kCAClockProperty_MTCFreewheelTime:
        clock->freewheel = *(const CAClockSeconds *)data;
        return noErr;
    case kCAClockProperty_Name: {
        CFStringRef name = *(const CFStringRef *)data;
        CFRetain(name);
        CFRelease(clock->name);
        clock->name = name;
        return noErr;
    }
    default:
        return kCAClock_UnknownPropertyError;
    }
}

SWIPTERM_EXPORT OSStatus CAClockSetProperty(CAClockRef clock, CAClockPropertyID identifier, UInt32 size,
                                            const void *data) {
    os_unfair_lock_lock(&clock->lock);
    const void *value;
    UInt32 length;
    OSStatus status = property(clock, identifier, &value, &length);
    if (!status) {
        CAClockSeconds time = now();
        CAClockSeconds position = position_at(clock, time);
        switch (identifier) {
        case kCAClockProperty_TimebaseSource:
            status = set_timebase_source(clock, size, data);
            break;
        case kCAClockProperty_MIDIClockDestinations:
            status = set_destinations(clock, &clock->beat_clock, size, data);
            break;
        case kCAClockProperty_MTCDestinations:
            status = set_destinations(clock, &clock->time_code, size, data);
            break;
        case kCAClockProperty_TempoMap:
            status = set_entries((void **)&clock->tempos, &clock->tempo_count, sizeof(CATempoMapEntry), size, data);
            break;
        case kCAClockProperty_MeterTrack:
            status = set_entries((void **)&clock->meters, &clock->meter_count, sizeof(CAMeterTrackEntry), size, data);
            break;
        default:
            status = size == length ? set_scalar(clock, identifier, data) : kCAClock_InvalidPropertySizeError;
            break;
        }
        if (clock->running) {
            set_anchor(clock, position, time);
        }
        update_timer(clock);
    }
    os_unfair_lock_unlock(&clock->lock);
    return status;
}
