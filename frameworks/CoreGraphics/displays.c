#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/IOKitLib.h>

#include "swipterm.h"

// The answers of macOS on a Mac without displays. No window server runs in the container, and the screen of the device
// belongs to the host.

SWIPTERM_EXPORT const CFStringRef kCGDisplayShowDuplicateLowResolutionModes = CFSTR("kCGDisplayResolution");

SWIPTERM_EXPORT CGDirectDisplayID CGMainDisplayID(void) {
    return 0;
}

static CGError no_displays(uint32_t *count) {
    if (count != nullptr) {
        *count = 0;
    }
    return kCGErrorSuccess;
}

SWIPTERM_EXPORT CGError CGGetOnlineDisplayList(uint32_t, CGDirectDisplayID *, uint32_t *count) {
    return no_displays(count);
}

SWIPTERM_EXPORT CGError CGGetActiveDisplayList(uint32_t, CGDirectDisplayID *, uint32_t *count) {
    return no_displays(count);
}

SWIPTERM_EXPORT CGError CGGetDisplaysWithPoint(CGPoint, uint32_t, CGDirectDisplayID *, uint32_t *count) {
    return no_displays(count);
}

SWIPTERM_EXPORT CGError CGGetDisplaysWithRect(CGRect, uint32_t, CGDirectDisplayID *, uint32_t *count) {
    return no_displays(count);
}

SWIPTERM_EXPORT CGError CGGetDisplaysWithOpenGLDisplayMask(CGOpenGLDisplayMask, uint32_t, CGDirectDisplayID *, uint32_t *count) {
    return no_displays(count);
}

SWIPTERM_EXPORT uint32_t CGDisplayIDToOpenGLDisplayMask(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT CGDirectDisplayID CGOpenGLDisplayMaskToDisplayID(uint32_t) {
    return 0;
}

SWIPTERM_EXPORT CGRect CGDisplayBounds(CGDirectDisplayID) {
    return CGRectZero;
}

SWIPTERM_EXPORT CGSize CGDisplayScreenSize(CGDirectDisplayID) {
    return CGSizeZero;
}

SWIPTERM_EXPORT size_t CGDisplayPixelsWide(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT size_t CGDisplayPixelsHigh(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT double CGDisplayRotation(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT CGColorSpaceRef CGDisplayCopyColorSpace(CGDirectDisplayID) {
    return CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
}

SWIPTERM_EXPORT boolean_t CGDisplayIsActive(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT boolean_t CGDisplayIsAsleep(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT boolean_t CGDisplayIsOnline(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT boolean_t CGDisplayIsMain(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT boolean_t CGDisplayIsBuiltin(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT boolean_t CGDisplayIsInMirrorSet(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT CGDirectDisplayID CGDisplayMirrorsDisplay(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT uint32_t CGDisplayUnitNumber(CGDirectDisplayID) {
    return 0;
}

// What macOS answers for a display that does not tell.
SWIPTERM_EXPORT uint32_t CGDisplayVendorNumber(CGDirectDisplayID) {
    return UINT32_MAX;
}

SWIPTERM_EXPORT uint32_t CGDisplayModelNumber(CGDirectDisplayID) {
    return UINT32_MAX;
}

SWIPTERM_EXPORT uint32_t CGDisplaySerialNumber(CGDirectDisplayID) {
    return 0;
}

SWIPTERM_EXPORT CGDisplayModeRef CGDisplayCopyDisplayMode(CGDirectDisplayID) {
    return nullptr;
}

SWIPTERM_EXPORT CFArrayRef CGDisplayCopyAllDisplayModes(CGDirectDisplayID, CFDictionaryRef) {
    return nullptr;
}

SWIPTERM_EXPORT CGError CGDisplaySetDisplayMode(CGDirectDisplayID, CGDisplayModeRef, CFDictionaryRef) {
    return kCGErrorIllegalArgument;
}

SWIPTERM_EXPORT CGDisplayModeRef CGDisplayModeRetain(CGDisplayModeRef mode) {
    return mode;
}

SWIPTERM_EXPORT void CGDisplayModeRelease(CGDisplayModeRef) {}

SWIPTERM_EXPORT size_t CGDisplayModeGetWidth(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT size_t CGDisplayModeGetHeight(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT size_t CGDisplayModeGetPixelWidth(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT size_t CGDisplayModeGetPixelHeight(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT double CGDisplayModeGetRefreshRate(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT uint32_t CGDisplayModeGetIOFlags(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT int32_t CGDisplayModeGetIODisplayModeID(CGDisplayModeRef) {
    return 0;
}

SWIPTERM_EXPORT bool CGDisplayModeIsUsableForDesktopGUI(CGDisplayModeRef) {
    return false;
}

SWIPTERM_EXPORT CFTypeRef CGDirectDisplayCopyCurrentMetalDevice(CGDirectDisplayID) {
    return nullptr;
}

SWIPTERM_EXPORT CGError CGDisplayRegisterReconfigurationCallback(CGDisplayReconfigurationCallBack callback, void *) {
    return callback != nullptr ? kCGErrorSuccess : kCGErrorIllegalArgument;
}

SWIPTERM_EXPORT CGError CGDisplayRemoveReconfigurationCallback(CGDisplayReconfigurationCallBack callback, void *) {
    return callback != nullptr ? kCGErrorSuccess : kCGErrorIllegalArgument;
}

SWIPTERM_EXPORT boolean_t CGCursorIsVisible(void) {
    return 0;
}

SWIPTERM_EXPORT boolean_t CGCursorIsDrawnInFramebuffer(void) {
    return 0;
}

SWIPTERM_EXPORT CFArrayRef CGWindowListCopyWindowInfo(uint32_t, uint32_t) {
    return nullptr;
}

SWIPTERM_EXPORT CFArrayRef CGWindowListCreate(uint32_t, uint32_t) {
    return nullptr;
}

SWIPTERM_EXPORT CGImageRef CGWindowListCreateImage(CGRect, uint32_t, uint32_t, uint32_t) {
    return nullptr;
}

// 0 is no connection to the window server.
SWIPTERM_EXPORT int CGSMainConnectionID(void) {
    return 0;
}

SWIPTERM_EXPORT int CGSDefaultConnectionForThread(void) {
    return 0;
}

SWIPTERM_EXPORT CFDictionaryRef CGSCopyDisplayInfoDictionary(CGDirectDisplayID) {
    return nullptr;
}

SWIPTERM_EXPORT CFUUIDRef CGSCopyDisplayUUID(CGDirectDisplayID) {
    return nullptr;
}

SWIPTERM_EXPORT CGError CGSGetDisplayBounds(CGDirectDisplayID, CGRect *bounds) {
    if (bounds != nullptr) {
        *bounds = CGRectZero;
    }
    return kCGErrorIllegalArgument;
}

SWIPTERM_EXPORT CGError CGSAcceleratorForDisplayNumber(CGDirectDisplayID, io_service_t *accelerator, uint32_t *index) {
    if (accelerator != nullptr) {
        *accelerator = IO_OBJECT_NULL;
    }
    if (index != nullptr) {
        *index = 0;
    }
    return kCGErrorIllegalArgument;
}
