// The permission of the app to record, which that of its containers is.
#pragma once

#include "audio_host.h"

// The values of AVAuthorizationStatus.
typedef enum {
    audio_undetermined,
    audio_restricted,
    audio_denied,
    audio_authorized,
} audio_authorization_status;

// Waits for the user if it requests what they have not decided on.
static inline audio_authorization_status audio_authorization(bool requests) {
    int64_t status;
    const char *const arguments[] = {"swipterm-audio", "authorization", requests ? "request" : nullptr, nullptr};
    return audio_host_request(arguments, &status, sizeof(status)) ? (audio_authorization_status)status : audio_denied;
}
