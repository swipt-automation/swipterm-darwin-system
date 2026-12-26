// Interface Builder of Xcode 16, whose tools link CoreUI, opens documents of iOS only if a simulator runtime is
// installed, and compiles them in it unless its own encoder claims to support everything in them. Containers have no
// simulators. Later versions neither need the runtime nor use the simulator.
#import <Foundation/Foundation.h>

#include "swipterm.h"

#include <mach-o/dyld.h>

@interface IBPlatform : NSObject
@property(readonly) BOOL supportsLocalNibEncoding;
@end

static NSString *(*requested_mode)(id, SEL);
static Class platform;

static NSString *required_runtime(IBPlatform *self, SEL selector) {
    return self.supportsLocalNibEncoding
               ? nil
               : ((id (*)(id, SEL))class_getMethodImplementation(class_getSuperclass(platform), selector))(self,
                                                                                                           selector);
}

static NSString *compilation_mode(id self, SEL selector) {
    return requested_mode(self, selector) ?: @"LNEFORCE";
}

static void image_added(const struct mach_header *, intptr_t) {
    if (platform != Nil || (platform = objc_lookUpClass("IBCocoaTouchPlatform")) == Nil ||
        !class_addMethod(platform, sel_registerName("requiredSimulatorRuntimeIdentifier"), (IMP)required_runtime,
                         "@@:")) {
        return;
    }
    Method mode = class_getInstanceMethod(objc_lookUpClass("IBToolArgumentsContainer"),
                                          sel_registerName("compilationModeNameForiOS"));
    if (mode != nullptr) {
        requested_mode = (void *)method_setImplementation(mode, (IMP)compilation_mode);
    }
}

__attribute__((constructor)) static void initialize(void) {
    _dyld_register_func_for_add_image(image_added);
}
