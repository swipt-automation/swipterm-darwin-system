#include "path_methods.h"

static const path_method methods[] = {
    {"CUICatalog", "initWithURL:error:", .paths = 1 << 0, .error = 1},
    {"CUICommonAssetStorage", "initWithPath:", .paths = 1 << 0},
    {"CUICommonAssetStorage", "initWithPath:forWriting:", .creates = 1 << 0},
    {"CUICommonAssetStorage", "path", .translate_result = true},
    {"CUICommonAssetStorage", "writeToPath:withTreePageSize:", .creates = 1 << 0},
    {"CUIMutableCommonAssetStorage", "initWithPath:", .creates = 1 << 0},
    {"CUIPSDImageRef", "initWithPath:", .paths = 1 << 0},
    {"CUIPSDImageRef", "isValidPSDResourceAtPath:", .paths = 1 << 0, .class_method = true},
    {"CUIPSDImageRef", "isValidPSDResourceAtPath:withImageInfo:", .paths = 1 << 0, .class_method = true},
    {"CUIPSDImageRef", "isValidPSDResourceAtPath:withLayerCount:", .paths = 1 << 0, .class_method = true},
    {"CUIPSDImageRef", "isValidPSDResourceAtPath:withLayerCount:validateLayers:", .paths = 1 << 0,
     .class_method = true},
    {"CUIPSDImageRef", "path", .translate_result = true},
    {"CUIPSDImageRef", "setPath:", .paths = 1 << 0},
    {"CUIStructuredThemeStore", "initWithPath:", .paths = 1 << 0},
};

__attribute__((constructor)) static void initialize(void) {
    route_path_methods(methods, sizeof(methods) / sizeof(*methods));
}
