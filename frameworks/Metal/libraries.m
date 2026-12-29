#import <Metal/Metal.h>
#import <objc/runtime.h>
#import "swipterm.h"

bool metal_library_slice(const uint8_t *, size_t, size_t *, size_t *);
bool metal_retarget_library(uint8_t *, size_t);

static dispatch_data_t translated_data(const void *bytes, size_t length, bool dynamic) {
    size_t offset, size;
    if (!metal_library_slice(bytes, length, &offset, &size)) {
        return nil;
    }
    const uint8_t *library = (const uint8_t *)bytes + offset;
    if (dynamic && library[10] != 2) {
        return nil; // MTLB kind, distinct from MTLLibraryType.
    }
    NSMutableData *copy = [NSMutableData dataWithBytes:library length:size];
    if (!metal_retarget_library(copy.mutableBytes, size)) {
        return nil;
    }
    return dispatch_data_create(copy.bytes, size, NULL, ^{ (void)copy; });
}

static dispatch_data_t translated_file(NSURL *url, bool dynamic) {
    if (!url.isFileURL) {
        return nil;
    }
    NSData *file = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL];
    return translated_data(file.bytes, file.length, dynamic);
}

static id (*from_data)(id, SEL, dispatch_data_t, NSError **) NS_RETURNS_RETAINED;

static id load_data(id device, SEL cmd, dispatch_data_t data, NSError **error) NS_RETURNS_RETAINED {
    const void *bytes;
    size_t length;
    __attribute__((objc_precise_lifetime)) dispatch_data_t map = dispatch_data_create_map(data, &bytes, &length);
    dispatch_data_t converted = map ? translated_data(bytes, length, false) : nil;
    return from_data(device, cmd, converted ?: data, error);
}

static id (*from_url)(id, SEL, NSURL *, NSError **) NS_RETURNS_RETAINED;

static id load_url(id device, SEL cmd, NSURL *url, NSError **error) NS_RETURNS_RETAINED {
    dispatch_data_t data = translated_file(url, false);
    return data ? from_data(device, @selector(newLibraryWithData:error:), data, error)
                : from_url(device, cmd, url, error);
}

static id load_path(id device, SEL, NSString *path, NSError **error) NS_RETURNS_RETAINED {
    return load_url(device, @selector(newLibraryWithURL:error:), [NSURL fileURLWithPath:path], error);
}

static dispatch_data_t bundle_library(NSBundle *bundle) {
    return translated_file([bundle URLForResource:@"default" withExtension:@"metallib"], false);
}

static id (*from_bundle)(id, SEL, NSBundle *, NSError **) NS_RETURNS_RETAINED;

static id load_bundle(id device, SEL cmd, NSBundle *bundle, NSError **error) NS_RETURNS_RETAINED {
    dispatch_data_t data = bundle_library(bundle);
    return data ? from_data(device, @selector(newLibraryWithData:error:), data, error)
                : from_bundle(device, cmd, bundle, error);
}

static id (*from_default)(id, SEL) NS_RETURNS_RETAINED;

static id load_default(id device, SEL cmd) NS_RETURNS_RETAINED {
    dispatch_data_t data = bundle_library(NSBundle.mainBundle);
    return data ? from_data(device, @selector(newLibraryWithData:error:), data, NULL) : from_default(device, cmd);
}

static id (*from_dynamic)(id, SEL, NSURL *, NSError **) NS_RETURNS_RETAINED;

static id load_dynamic(id<MTLDevice> device, SEL cmd, NSURL *url, NSError **error) NS_RETURNS_RETAINED {
    dispatch_data_t data = translated_file(url, true);
    if (!data) {
        return from_dynamic(device, cmd, url, error);
    }
    id<MTLLibrary> library = from_data(device, @selector(newLibraryWithData:error:), data, error);
    return library ? [device newDynamicLibrary:library error:error] : nil;
}

void metal_device_libraries(Class cls) {
#define ROUTE(method, name) from_##name = (void *)swipterm_objc_route(cls, @selector(method), (IMP)load_##name)
    ROUTE(newLibraryWithData:error:, data);
    ROUTE(newLibraryWithURL:error:, url);
    swipterm_objc_route(cls, @selector(newLibraryWithFile:error:), (IMP)load_path);
    ROUTE(newDefaultLibraryWithBundle:error:, bundle);
    ROUTE(newDefaultLibrary, default);
    ROUTE(newDynamicLibraryWithURL:error:, dynamic);
}
