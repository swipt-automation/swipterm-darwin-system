#include "cf_file_url.h"

#define HOST_FRAMEWORK "PrivateFrameworks/CoreSVG.framework/Versions/A/CoreSVG"
#include "host_framework.h"

SWIPTERM_EXPORT void *CGSVGDocumentCreateFromURL(CFURLRef url, CFDictionaryRef options) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    void *document = HOST(CGSVGDocumentCreateFromURL)(target, options);
    CFRelease(target);
    return document;
}
