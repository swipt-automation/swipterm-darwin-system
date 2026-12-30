#import "storaged.h"
#include <errno.h>
#include <pthread.h>
#include <sys/stat.h>

#define COMPONENT_STATE @"/private/var/db/storaged/components"

// A cryptex in a cryptex bundle: a disk image that the build manifest of the bundle lists.
@interface Cryptex : NSObject
@property(copy) NSString *restore;
@property(copy) NSDictionary *manifest;
@property(copy) NSString *image;
@property(copy) NSString *state;
@end

@implementation Cryptex
@end

static bool hex_property(NSDictionary *identity, NSString *key, unsigned int expected) {
    NSString *text = identity[key];
    unsigned int value;
    return [text isKindOfClass:NSString.class] && [[NSScanner scannerWithString:text] scanHexInt:&value] &&
           value == expected;
}

static NSString *manifest_file(Cryptex *component, NSString *entry) {
    NSString *path = component.manifest[entry][@"Info"][@"Path"];
    if (!valid_string(path) || path.isAbsolutePath || [path.pathComponents containsObject:@".."]) {
        return nil;
    }
    return [component.restore stringByAppendingPathComponent:path];
}

static Cryptex *open_component(NSString *directory, NSString *variant, NSError **error) {
    Cryptex *component = [Cryptex new];
    component.restore = [directory stringByAppendingPathComponent:@"Restore"];
    NSURL *url = [NSURL fileURLWithPath:[component.restore stringByAppendingPathComponent:@"BuildManifest.plist"]];
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfURL:url error:error];
    if (!manifest) {
        return nil;
    }
    for (NSDictionary *identity in manifest[@"BuildIdentities"]) {
        // The generic Cryptex1 coprocessor, for which every Mac with Apple silicon has its cryptexes personalized.
        if (!hex_property(identity, @"Cryptex1,ChipID", 0xff10) ||
            !hex_property(identity, @"Cryptex1,ProductClass", 0xf1) ||
            (variant && ![identity[@"Info"][@"Variant"] isEqual:variant])) {
            continue;
        }
        component.manifest = identity[@"Manifest"];
        component.image = manifest_file(component, @"Cryptex1,GenericDmg");
        if (!component.image) {
            return failure(error, EINVAL);
        }
        NSData *name = data_digest([component.image dataUsingEncoding:NSUTF8StringEncoding]);
        component.state = [COMPONENT_STATE stringByAppendingPathComponent:hex_string(name)];
        return component;
    }
    return failure(error, ESRCH);
}

// Checks the files of the component against the manifest, once until its image changes. Returns the record of that.
static NSDictionary *authenticate(Cryptex *component, uid_t uid, NSError **error) {
    struct stat info;
    int code = check_readable(component.image, uid, &info);
    if (code) {
        return failure(error, code);
    }
    NSURL *file = [NSURL fileURLWithPath:[component.state stringByAppendingPathComponent:@"Record.plist"]];
    NSData *digest = component.manifest[@"Cryptex1,GenericDmg"][@"Digest"];
    NSArray *stamp = @[ @(info.st_ino), @(info.st_size), @(info.st_mtimespec.tv_sec), @(info.st_mtimespec.tv_nsec) ];
    NSDictionary *record = [NSDictionary dictionaryWithContentsOfURL:file error:NULL];
    if (record && [record[@"digest"] isEqual:digest] && [record[@"stamp"] isEqual:stamp]) {
        return record;
    }
    if (image_attached(component.image)) {
        return failure(error, EBUSY);
    }
    for (NSString *entry in component.manifest) {
        NSString *path = manifest_file(component, entry);
        NSData *actual = path ? file_digest(path, DIGEST_SHA384, error) : failure(error, EINVAL);
        if (!actual) {
            return nil;
        }
        if (![actual isEqual:component.manifest[entry][@"Digest"]]) {
            return failure(error, EAUTH);
        }
    }
    NSURL *plist = [NSURL fileURLWithPath:manifest_file(component, @"Cryptex1,CryptexInfoPlist") ?: @"/"];
    NSDictionary *bundle = [NSDictionary dictionaryWithContentsOfURL:plist error:error];
    if (!bundle) {
        return nil;
    }
    if (!valid_name(bundle[@"CFBundleIdentifier"]) || !valid_name(bundle[@"CFBundleVersion"])) {
        return failure(error, EINVAL);
    }
    record = @{
        @"image" : component.image,
        @"digest" : digest,
        @"stamp" : stamp,
        @"bundle" : bundle[@"CFBundleIdentifier"],
        @"version" : bundle[@"CFBundleVersion"]
    };
    NSFileManager *manager = NSFileManager.defaultManager;
    if (!remove_if_present(component.state, error) || ![manager createDirectoryAtPath:component.state
                                                          withIntermediateDirectories:YES
                                                                           attributes:nil
                                                                                error:error]) {
        return nil;
    }
    return [record writeToURL:file error:error] ? record : nil;
}

