#import "storage.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

// The guest library is standalone. Component authentication and mounts are confined to the container.
@interface SwiptermComponent : NSObject
@property(copy) NSString *directory;
@property(copy) NSString *variant;
@property(copy) NSString *installation;
@property(copy) NSString *mount;
@property BOOL authenticated;
@end

@implementation SwiptermComponent
@end

@interface SwiptermComponentAttributes : NSObject
@property uint64_t authentication;
@property uint64_t personalizationFlags;
@property uint64_t mountFlags;
@end

@implementation SwiptermComponentAttributes
@end

SWIPTERM_EXPORT id cryptex_attr_create(void) NS_RETURNS_RETAINED {
    return [SwiptermComponentAttributes new];
}

SWIPTERM_EXPORT void cryptex_attr_set_authentication(SwiptermComponentAttributes *attributes, uint64_t value) {
    attributes.authentication = value;
}

SWIPTERM_EXPORT void cryptex_attr_set_personalization_flags(SwiptermComponentAttributes *attributes, uint64_t flags) {
    attributes.personalizationFlags = flags;
}

SWIPTERM_EXPORT void cryptex_attr_set_mount_flags(SwiptermComponentAttributes *attributes, uint64_t flags) {
    attributes.mountFlags = flags;
}

SWIPTERM_EXPORT int cryptex_identity_set_host_identity(void *identity) {
    (void)identity;
    return ENOTSUP;
}

SWIPTERM_EXPORT id cryptex_bundle_create_with_directory(int *directory, uint64_t flags) NS_RETURNS_RETAINED {
    if (!directory || *directory < 0 || flags) {
        return nil;
    }
    char path[PATH_MAX];
    int status = fcntl(*directory, F_GETPATH, path);
    close(*directory);
    *directory = -1;
    return status ? nil : @(path);
}

static id component_request(SwiptermComponent *component, NSString *operation, BOOL force, NSError **error) {
    NSMutableDictionary *request = [@{@"operation" : operation, @"force" : @(force)} mutableCopy];
    request[@"directory"] = component.directory;
    request[@"variant"] = component.variant;
    request[@"installation"] = component.installation;
    return storage_request(request, nil, error);
}

SWIPTERM_EXPORT int cryptex_bundle_copy_cryptex_for_chip(NSString *bundle, const void *chip, const char *variant,
                                                         SwiptermComponent *__strong *result) {
    if (!chip || !result) {
        return EINVAL;
    }

    // IMG4's chip instance starts with the structure version and the family object.
    const struct {
        uint16_t version;
        const void *family;
    } *instance = chip;

    if (instance->version != 6) {
        return ENOTSUP;
    }
    static const void *generic;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *image = dlopen("/usr/lib/libimg4.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (image) {
            generic = dlsym(image, "_img4_chip_cryptex1_generic");
        }
    });
    if (!generic || instance->family != generic) {
        return ENOTSUP;
    }
    SwiptermComponent *component = [SwiptermComponent new];
    component.directory = bundle;
    component.variant = variant ? @(variant) : nil;
    NSError *error = nil;
    component.installation = component_request(component, @"component.resolve", NO, &error);
    if (!component.installation) {
        return (int)error.code ?: EIO;
    }
    *result = component;
    return 0;
}

static bool failure(NSError **error, NSError *cause) {
    if (error) {
        *error = [NSError errorWithDomain:@"com.apple.security.cryptex"
                                     code:5
                                 userInfo:cause ? @{NSUnderlyingErrorKey : cause} : nil];
    }
    return false;
}

SWIPTERM_EXPORT bool cryptex_personalize2(SwiptermComponent *component, SwiptermComponentAttributes *attributes,
                                          const void *options, const void *context, NSError **error,
                                          dispatch_queue_t queue, void (^completion)(NSError *, id)) {
    if (!component || !completion || context || options || attributes.mountFlags || attributes.authentication ||
        attributes.personalizationFlags) {
        return failure(error, [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil]);
    }
    NSError *cause = nil;
    NSString *identifier = component_request(component, @"component.authenticate", NO, &cause);
    if (![identifier isEqual:component.installation]) {
        return failure(error, cause);
    }
    component.authenticated = YES;
    dispatch_async(queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ completion(nil, component); });
    return true;
}

// This is a reference to a container installation, not a personalized manifest. The controller independently
// checks its protected installation record again on mount.
static NSData *reference(SwiptermComponent *component) {
    NSString *value = [@"Swipterm installation " stringByAppendingString:component.installation];
    return [value dataUsingEncoding:NSUTF8StringEncoding];
}

SWIPTERM_EXPORT int cryptex_fcopy_personalized_manifest(SwiptermComponent *component, int fd) {
    if (!component.authenticated) {
        return EAUTH;
    }
    NSData *data = reference(component);
    ssize_t n = write(fd, data.bytes, data.length);
    return n < 0 ? errno : (size_t)n == data.length ? 0 : EIO;
}

SWIPTERM_EXPORT int cryptex_attach_personalized_manifest(SwiptermComponent *component, int fd) {
    uint8_t bytes[128];
    ssize_t n = read(fd, bytes, sizeof(bytes));
    if (n < 0) {
        return errno;
    }
    NSData *data = reference(component);
    if ((size_t)n != data.length || memcmp(bytes, data.bytes, data.length)) {
        return EAUTH;
    }
    component.authenticated = YES;
    return 0;
}

SWIPTERM_EXPORT bool cryptex_mount(SwiptermComponent *component, SwiptermComponentAttributes *attributes,
                                   const char **path, NSError **error) {
    if (attributes.authentication || attributes.personalizationFlags || attributes.mountFlags) {
        return failure(error, [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil]);
    }
    if (!component.authenticated) {
        return failure(error, [NSError errorWithDomain:NSPOSIXErrorDomain code:EAUTH userInfo:nil]);
    }
    component.mount = component_request(component, @"component.mount", NO, error);
    if (!component.mount) {
        return false;
    }
    if (path) {
        *path = component.mount.fileSystemRepresentation;
    }
    return true;
}

SWIPTERM_EXPORT bool cryptex_unmount(SwiptermComponent *component, SwiptermComponentAttributes *attributes,
                                     NSError **error) {
    if (attributes.authentication || attributes.personalizationFlags || (attributes.mountFlags & ~UINT64_C(1))) {
        return failure(error, [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil]);
    }
    return component_request(component, @"component.unmount", attributes.mountFlags == 1, error) != nil;
}
