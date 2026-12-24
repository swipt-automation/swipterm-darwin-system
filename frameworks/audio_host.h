// The connection to the audio service of the app, the host command that owns the microphone and the speaker.
#pragma once

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <unistd.h>

#include "swipterm.h"

#define AUDIO_HOST_COMMAND "/usr/local/libexec/swipterm-audio"

// What `stream` answers before the first cycle. The latencies are in seconds.
typedef struct {
    float input_latency;
    float output_latency;
} audio_host_started;

// What precedes the input of each cycle of `stream`, interleaved 32-bit float. The same number of frames of output is
// due in return.
typedef struct {
    uint64_t host_time;
    uint64_t sample_time;
    uint32_t frames;
    uint32_t reserved;
} audio_host_cycle;

static inline bool audio_host_read(int fd, void *data, size_t size) {
    for (uint8_t *bytes = data; size != 0;) {
        ssize_t count = read(fd, bytes, size);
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

// Sets `fds` to the output and the input of the command and returns its connection.
static inline int audio_host_open(const char *const *arguments, int fds[2]) {
    int input[2] = {-1, -1};
    int output[2] = {-1, -1};
    int null = open("/dev/null", O_WRONLY | O_CLOEXEC);
    int connection = -1;
    if (null >= 0 && pipe(input) == 0 && pipe(output) == 0) {
        for (int end = 0; end < 2; ++end) {
            fcntl(input[end], F_SETFD, FD_CLOEXEC);
            fcntl(output[end], F_SETFD, FD_CLOEXEC);
        }
        fcntl(input[1], F_SETNOSIGPIPE, 1);
        connection = swipterm_command_open(AUDIO_HOST_COMMAND, (char *const *)arguments,
                                           (const int[]){input[0], output[1], null});
    }
    int kept[2] = {output[0], input[1]};
    if (connection < 0) {
        for (int end = 0; end < 2; ++end) {
            if (kept[end] >= 0) {
                close(kept[end]);
            }
        }
    }
    for (int index = 0; index < 3; ++index) {
        int fd = (const int[]){input[0], output[1], null}[index];
        if (fd >= 0) {
            close(fd);
        }
    }
    fds[0] = kept[0];
    fds[1] = kept[1];
    return connection;
}

// Runs a command that answers with a value of a fixed size and ends.
static inline bool audio_host_request(const char *const *arguments, void *answer, size_t size) {
    int fds[2];
    int connection = audio_host_open(arguments, fds);
    if (connection < 0) {
        return false;
    }
    bool answered = audio_host_read(fds[0], answer, size);
    close(fds[0]);
    close(fds[1]);
    swipterm_command_close(connection);
    return answered;
}
