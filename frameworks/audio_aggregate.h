// What AudioToolbox adds to the composition of the aggregate devices that it makes for itself.
#pragma once

#include <CoreFoundation/CoreFoundation.h>

#define VOICE_PROCESSING_KEY CFSTR("swipterm-voice-processing")
#define UNLISTED_KEY CFSTR("swipterm-unlisted")

typedef enum { voice_processing_none, voice_processing_plain, voice_processing_gain_control } voice_processing;
