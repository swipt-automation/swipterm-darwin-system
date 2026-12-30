#include "path_methods.h"

static const path_method methods[] = {
    {"AVAudioFile", "initForReading:error:", .paths = 1 << 0, .error = 1},
    {"AVAudioFile", "initForReading:commonFormat:interleaved:error:", .paths = 1 << 0, .error = 3},
    {"AVAudioFile", "initForWriting:settings:error:", .creates = 1 << 0, .error = 2},
    {"AVAudioFile", "initForWriting:settings:commonFormat:interleaved:error:", .creates = 1 << 0, .error = 4},
    {"AVAudioFile", "url", .translate_result = true},
    {"AVAudioPlayer", "initWithContentsOfURL:error:", .paths = 1 << 0, .error = 1},
    {"AVAudioPlayer", "initWithContentsOfURL:fileTypeHint:error:", .paths = 1 << 0, .error = 2},
    {"AVAudioPlayer", "url", .translate_result = true},
};

__attribute__((constructor)) static void initialize(void) {
    route_path_methods(methods, sizeof(methods) / sizeof(*methods));
}
