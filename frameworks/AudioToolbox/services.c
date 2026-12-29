#include <AudioToolbox/AudioToolbox.h>
#include <dlfcn.h>
#include "swipterm.h"

// The sound that iOS makes for a tap; it has no alert sound of the user's choice.
static const SystemSoundID tap_sound = 1057;

static void *host_function(const char *name) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        library = dlopen("@host/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox", RTLD_LAZY);
    });
    return dlsym(library, name);
}

static SystemSoundID host_sound(SystemSoundID sound) {
    return sound == kSystemSoundID_UserPreferredAlert ? tap_sound : sound;
}

SWIPTERM_EXPORT void AudioServicesPlaySystemSound(SystemSoundID sound) {
    __typeof__(&AudioServicesPlaySystemSound) play = host_function("AudioServicesPlaySystemSound");
    play(host_sound(sound));
}

SWIPTERM_EXPORT void AudioServicesPlayAlertSound(SystemSoundID sound) {
    __typeof__(&AudioServicesPlayAlertSound) play = host_function("AudioServicesPlayAlertSound");
    play(host_sound(sound));
}

SWIPTERM_EXPORT void AudioServicesPlaySystemSoundWithCompletion(SystemSoundID sound, void (^completion)(void)) {
    __typeof__(&AudioServicesPlaySystemSoundWithCompletion) play =
        host_function("AudioServicesPlaySystemSoundWithCompletion");
    play(host_sound(sound), completion);
}

SWIPTERM_EXPORT void AudioServicesPlayAlertSoundWithCompletion(SystemSoundID sound, void (^completion)(void)) {
    __typeof__(&AudioServicesPlayAlertSoundWithCompletion) play =
        host_function("AudioServicesPlayAlertSoundWithCompletion");
    play(host_sound(sound), completion);
}
