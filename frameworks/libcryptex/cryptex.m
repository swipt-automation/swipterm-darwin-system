#import "storage.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// Cryptexes of the container are directories that storaged mounts. storaged checks them against their build manifests
// where macOS checks a manifest that Apple personalized for the machine.
@interface SwiptermComponent : NSObject
@property(copy) NSString *directory;
@property(copy) NSString *variant;
@property(copy) NSString *mount;
@property(copy) NSData *mountPath;
@property(copy) NSData *digest;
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
    request[@"digest"] = component.digest;
    return storage_request(request, nil, error);
}

SWIPTERM_EXPORT int cryptex_bundle_copy_cryptex_for_chip(NSString *bundle, const void *chip, const char *variant,
                                                         void **result) {
    if (!chip || !result) {
        return EINVAL;
    }

    // Every version of img4_chip_instance_t starts with these fields.
    const struct {
        uint16_t version;
        const void *family;
    } *instance = chip;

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
    if (!component_request(component, @"component.resolve", NO, &error)) {
        return (int)error.code ?: EIO;
    }
    *result = (__bridge_retained void *)component;
    return 0;
}

static bool failure(NSError **error, NSError *cause) {
    if (error) {
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        info[NSUnderlyingErrorKey] = cause;
        info[NSLocalizedDescriptionKey] = cause.localizedDescription;
        *error = [NSError errorWithDomain:@"com.apple.security.cryptex" code:5 userInfo:info];
    }
    return false;
}

SWIPTERM_EXPORT bool cryptex_personalize2(SwiptermComponent *component, SwiptermComponentAttributes *attributes,
                                          const void *options, const void *context, NSError **error,
                                          dispatch_queue_t queue, void (^completion)(NSError *, id)) {
    (void)attributes;
    (void)options;
    (void)context;
    (void)error;
    dispatch_async(queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *cause = nil;
        component.digest = component_request(component, @"component.authenticate", NO, &cause);
        if (component.digest) {
            completion(nil, component);
        } else {
            failure(&cause, cause);
            completion(cause, nil);
        }
    });
    return true;
}

SWIPTERM_EXPORT int cryptex_fcopy_personalized_manifest(SwiptermComponent *component, int fd) {
    if (!component.digest) {
        return EAUTH;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{@"SwiptermComponent" : component.digest}
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:NULL];
    if (!data) {
        return EIO;
    }
    for (size_t done = 0; done < data.length;) {
        ssize_t count = write(fd, (const char *)data.bytes + done, data.length - done);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count <= 0) {
            return count < 0 ? errno : EIO;
        }
        done += (size_t)count;
    }
    return 0;
}

SWIPTERM_EXPORT int cryptex_attach_personalized_manifest(SwiptermComponent *component, int fd) {
    if (component.digest) {
        return EEXIST;
    }
    struct stat info;
    if (fstat(fd, &info)) {
        return errno;
    }
    if (!S_ISREG(info.st_mode) || info.st_size <= 0 || info.st_size > (1 << 20)) {
        return EINVAL;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)info.st_size];
    size_t done = 0;
    while (done < data.length) {
        ssize_t count = pread(fd, (char *)data.mutableBytes + done, data.length - done, (off_t)done);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count < 0) {
            return errno;
        }
        if (count == 0) {
            break;
        }
        done += (size_t)count;
    }
    data.length = done;
    NSDictionary *manifest = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    NSData *digest = [manifest isKindOfClass:NSDictionary.class] ? manifest[@"SwiptermComponent"] : nil;
    if (![digest isKindOfClass:NSData.class]) {
        return EINVAL;
    }
    component.digest = digest;
    return 0;
}

SWIPTERM_EXPORT bool cryptex_mount(SwiptermComponent *component, SwiptermComponentAttributes *attributes,
                                   const char **path, NSError **error) {
    (void)attributes;
    NSError *cause = nil;
    component.mount = component_request(component, @"component.mount", NO, &cause);
    if (!component.mount) {
        return failure(error, cause);
    }
    const char *fsr = component.mount.fileSystemRepresentation;
    component.mountPath = [NSData dataWithBytes:fsr length:strlen(fsr) + 1];
    if (path) {
        *path = component.mountPath.bytes;
    }
    return true;
}

SWIPTERM_EXPORT bool cryptex_unmount(SwiptermComponent *component, SwiptermComponentAttributes *attributes,
                                     NSError **error) {
    NSError *cause = nil;
    BOOL force = attributes.mountFlags & 1;
    return component_request(component, @"component.unmount", force, &cause) != nil || failure(error, cause);
}

SWIPTERM_EXPORT id collation_create(void) NS_RETURNS_RETAINED {
    return storage_request(@{@"operation" : @"images"}, nil, NULL);
}

SWIPTERM_EXPORT void collation_foreach(NSArray *images, BOOL (^body)(int64_t index, const char *bundle,
                                                                     const char *version, const char *mount)) {
    int64_t index = 0;
    for (NSDictionary *image in images) {
        NSString *bundle = image[@"bundle"], *version = image[@"version"], *mount = image[@"mount"];
        if (bundle && mount && !body(index++, bundle.UTF8String, version.UTF8String, mount.fileSystemRepresentation)) {
            return;
        }
    }
}