static id mount(Cryptex *component, NSData *expectedDigest, uid_t uid, NSError **error) {
    NSDictionary *record = authenticate(component, uid, error);
    if (!record) {
        return nil;
    }
    if (expectedDigest && (![expectedDigest isKindOfClass:NSData.class] || ![record[@"digest"] isEqual:expectedDigest])) {
        return failure(error, EAUTH);
    }
    NSString *volume = [component.state stringByAppendingPathComponent:@"Volume"];
    if (![NSFileManager.defaultManager fileExistsAtPath:volume]) {
        NSString *partial = [component.state stringByAppendingPathComponent:@"Partial"];
        if (!remove_if_present(partial, error)) {
            return nil;
        }
        int code = image_extract(component.image, partial, error);
        if (code) {
            return *error ? nil : failure(error, code);
        }
        if (rename(partial.fileSystemRepresentation, volume.fileSystemRepresentation)) {
            return failure(error, errno);
        }
    }
    return image_mount(component.image, volume, record, uid, error);
}

static id perform(NSDictionary *request, uid_t uid, NSError **error) {
    NSString *directory = request[@"directory"];
    NSString *variant = request[@"variant"];
    char resolved[PATH_MAX];
    if (!valid_string(directory) || !directory.isAbsolutePath || (variant && !valid_string(variant))) {
        return failure(error, EINVAL);
    }
    if (!realpath(directory.fileSystemRepresentation, resolved)) {
        return failure(error, errno);
    }
    Cryptex *component = open_component(@(resolved), variant, error);
    if (!component) {
        return nil;
    }
    NSString *op = request[@"operation"];
    if ([op isEqual:@"component.resolve"]) {
        return @YES;
    }
    if ([op isEqual:@"component.authenticate"]) {
        return authenticate(component, uid, error)[@"digest"];
    }
    if ([op isEqual:@"component.mount"]) {
        return mount(component, request[@"digest"], uid, error);
    }
    if ([op isEqual:@"component.unmount"]) {
        NSDictionary *eject = @{
            @"operation" : @"eject",
            @"source" : component.image,
            @"unmount" : @YES,
            @"force" : @([request[@"force"] boolValue])
        };
        id result = image_request(eject, uid, nil, error);
        return *error ? nil : result;
    }
    return failure(error, ENOTSUP);
}

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

id component_request(NSDictionary *request, uid_t uid, NSError **error) {
    pthread_mutex_lock(&lock);
    id result = perform(request, uid, error);
    pthread_mutex_unlock(&lock);
    return result;
}

static bool purge(NSString *directory, uid_t uid, NSError **error) {
    NSString *prefix = [directory stringByAppendingString:@"/"];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:COMPONENT_STATE error:NULL]) {
        NSString *state = [COMPONENT_STATE stringByAppendingPathComponent:name];
        NSURL *file = [NSURL fileURLWithPath:[state stringByAppendingPathComponent:@"Record.plist"]];
        NSString *image = [NSDictionary dictionaryWithContentsOfURL:file error:NULL][@"image"];
        if (![image hasPrefix:prefix]) {
            continue;
        }
        if (image_attached(image) && (!image_request(
                                          @{@"operation" : @"eject",
                                            @"source" : image,
                                            @"unmount" : @YES},
                                          uid, 0, error) ||
                                      *error)) {
            return false;
        }
        if (!remove_if_present(state, error)) {
            return false;
        }
    }
    return true;
}

bool components_purge(NSString *directory, uid_t uid, NSError **error) {
    pthread_mutex_lock(&lock);
    bool result = purge(directory, uid, error);
    pthread_mutex_unlock(&lock);
    return result;
}

bool components_start(NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    for (NSString *name in [manager contentsOfDirectoryAtPath:COMPONENT_STATE error:NULL]) {
        NSString *state = [COMPONENT_STATE stringByAppendingPathComponent:name];
        NSURL *file = [NSURL fileURLWithPath:[state stringByAppendingPathComponent:@"Record.plist"]];
        NSString *image = [NSDictionary dictionaryWithContentsOfURL:file error:NULL][@"image"];
        bool unused = !image || ![manager fileExistsAtPath:image];
        if (!remove_if_present(unused ? state : [state stringByAppendingPathComponent:@"Partial"], error)) {
            return false;
        }
    }
    return true;
}
