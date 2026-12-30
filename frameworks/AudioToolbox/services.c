#include <AudioToolbox/AudioToolbox.h>
#include "swipterm.h"

#define HOST_FRAMEWORK "Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox"
#include "host_framework.h"

// The sound that iOS makes for a tap; it has no alert sound of the user's choice.
static const SystemSoundID tap_sound = 1057;

static SystemSoundID host_sound(SystemSoundID sound) {
    return sound == kSystemSoundID_UserPreferredAlert ? tap_sound : sound;
}

SWIPTERM_EXPORT void AudioServicesPlaySystemSound(SystemSoundID sound) {
    HOST(AudioServicesPlaySystemSound)(host_sound(sound));
}

SWIPTERM_EXPORT void AudioServicesPlayAlertSound(SystemSoundID sound) {
    HOST(AudioServicesPlayAlertSound)(host_sound(sound));
}

SWIPTERM_EXPORT void AudioServicesPlaySystemSoundWithCompletion(SystemSoundID sound, void (^completion)(void)) {
    HOST(AudioServicesPlaySystemSoundWithCompletion)(host_sound(sound), completion);
}

SWIPTERM_EXPORT void AudioServicesPlayAlertSoundWithCompletion(SystemSoundID sound, void (^completion)(void)) {
    HOST(AudioServicesPlayAlertSoundWithCompletion)(host_sound(sound), completion);
}
