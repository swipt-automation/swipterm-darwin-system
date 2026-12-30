#include <CoreGraphics/CoreGraphics.h>
#include "cf_file_url.h"

#define HOST_FRAMEWORK "Frameworks/CoreGraphics.framework/Versions/A/CoreGraphics"
#include "host_framework.h"

SWIPTERM_EXPORT CGDataProviderRef CGDataProviderCreateWithURL(CFURLRef url) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    CGDataProviderRef provider = HOST(CGDataProviderCreateWithURL)(target);
    CFRelease(target);
    return provider;
}

SWIPTERM_EXPORT CGDataProviderRef CGDataProviderCreateWithFilename(const char *filename) {
    char host[PATH_MAX];
    const char *path = host_cpath(filename, true, host);
    return path == nullptr ? nullptr : HOST(CGDataProviderCreateWithFilename)(path);
}

SWIPTERM_EXPORT CGDataConsumerRef CGDataConsumerCreateWithURL(CFURLRef url) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return nullptr;
    }
    void *creation = creation_begin(target);
    CGDataConsumerRef consumer = HOST(CGDataConsumerCreateWithURL)(target);
    swipterm_creation_end(creation);
    CFRelease(target);
    return consumer;
}

SWIPTERM_EXPORT CGPDFDocumentRef CGPDFDocumentCreateWithURL(CFURLRef url) {
    CGDataProviderRef provider = CGDataProviderCreateWithURL(url);
    if (provider == nullptr) {
        return nullptr;
    }
    CGPDFDocumentRef document = CGPDFDocumentCreateWithProvider(provider);
    CGDataProviderRelease(provider);
    return document;
}

SWIPTERM_EXPORT CGContextRef CGPDFContextCreateWithURL(CFURLRef url, const CGRect *box, CFDictionaryRef info) {
    CGDataConsumerRef consumer = CGDataConsumerCreateWithURL(url);
    if (consumer == nullptr) {
        return nullptr;
    }
    CGContextRef context = CGPDFContextCreate(consumer, box, info);
    CGDataConsumerRelease(consumer);
    return context;
}
