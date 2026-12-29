#include "hal.h"

#include <Block.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "audio_host.h"

struct ioproc {
    ioproc *next;
    unsigned references;
    AudioDeviceIOProc proc;
    AudioDeviceIOBlock block;
    dispatch_queue_t queue;
    void *context;
    bool started;
    bool executing;
    pthread_t executor;
    // The host time before which it is not called.
    UInt64 start;
    bool ignores_input;
    bool ignores_output;
};

struct io_session {
    device *device;
    int connection;
    int input;
    int output;
    Float64 rate;
    UInt32 frames;
    UInt32 input_channels;
    UInt32 output_channels;
    atomic_bool closed;
};

atomic_bool input_muted;
atomic_bool output_audible = true;

static Float64 host_frequency(void) {
    static dispatch_once_t once;
    static Float64 frequency;
    dispatch_once(&once, ^{
        mach_timebase_info_data_t timebase;
        mach_timebase_info(&timebase);
        frequency = 1e9 * timebase.denom / timebase.numer;
    });
    return frequency;
}

static UInt64 host_offset(UInt64 host, Float64 frames, Float64 rate) {
    return host + (UInt64)(SInt64)llround(frames / rate * host_frequency());
}

static Float64 frame_offset(UInt64 from, UInt64 to, Float64 rate) {
    return (Float64)(SInt64)(to - from) / host_frequency() * rate;
}

static AudioTimeStamp timestamp(Float64 sample, UInt64 host) {
    return (AudioTimeStamp){
        .mSampleTime = sample,
        .mHostTime = host,
        .mRateScalar = 1,
        .mFlags = kAudioTimeStampSampleHostTimeValid | kAudioTimeStampRateScalarValid,
    };
}

// The identifier of an IOProc is its registration, or the function itself if AudioDeviceAddIOProc registered it.
static ioproc *ioproc_find(device *device, const void *id) {
    for (ioproc *proc = device->procs; proc != nullptr; proc = proc->next) {
        if ((const void *)proc == id || (const void *)proc->proc == id) {
            return proc;
        }
    }
    return nullptr;
}

static void ioproc_release(ioproc *proc) {
    if (--proc->references != 0) {
        return;
    }
    if (proc->block != nullptr) {
        Block_release(proc->block);
    }
    if (proc->queue != nullptr) {
        dispatch_release(proc->queue);
    }
    free(proc);
}

// MARK: - Cycles

typedef struct {
    AudioTimeStamp now;
    AudioTimeStamp input_time;
    AudioTimeStamp output_time;
    AudioBufferList input;
    AudioBufferList output;
} io_cycle;

static void ioproc_execute(device *device, ioproc *proc, io_cycle *cycle) {
    pthread_mutex_lock(&device->lock);
    bool executing = proc->started;
    if (executing) {
        proc->executing = true;
        proc->executor = pthread_self();
    }
    pthread_mutex_unlock(&device->lock);
    if (!executing) {
        return;
    }
    if (proc->block != nullptr) {
        proc->block(&cycle->now, &cycle->input, &cycle->input_time, &cycle->output, &cycle->output_time);
    } else {
        proc->proc(device->id, &cycle->now, &cycle->input, &cycle->input_time, &cycle->output, &cycle->output_time,
                   proc->context);
    }
    pthread_mutex_lock(&device->lock);
    proc->executing = false;
    pthread_cond_broadcast(&device->idle);
    pthread_mutex_unlock(&device->lock);
}

static AudioBufferList buffer_list(UInt32 channels, UInt32 frames, float *samples) {
    return (AudioBufferList){
        .mNumberBuffers = channels != 0,
        .mBuffers = {{
            .mNumberChannels = channels,
            .mDataByteSize = frames * channels * (UInt32)sizeof(float),
            .mData = samples,
        }},
    };
}

