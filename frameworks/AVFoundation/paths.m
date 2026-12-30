#import <AVFoundation/AVFoundation.h>
#include "path_methods.h"

static const path_method methods[] = {
    {"AVAssetWriter", "assetWriterWithURL:fileType:error:", .creates = 1 << 0, .error = 2, .class_method = true},
    {"AVAssetWriter", "initWithURL:fileType:error:", .creates = 1 << 0, .error = 2},
    {"AVAssetWriter", "outputURL", .translate_result = true},
    {"AVAssetWriter", "error", .translate_result = true},
};

__attribute__((constructor)) static void initialize(void) {
    route_path_methods(methods, sizeof(methods) / sizeof(*methods));
    Class cls = objc_lookUpClass("AVAssetWriter");
    SEL start = @selector(startWriting);
    SEL output = @selector(outputURL);
    BOOL (*write)(id, SEL) = (void *)swipterm_objc_original(cls, start);
    NSURL *(*url)(id, SEL) = (void *)swipterm_objc_original(cls, output);
    if (write && url) {
        swipterm_objc_route(cls, start, imp_implementationWithBlock(^BOOL(id writer) {
                                void *creation = swipterm_creation_begin(url(writer, output).fileSystemRepresentation);
                                @try {
                                    return write(writer, start);
                                } @finally {
                                    swipterm_creation_end(creation);
                                }
                            }));
    }
}
