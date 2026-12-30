#include "path_methods.h"

static const path_method methods[] = {
    {"NSAttributedString", "initWithURL:options:documentAttributes:error:", .paths = 1 << 0, .error = 3, .output = 2},
    {"NSMutableAttributedString", "readFromURL:options:documentAttributes:error:", .paths = 1 << 0, .error = 3,
     .output = 2},
};

__attribute__((constructor)) static void initialize(void) {
    route_path_methods(methods, sizeof(methods) / sizeof(*methods));
}