static void session_cycle(io_session *session, Float64 sample, UInt64 host, float *input, float *output, float *mix) {
    device *device = session->device;
    ioproc *procs[64];
    size_t count = 0;
    UInt64 due = host_offset(host, session->frames, session->rate);
    pthread_mutex_lock(&device->lock);
    device->anchor_sample = sample;
    device->anchor_host = host;
    for (ioproc *proc = device->procs; proc != nullptr && count < sizeof(procs) / sizeof(*procs); proc = proc->next) {
        if (proc->started && proc->start <= due) {
            ++proc->references;
            procs[count++] = proc;
        }
    }
    pthread_mutex_unlock(&device->lock);

    size_t samples = (size_t)session->frames * session->output_channels;
    memset(mix, 0, samples * sizeof(*mix));
    UInt64 now = mach_absolute_time();
    for (size_t index = 0; index < count; ++index) {
        ioproc *proc = procs[index];
        memset(output, 0, samples * sizeof(*output));
        io_cycle cycle = {
            .now = timestamp(sample + frame_offset(host, now, session->rate), now),
            .input_time = session->input_channels != 0 ? timestamp(sample, host) : (AudioTimeStamp){},
            .output_time =
                session->output_channels != 0 ? timestamp(sample + session->frames, due) : (AudioTimeStamp){},
            .input = buffer_list(session->input_channels, session->frames, proc->ignores_input ? nullptr : input),
            .output = buffer_list(session->output_channels, session->frames, proc->ignores_output ? nullptr : output),
        };
        if (proc->queue != nullptr) {
            io_cycle *current = &cycle;
            dispatch_sync(proc->queue, ^{ ioproc_execute(device, proc, current); });
        } else {
            ioproc_execute(device, proc, &cycle);
        }
        for (size_t position = 0; position < samples; ++position) {
            mix[position] += output[position];
        }
    }

    pthread_mutex_lock(&device->lock);
    for (size_t index = 0; index < count; ++index) {
        ioproc_release(procs[index]);
    }
    pthread_mutex_unlock(&device->lock);
}

static bool write_output(int fd, const float *samples, size_t size) {
    for (const uint8_t *bytes = (const uint8_t *)samples; size != 0;) {
        ssize_t count = write(fd, bytes, size);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count <= 0) {
            return false;
        }
        bytes += count;
        size -= (size_t)count;
    }
    return true;
}

static void device_running_changed(device *device) {
    object_changed(device->id, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    object_changed(device->id, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal);
    object_changed(object_process, kAudioProcessPropertyIsRunning, kAudioObjectPropertyScopeGlobal);
}

static void *session_main(void *context) {
    io_session *session = context;
    device *device = session->device;
    pthread_setname_np("com.apple.audio.IOThread.client");
    Float64 period = session->frames / session->rate * host_frequency();
    thread_time_constraint_policy_data_t policy = {
        .period = (uint32_t)period,
        .computation = (uint32_t)(period / 2),
        .constraint = (uint32_t)(period * 0.9),
        .preemptible = true,
    };
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&policy,
                      THREAD_TIME_CONSTRAINT_POLICY_COUNT);

    size_t capacity = 0;
    size_t pending = 0;
    UInt64 pending_time = 0;
    float *input = nullptr;
    float *current = malloc(session->frames * input_channels * sizeof(float));
    float *output = malloc(session->frames * output_channels * sizeof(float));
    float *mix = malloc(session->frames * output_channels * sizeof(float));
    audio_host_cycle cycle;
    while (!atomic_load(&session->closed) && audio_host_read(session->input, &cycle, sizeof(cycle))) {
        if (pending_time + pending != cycle.sample_time) {
            if (pending_time != 0) {
                object_changed(device->id, kAudioDeviceProcessorOverload, kAudioObjectPropertyScopeGlobal);
            }
            // The app still expects the output of the cycles before a gap, unlike their input.
            pending = session->input_channels != 0 ? 0 : pending;
            pending_time = cycle.sample_time - pending;
        }
        size_t channels = session->input_channels;
        if (pending + cycle.frames > capacity) {
            capacity = pending + cycle.frames;
            input = reallocf(input, capacity * input_channels * sizeof(float));
        }
        if (!audio_host_read(session->input, input + pending * channels, cycle.frames * channels * sizeof(float))) {
            break;
        }
        pending += cycle.frames;
        size_t used = 0;
        bool written = true;
        for (; written && pending - used >= session->frames && !atomic_load(&session->closed);
             used += session->frames) {
            Float64 offset = (Float64)(SInt64)(pending_time + used - cycle.sample_time);
            if (atomic_load(&input_muted)) {
                memset(current, 0, session->frames * channels * sizeof(float));
            } else {
                memcpy(current, input + used * channels, session->frames * channels * sizeof(float));
            }
            session_cycle(session, (Float64)(pending_time + used), host_offset(cycle.host_time, offset, session->rate),
                          current, output, mix);
            if (!atomic_load(&output_audible)) {
                memset(mix, 0, session->frames * session->output_channels * sizeof(float));
            }
            written = write_output(session->output, mix, session->frames * session->output_channels * sizeof(float));
        }
        if (!written) {
            break;
        }
        pending -= used;
        pending_time += used;
        memmove(input, input + used * channels, pending * channels * sizeof(float));
    }
    free(input);
    free(current);
    free(output);
    free(mix);

    pthread_mutex_lock(&device->lock);
    bool abnormal = device->session == session;
    if (abnormal) {
        device->session = nullptr;
        device->plain_starts = 0;
        for (ioproc *proc = device->procs; proc != nullptr; proc = proc->next) {
            proc->started = false;
        }
        swipterm_command_close(session->connection);
    }
    pthread_mutex_unlock(&device->lock);
    if (abnormal) {
        object_changed(device->id, kAudioDevicePropertyIOStoppedAbnormally, kAudioObjectPropertyScopeGlobal);
        device_running_changed(device);
    }
    close(session->input);
    close(session->output);
    free(session);
    return nullptr;
}

