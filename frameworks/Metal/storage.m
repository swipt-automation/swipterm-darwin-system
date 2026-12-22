#import <Metal/Metal.h>
#import <objc/runtime.h>
#import "swipterm.h"

// Managed allocations on Apple silicon use unified memory but retain the requested
// storage mode in the macOS API. The iOS driver rejects that mode at allocation.
static char managed_key;

static MTLResourceOptions host_options(MTLResourceOptions options) {
    return (options & MTLResourceStorageModeMask) == MTLResourceStorageModeManaged
               ? options & ~MTLResourceStorageModeMask
               : options;
}

static id host_descriptor(id descriptor) {
    if ([descriptor storageMode] != MTLStorageModeManaged) {
        return descriptor;
    }
    id copy = [descriptor copy];
    [copy setStorageMode:MTLStorageModeShared];
    return copy;
}

static id resource(id object, bool managed) {
    if (managed && object) {
        objc_setAssociatedObject(object, &managed_key, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return object;
}

static bool is_managed(id object) {
    if (objc_getAssociatedObject(object, &managed_key)) {
        return true;
    }
    if ([object respondsToSelector:@selector(parentTexture)]) {
        id<MTLTexture> parent = [object parentTexture];
        while (parent) {
            if (objc_getAssociatedObject(parent, &managed_key)) {
                return true;
            }
            parent = parent.parentTexture;
        }
    }
    return false;
}

static void route_resource(Class cls) {
    SEL mode = @selector(storageMode);
    SEL options = @selector(resourceOptions);
    MTLStorageMode (*read_mode)(id, SEL) = (void *)class_getMethodImplementation(cls, mode);
    MTLResourceOptions (*read_options)(id, SEL) = (void *)class_getMethodImplementation(cls, options);
    swipterm_objc_route(cls, mode, imp_implementationWithBlock(^MTLStorageMode(id object) {
                            return is_managed(object) ? MTLStorageModeManaged : read_mode(object, mode);
                        }));
    swipterm_objc_route(cls, options, imp_implementationWithBlock(^MTLResourceOptions(id object) {
                            MTLResourceOptions value = read_options(object, options);
                            return is_managed(object)
                                       ? (value & ~MTLResourceStorageModeMask) | MTLResourceStorageModeManaged
                                       : value;
                        }));
}

static id default_texture(MTLTextureDescriptor *descriptor) {
    descriptor.storageMode = MTLStorageModeManaged;
    return descriptor;
}

static id (*original_init)(id __attribute__((ns_consumed)), SEL) NS_RETURNS_RETAINED;

static id texture_init(id __attribute__((ns_consumed)) object, SEL cmd) NS_RETURNS_RETAINED {
    return default_texture(original_init(object, cmd));
}

static id (*original_new)(Class, SEL) NS_RETURNS_RETAINED;

static id texture_new(Class cls, SEL cmd) NS_RETURNS_RETAINED {
    return default_texture(original_new(cls, cmd));
}

static id (*original_2d)(Class, SEL, MTLPixelFormat, NSUInteger, NSUInteger, BOOL);

static id texture_2d(Class cls, SEL cmd, MTLPixelFormat format, NSUInteger width, NSUInteger height, BOOL mipmapped) {
    return default_texture(original_2d(cls, cmd, format, width, height, mipmapped));
}

static id (*original_cube)(Class, SEL, MTLPixelFormat, NSUInteger, BOOL);

static id texture_cube(Class cls, SEL cmd, MTLPixelFormat format, NSUInteger size, BOOL mipmapped) {
    return default_texture(original_cube(cls, cmd, format, size, mipmapped));
}

__attribute__((constructor)) static void texture_defaults(void) {
    Class cls = objc_lookUpClass("MTLTextureDescriptor");
    Class meta = object_getClass(cls);
    Class concrete = object_getClass([cls new]);
    original_init = (void *)swipterm_objc_route(concrete, @selector(init), (IMP)texture_init);
    original_new = (void *)swipterm_objc_route(meta, @selector(new), (IMP)texture_new);
    original_2d = (void *)swipterm_objc_route(
        meta, @selector(texture2DDescriptorWithPixelFormat:width:height:mipmapped:), (IMP)texture_2d);
    original_cube = (void *)swipterm_objc_route(meta, @selector(textureCubeDescriptorWithPixelFormat:size:mipmapped:),
                                                (IMP)texture_cube);
}

#define FACTORY(name, ...)                                                                                             \
    static id (*original_##name)(id, SEL, __VA_ARGS__) NS_RETURNS_RETAINED;                                            \
    static id name(id object, SEL cmd, __VA_ARGS__)                                                                    \
    NS_RETURNS_RETAINED

FACTORY(buffer_texture, MTLTextureDescriptor *desc, NSUInteger offset, NSUInteger stride) {
    id translated = host_descriptor(desc);
    return resource(original_buffer_texture(object, cmd, translated, offset, stride), translated != desc);
}

static id buffer(id object, MTLResourceOptions options) {
    if (!object) {
        return nil;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        original_buffer_texture = (void *)swipterm_objc_route(
            object_getClass(object), @selector(newTextureWithDescriptor:offset:bytesPerRow:), (IMP)buffer_texture);
    });
    return resource(object, host_options(options) != options);
}

FACTORY(new_buffer, NSUInteger length, MTLResourceOptions options) {
    return buffer(original_new_buffer(object, cmd, length, host_options(options)), options);
}

FACTORY(copy_buffer, const void *bytes, NSUInteger length, MTLResourceOptions options) {
    return buffer(original_copy_buffer(object, cmd, bytes, length, host_options(options)), options);
}

typedef void (^Deallocator)(void *, NSUInteger);

FACTORY(external_buffer, void *bytes, NSUInteger length, MTLResourceOptions options, Deallocator release) {
    return buffer(original_external_buffer(object, cmd, bytes, length, host_options(options), release), options);
}

FACTORY(indirect_buffer, id desc, NSUInteger count, MTLResourceOptions options) {
    return resource(original_indirect_buffer(object, cmd, desc, count, host_options(options)),
                    host_options(options) != options);
}

FACTORY(counter_buffer, MTLCounterSampleBufferDescriptor *desc, NSError **error) {
    return original_counter_buffer(object, cmd, host_descriptor(desc), error);
}

FACTORY(new_texture, MTLTextureDescriptor *desc) {
    id translated = host_descriptor(desc);
    return resource(original_new_texture(object, cmd, translated), translated != desc);
}

FACTORY(surface_texture, MTLTextureDescriptor *desc, IOSurfaceRef surface, NSUInteger plane) {
    id translated = host_descriptor(desc);
    return resource(original_surface_texture(object, cmd, translated, surface, plane), translated != desc);
}

FACTORY(shared_texture, MTLTextureDescriptor *desc) {
    id translated = host_descriptor(desc);
    return resource(original_shared_texture(object, cmd, translated), translated != desc);
}

static MTLSizeAndAlign (*original_buffer_size)(id, SEL, NSUInteger, MTLResourceOptions);

static MTLSizeAndAlign buffer_size(id object, SEL cmd, NSUInteger length, MTLResourceOptions options) {
    return original_buffer_size(object, cmd, length, host_options(options));
}

static MTLSizeAndAlign (*original_texture_size)(id, SEL, MTLTextureDescriptor *);

static MTLSizeAndAlign texture_size(id object, SEL cmd, MTLTextureDescriptor *desc) {
    return original_texture_size(object, cmd, host_descriptor(desc));
}

void metal_device_storage(Class cls) {
    route_resource(objc_lookUpClass("IOGPUMetalIndirectCommandBuffer"));
    route_resource(objc_lookUpClass("IOGPUMetalResource"));
#define ROUTE(method, name) original_##name = (void *)swipterm_objc_route(cls, @selector(method), (IMP)name)
    ROUTE(newBufferWithLength:options:, new_buffer);
    ROUTE(newBufferWithBytes:length:options:, copy_buffer);
    ROUTE(newBufferWithBytesNoCopy:length:options:deallocator:, external_buffer);
    ROUTE(newIndirectCommandBufferWithDescriptor:maxCommandCount:options:, indirect_buffer);
    ROUTE(newCounterSampleBufferWithDescriptor:error:, counter_buffer);
    ROUTE(newTextureWithDescriptor:, new_texture);
    ROUTE(newTextureWithDescriptor:iosurface:plane:, surface_texture);
    ROUTE(newSharedTextureWithDescriptor:, shared_texture);
    ROUTE(heapBufferSizeAndAlignWithLength:options:, buffer_size);
    ROUTE(heapTextureSizeAndAlignWithDescriptor:, texture_size);
}
