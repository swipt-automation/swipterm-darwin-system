#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include "swipterm.h"

static BOOL unsupported(id, SEL) {
    return NO;
}

static BOOL framebuffer_read(id<MTLDevice> device, SEL) {
    return [device supportsFamily:MTLGPUFamilyApple1];
}

static MTLDeviceLocation location(id, SEL) {
    return MTLDeviceLocationBuiltIn;
}

static uint64_t zero_u64(id, SEL) {
    return 0;
}

static uint32_t no_peers(id, SEL) {
    return 0;
}

static id remote_storage(id, SEL) {
    return nil;
}

static id remote_view(id, SEL, id) NS_RETURNS_RETAINED {
    return nil;
}

// The iOS driver implements these selectors with assertions. On Apple silicon
// the Mac driver needs no explicit copies between managed and shared storage.
static void did_modify(id, SEL, NSRange) {}

static void synchronize_resource(id, SEL, id) {}

static void synchronize_texture(id, SEL, id, NSUInteger, NSUInteger) {}

static void texture_barrier(id<MTLRenderCommandEncoder> encoder, SEL) {
    [encoder memoryBarrierWithScope:MTLBarrierScopeRenderTargets
                        afterStages:MTLRenderStageFragment
                       beforeStages:MTLRenderStageFragment];
}

static void route(Class cls, SEL selector, IMP implementation, const char *types) {
    if (!class_addMethod(cls, selector, implementation, types)) {
        swipterm_objc_route(cls, selector, implementation);
    }
}

__attribute__((constructor)) static void apple_gpu_init(void) {
    Class device = objc_lookUpClass("_MTLDevice");
    class_addMethod(device, @selector(isLowPower), (IMP)unsupported, "B16@0:8");
    class_addMethod(device, @selector(isHeadless), (IMP)unsupported, "B16@0:8");
    class_addMethod(device, @selector(isRemovable), (IMP)unsupported, "B16@0:8");
    class_addMethod(device, @selector(isDepth24Stencil8PixelFormatSupported), (IMP)unsupported, "B16@0:8");
    class_addMethod(device, sel_registerName("isFramebufferReadSupported"), (IMP)framebuffer_read, "B16@0:8");
    class_addMethod(device, @selector(location), (IMP)location, "Q16@0:8");
    class_addMethod(device, @selector(locationNumber), (IMP)zero_u64, "Q16@0:8");
    class_addMethod(device, @selector(maxTransferRate), (IMP)zero_u64, "Q16@0:8");
    class_addMethod(device, @selector(peerGroupID), (IMP)zero_u64, "Q16@0:8");
    class_addMethod(device, @selector(peerIndex), (IMP)no_peers, "I16@0:8");
    class_addMethod(device, @selector(peerCount), (IMP)no_peers, "I16@0:8");

    // IOGPU is loaded lazily on the first device request.
    if (!dlopen("@host/System/Library/PrivateFrameworks/IOGPU.framework/Versions/A/IOGPU", RTLD_LAZY)) {
        return;
    }
    Class buffer = objc_lookUpClass("IOGPUMetalBuffer");
    Class texture = objc_lookUpClass("IOGPUMetalTexture");
    class_addMethod(buffer, @selector(remoteStorageBuffer), (IMP)remote_storage, "@16@0:8");
    class_addMethod(buffer, @selector(newRemoteBufferViewForDevice:), (IMP)remote_view, "@24@0:8@16");
    class_addMethod(texture, @selector(remoteStorageTexture), (IMP)remote_storage, "@16@0:8");
    class_addMethod(texture, @selector(newRemoteTextureViewForDevice:), (IMP)remote_view, "@24@0:8@16");

    Class blit = objc_lookUpClass("IOGPUMetalBlitCommandEncoder");
    route(buffer, @selector(didModifyRange:), (IMP)did_modify, "v32@0:8{_NSRange=QQ}16");
    route(blit, @selector(synchronizeResource:), (IMP)synchronize_resource, "v24@0:8@16");
    route(blit, @selector(synchronizeTexture:slice:level:), (IMP)synchronize_texture, "v40@0:8@16Q24Q32");
    Class render = objc_lookUpClass("IOGPUMetalRenderCommandEncoder");
    if (class_getInstanceMethod(render, @selector(memoryBarrierWithScope:afterStages:beforeStages:))) {
        route(render, @selector(textureBarrier), (IMP)texture_barrier, "v16@0:8");
    }
}