// MARK: - Sessions

// These take a device whose control lock is held.

static OSStatus session_open(device *device) {
    pthread_mutex_lock(&hal_lock);
    Float64 rate = device->rate;
    UInt32 frames = device->frames;
    pthread_mutex_unlock(&hal_lock);
    UInt32 captured = device->captures ? input_channels : 0;
    UInt32 played = device->plays ? output_channels : 0;
    char arguments[4][16];
    snprintf(arguments[0], sizeof(*arguments), "%u", captured);
    snprintf(arguments[1], sizeof(*arguments), "%u", played);
    snprintf(arguments[2], sizeof(*arguments), "%.0f", rate);
    snprintf(arguments[3], sizeof(*arguments), "%u", frames);
    int fds[2];
    int connection = audio_host_open(
        (const char *const[]){"swipterm-audio", "stream", arguments[0], arguments[1], arguments[2], arguments[3],
                              (const char *const[]){nullptr, "voice", "voice-agc"}[device->voice], nullptr},
        fds);
    if (connection < 0) {
        return kAudioHardwareNotRunningError;
    }
    audio_host_started started;
    if (!audio_host_read(fds[0], &started, sizeof(started))) {
        close(fds[0]);
        close(fds[1]);
        swipterm_command_close(connection);
        return kAudioHardwareIllegalOperationError;
    }
    io_session *session = malloc(sizeof(*session));
    *session = (io_session){
        .device = device,
        .connection = connection,
        .input = fds[0],
        .output = fds[1],
        .rate = rate,
        .frames = frames,
        .input_channels = captured,
        .output_channels = played,
    };
    pthread_mutex_lock(&device->lock);
    device->session = session;
    device->anchor_host = mach_absolute_time();
    device->anchor_sample = 0;
    pthread_t thread;
    int error = pthread_create(&thread, nullptr, session_main, session);
    if (error != 0) {
        device->session = nullptr;
    }
    pthread_mutex_unlock(&device->lock);
    if (error != 0) {
        close(fds[0]);
        close(fds[1]);
        swipterm_command_close(connection);
        free(session);
        return kAudioHardwareUnspecifiedError;
    }
    pthread_detach(thread);
    pthread_mutex_lock(&hal_lock);
    bool input_changed = device->input_latency != started.input_latency;
    bool output_changed = device->output_latency != started.output_latency;
    device->input_latency = started.input_latency;
    device->output_latency = started.output_latency;
    pthread_mutex_unlock(&hal_lock);
    if (input_changed) {
        object_changed(device->id, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput);
    }
    if (output_changed) {
        object_changed(device->id, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput);
    }
    return noErr;
}

// The app ends the streams of the session once its connection is closed, which ends its thread.
static bool session_close(device *device) {
    pthread_mutex_lock(&device->lock);
    io_session *session = device->session;
    device->session = nullptr;
    if (session != nullptr) {
        atomic_store(&session->closed, true);
        swipterm_command_close(session->connection);
    }
    pthread_mutex_unlock(&device->lock);
    return session != nullptr;
}

