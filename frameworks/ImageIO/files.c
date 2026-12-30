#include <ImageIO/ImageIO.h>
#include <ImageIO/CGImageAnimation.h>
#include "cf_file_url.h"

#define HOST_FRAMEWORK "Frameworks/ImageIO.framework/Versions/A/ImageIO"
#include "host_framework.h"

SWIPTERM_EXPORT CGImageSourceRef CGImageSourceCreateWithURL(CFURLRef url, CFDictionaryRef options) {
    CGDataProviderRef provider = CGDataProviderCreateWithURL(url);
    if (provider == nullptr) {
        return nullptr;
    }
    CGImageSourceRef source = CGImageSourceCreateWithDataProvider(provider, options);
    CGDataProviderRelease(provider);
    return source;
}

SWIPTERM_EXPORT CGImageDestinationRef CGImageDestinationCreateWithURL(CFURLRef url, CFStringRef type, size_t count,
                                                                     CFDictionaryRef options) {
    CGDataConsumerRef consumer = CGDataConsumerCreateWithURL(url);
    if (consumer == nullptr) {
        return nullptr;
    }
    CGImageDestinationRef destination = CGImageDestinationCreateWithDataConsumer(consumer, type, count, options);
    CGDataConsumerRelease(consumer);
    return destination;
}

SWIPTERM_EXPORT OSStatus CGAnimateImageAtURLWithBlock(CFURLRef url, CFDictionaryRef options,
                                                      CGImageSourceAnimationBlock block) {
    CFURLRef target = file_target(url, true, nullptr);
    if (target == nullptr) {
        return kCGImageAnimationStatus_ParameterError;
    }
    OSStatus status = HOST(CGAnimateImageAtURLWithBlock)(target, options, block);
    CFRelease(target);
    return status;
}