bool device_running(device *device) {
    pthread_mutex_lock(&device->lock);
    bool running = device->session != nullptr;
    pthread_mutex_unlock(&device->lock);
    return running;
}

OSStatus device_configure(device *device, Float64 rate, UInt32 frames) {
    pthread_mutex_lock(&device->control);
    pthread_mutex_lock(&hal_lock);
    bool rate_changed = rate != 0 && rate != device->rate;
    bool frames_changed = frames != 0 && frames != device->frames;
    if (rate_changed) {
        device->rate = rate;
    }
    if (frames_changed) {
        device->frames = frames;
    }
    pthread_mutex_unlock(&hal_lock);
    OSStatus status = noErr;
    if ((rate_changed || frames_changed) && session_close(device)) {
        status = session_open(device);
        if (status != noErr) {
            device_running_changed(device);
        }
    }
    pthread_mutex_unlock(&device->control);
    if (frames_changed) {
        object_changed(device->id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal);
    }
    if (rate_changed) {
        object_changed(device->id, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
        for (object_role role = role_input; role <= role_output; ++role) {
            bool input = role == role_input;
            if (input ? device->captures : device->plays) {
                AudioObjectPropertyScope scope =
                    input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
                object_changed(device->id, kAudioDevicePropertyStreamFormat, scope);
                object_changed(device->id + role, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal);
                object_changed(device->id + role, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal);
            }
        }
    }
    return status;
}

static void stop_if_unused(device *device) {
    pthread_mutex_lock(&device->lock);
    bool used = device->plain_starts != 0;
    for (ioproc *proc = device->procs; proc != nullptr; proc = proc->next) {
        used |= proc->started;
    }
    pthread_mutex_unlock(&device->lock);
    if (!used && session_close(device)) {
        device_running_changed(device);
    }
}

// Afterwards the IOProc no longer executes, unless it is what stops itself.
static void ioproc_stop(device *device, ioproc *proc) {
    proc->started = false;
    while (proc->executing && !pthread_equal(proc->executor, pthread_self())) {
        pthread_cond_wait(&device->idle, &device->lock);
    }
}

void device_close(device *device) {
    pthread_mutex_lock(&device->control);
    pthread_mutex_lock(&device->lock);
    device->plain_starts = 0;
    while (device->procs != nullptr) {
        ioproc *proc = device->procs;
        device->procs = proc->next;
        ioproc_stop(device, proc);
        ioproc_release(proc);
    }
    pthread_mutex_unlock(&device->lock);
    stop_if_unused(device);
    pthread_mutex_unlock(&device->control);
}

// MARK: - IOProcs

static device *io_device(AudioObjectID id) {
    object_role role;
    device *device = device_find(id, &role);
    return role == role_device ? device : nullptr;
}

static OSStatus ioproc_add(AudioObjectID id, ioproc proc, ioproc **added) {
    device *device = io_device(id);
    if (device == nullptr) {
        return kAudioHardwareBadObjectError;
    }
    ioproc *copy = malloc(sizeof(*copy));
    *copy = proc;
    copy->references = 1;
    pthread_mutex_lock(&device->lock);
    ioproc **end = &device->procs;
    while (*end != nullptr) {
        end = &(*end)->next;
    }
    *end = copy;
    pthread_mutex_unlock(&device->lock);
    if (added != nullptr) {
        *added = copy;
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioDeviceCreateIOProcID(AudioObjectID inDevice, AudioDeviceIOProc inProc, void *inClientData,
                                                   AudioDeviceIOProcID *outIOProcID) {
    if (inProc == nullptr || outIOProcID == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    return ioproc_add(inDevice, (ioproc){.proc = inProc, .context = inClientData}, (ioproc **)outIOProcID);
}

SWIPTERM_EXPORT OSStatus AudioDeviceCreateIOProcIDWithBlock(AudioDeviceIOProcID *outIOProcID, AudioObjectID inDevice,
                                                            dispatch_queue_t inDispatchQueue,
                                                            AudioDeviceIOBlock inIOBlock) {
    if (inIOBlock == nullptr || outIOProcID == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    if (io_device(inDevice) == nullptr) {
        return kAudioHardwareBadObjectError;
    }
    if (inDispatchQueue != nullptr) {
        dispatch_retain(inDispatchQueue);
    }
    return ioproc_add(inDevice, (ioproc){.block = Block_copy(inIOBlock), .queue = inDispatchQueue},
                      (ioproc **)outIOProcID);
}

SWIPTERM_EXPORT OSStatus AudioDeviceDestroyIOProcID(AudioObjectID inDevice, AudioDeviceIOProcID inIOProcID) {
    device *device = io_device(inDevice);
    if (device == nullptr) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&device->lock);
    ioproc *proc = ioproc_find(device, inIOProcID);
    if (proc != nullptr) {
        ioproc **link = &device->procs;
        while (*link != proc) {
            link = &(*link)->next;
        }
        *link = proc->next;
        ioproc_stop(device, proc);
        ioproc_release(proc);
    }
    pthread_mutex_unlock(&device->lock);
    if (proc == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&device->control);
    stop_if_unused(device);
    pthread_mutex_unlock(&device->control);
    return noErr;
}

SWIPTERM_EXPORT OSStatus AudioDeviceAddIOProc(AudioDeviceID inDevice, AudioDeviceIOProc inProc, void *inClientData) {
    return inProc != nullptr ? ioproc_add(inDevice, (ioproc){.proc = inProc, .context = inClientData}, nullptr)
                             : kAudioHardwareIllegalOperationError;
}

SWIPTERM_EXPORT OSStatus AudioDeviceRemoveIOProc(AudioDeviceID inDevice, AudioDeviceIOProc inProc) {
    return AudioDeviceDestroyIOProcID(inDevice, inProc);
}

static OSStatus device_start(AudioObjectID id, AudioDeviceIOProcID proc_id, UInt64 host_time) {
    device *device = io_device(id);
    if (device == nullptr) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&device->control);
    pthread_mutex_lock(&device->lock);
    ioproc *proc = proc_id != nullptr ? ioproc_find(device, proc_id) : nullptr;
    bool found = proc_id == nullptr || proc != nullptr;
    bool running = device->session != nullptr;
    pthread_mutex_unlock(&device->lock);
    OSStatus status = found ? noErr : kAudioHardwareIllegalOperationError;
    if (found && !running) {
        status = session_open(device);
    }
    if (status == noErr) {
        pthread_mutex_lock(&device->lock);
        proc = proc_id != nullptr ? ioproc_find(device, proc_id) : nullptr;
        if (proc != nullptr) {
            proc->started = true;
            proc->start = host_time;
        } else if (proc_id == nullptr) {
            ++device->plain_starts;
        }
        pthread_mutex_unlock(&device->lock);
    }
    if (status == noErr && !running) {
        device_running_changed(device);
    }
    pthread_mutex_unlock(&device->control);
    return status;
}

SWIPTERM_EXPORT OSStatus AudioDeviceStart(AudioObjectID inDevice, AudioDeviceIOProcID inProcID) {
    return device_start(inDevice, inProcID, 0);
}

SWIPTERM_EXPORT OSStatus AudioDeviceStop(AudioObjectID inDevice, AudioDeviceIOProcID inProcID) {
    device *device = io_device(inDevice);
    if (device == nullptr) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&device->lock);
    ioproc *proc = inProcID != nullptr ? ioproc_find(device, inProcID) : nullptr;
    if (proc != nullptr) {
        ++proc->references;
        ioproc_stop(device, proc);
        ioproc_release(proc);
    } else if (inProcID == nullptr && device->plain_starts != 0) {
        --device->plain_starts;
    }
    pthread_mutex_unlock(&device->lock);
    if (inProcID != nullptr && proc == nullptr) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&device->control);
    stop_if_unused(device);
    pthread_mutex_unlock(&device->control);
    return noErr;
}

bool device_stream_used(device *device, const void *id, bool input, UInt32 *used) {
    pthread_mutex_lock(&device->lock);
    ioproc *proc = ioproc_find(device, id);
    if (proc != nullptr) {
        *used = !(input ? proc->ignores_input : proc->ignores_output);
    }
    pthread_mutex_unlock(&device->lock);
    return proc != nullptr;
}

OSStatus device_use_stream(device *device, const void *id, bool input, bool used) {
    pthread_mutex_lock(&device->lock);
    ioproc *proc = ioproc_find(device, id);
    if (proc != nullptr) {
        *(input ? &proc->ignores_input : &proc->ignores_output) = !used;
    }
    pthread_mutex_unlock(&device->lock);
    return proc != nullptr ? noErr : kAudioHardwareIllegalOperationError;
}

// MARK: - Time

typedef struct {
    UInt64 host;
    Float64 sample;
    Float64 rate;
} time_anchor;

static OSStatus device_anchor(AudioObjectID id, time_anchor *anchor) {
    device *device = io_device(id);
    if (device == nullptr) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&hal_lock);
    anchor->rate = device->rate;
    pthread_mutex_unlock(&hal_lock);
    pthread_mutex_lock(&device->lock);
    bool running = device->session != nullptr;
    anchor->host = device->anchor_host;
    anchor->sample = device->anchor_sample;
    pthread_mutex_unlock(&device->lock);
    return running ? noErr : kAudioHardwareNotRunningError;
}

static bool complete_time(const time_anchor *anchor, const AudioTimeStamp *from, AudioTimeStamp *to) {
    if (from->mFlags & kAudioTimeStampSampleTimeValid) {
        *to = timestamp(from->mSampleTime, host_offset(anchor->host, from->mSampleTime - anchor->sample, anchor->rate));
    } else if (from->mFlags & kAudioTimeStampHostTimeValid) {
        *to = timestamp(anchor->sample + frame_offset(anchor->host, from->mHostTime, anchor->rate), from->mHostTime);
    } else {
        return false;
    }
    return true;
}

SWIPTERM_EXPORT OSStatus AudioDeviceGetCurrentTime(AudioObjectID inDevice, AudioTimeStamp *outTime) {
    time_anchor anchor;
    OSStatus status = device_anchor(inDevice, &anchor);
    if (status == noErr) {
        UInt64 now = mach_absolute_time();
        *outTime = timestamp(anchor.sample + frame_offset(anchor.host, now, anchor.rate), now);
    }
    return status;
}

SWIPTERM_EXPORT OSStatus AudioDeviceTranslateTime(AudioObjectID inDevice, const AudioTimeStamp *inTime,
                                                  AudioTimeStamp *outTime) {
    time_anchor anchor;
    OSStatus status = device_anchor(inDevice, &anchor);
    if (status != noErr) {
        return status;
    }
    return complete_time(&anchor, inTime, outTime) ? noErr : kAudioHardwareIllegalOperationError;
}

SWIPTERM_EXPORT OSStatus AudioDeviceGetNearestStartTime(AudioObjectID inDevice, AudioTimeStamp *ioRequestedStartTime,
                                                        UInt32 inFlags) {
    (void)inFlags;
    time_anchor anchor;
    OSStatus status = device_anchor(inDevice, &anchor);
    if (status != noErr) {
        return status;
    }
    AudioTimeStamp requested = *ioRequestedStartTime;
    return complete_time(&anchor, &requested, ioRequestedStartTime) ? noErr : kAudioHardwareIllegalOperationError;
}

SWIPTERM_EXPORT OSStatus AudioDeviceStartAtTime(AudioObjectID inDevice, AudioDeviceIOProcID inProcID,
                                                AudioTimeStamp *ioRequestedStartTime, UInt32 inFlags) {
    (void)inFlags;
    UInt64 host_time = 0;
    if (ioRequestedStartTime != nullptr) {
        time_anchor anchor;
        AudioTimeStamp requested = *ioRequestedStartTime;
        if (device_anchor(inDevice, &anchor) == noErr && complete_time(&anchor, &requested, ioRequestedStartTime)) {
            host_time = ioRequestedStartTime->mHostTime;
        } else if (requested.mFlags & kAudioTimeStampHostTimeValid) {
            host_time = requested.mHostTime;
        }
    }
    return device_start(inDevice, inProcID, host_time);
}

SWIPTERM_EXPORT OSStatus AudioDeviceRead(AudioDeviceID inDevice, const AudioTimeStamp *inStartTime,
                                         AudioBufferList *outData) {
    (void)inStartTime;
    (void)outData;
    return io_device(inDevice) != nullptr ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}
