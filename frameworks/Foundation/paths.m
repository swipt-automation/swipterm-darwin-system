#import "foundation.h"

#import <objc/runtime.h>
#include <errno.h>
#include <grp.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

// MARK: - Results

static void *autoreleased(id object) {
    return object == nil ? nullptr : (void *)CFAutorelease((__bridge_retained CFTypeRef)object);
}

static void guest_error(void *slot) {
    if (slot != nullptr) {
        NSError *error = (__bridge NSError *)*(void **)slot;
        NSError *guest = guest_file_error(error);
        if (guest != error) {
            *(void **)slot = autoreleased(guest);
        }
    }
}

static void path_error(void *slot) {
    if (slot != nullptr) {
        *(void **)slot = autoreleased([NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
    }
}

// MARK: - Attributes

// The host's file manager tells of the owner and the permissions of the host file.
static NSDictionary *guest_attributes(NSDictionary *attributes, const struct stat *info) {
    NSMutableDictionary *result = [attributes mutableCopy];
    const struct passwd *user = getpwuid(info->st_uid);
    const struct group *group = getgrgid(info->st_gid);
    result[NSFileOwnerAccountID] = @(info->st_uid);
    result[NSFileOwnerAccountName] = user != nullptr ? @(user->pw_name) : nil;
    result[NSFileGroupOwnerAccountID] = @(info->st_gid);
    result[NSFileGroupOwnerAccountName] = group != nullptr ? @(group->gr_name) : nil;
    result[NSFilePosixPermissions] = @(info->st_mode & ALLPERMS);
    result[NSFileSystemNumber] = @(info->st_dev);
    // The container keeps the attributes of the guest in extended attributes that guests do not see.
    NSMutableDictionary *extended = [result[@"NSFileExtendedAttributes"] mutableCopy];
    for (NSString *name in extended.allKeys) {
        if ([name hasPrefix:@"com.swipterm."]) {
            [extended removeObjectForKey:name];
        }
    }
    result[@"NSFileExtendedAttributes"] = extended.count != 0 ? extended : nil;
    return result;
}

// Sets what the host's file manager cannot.
static bool set_guest_attributes(NSString *file, NSDictionary *attributes) {
    const char *path = file.fileSystemRepresentation;
    NSNumber *uid = attributes[NSFileOwnerAccountID];
    NSNumber *gid = attributes[NSFileGroupOwnerAccountID];
    NSString *user = attributes[NSFileOwnerAccountName];
    NSString *group = attributes[NSFileGroupOwnerAccountName];
    if (uid == nil && user != nil) {
        const struct passwd *entry = getpwnam(user.UTF8String);
        uid = entry != nullptr ? @(entry->pw_uid) : nil;
    }
    if (gid == nil && group != nil) {
        const struct group *entry = getgrnam(group.UTF8String);
        gid = entry != nullptr ? @(entry->gr_gid) : nil;
    }
    if ((uid != nil || gid != nil) && chown(path, uid != nil ? uid.unsignedIntValue : (uid_t)-1,
                                            gid != nil ? gid.unsignedIntValue : (gid_t)-1) != 0) {
        return false;
    }
    NSNumber *permissions = attributes[NSFilePosixPermissions];
    if (permissions != nil && chmod(path, permissions.unsignedShortValue) != 0) {
        return false;
    }
    NSNumber *immutable = attributes[NSFileImmutable];
    NSNumber *appendOnly = attributes[NSFileAppendOnly];
    if (immutable != nil || appendOnly != nil) {
        struct stat info;
        if (stat(path, &info) != 0) {
            return false;
        }
        uint32_t flags = info.st_flags;
        if (immutable.boolValue) {
            flags |= UF_IMMUTABLE;
        }
        if (appendOnly.boolValue) {
            flags |= UF_APPEND;
        }
        if (chflags(path, flags) != 0) {
            return false;
        }
    }
    return true;
}

// Takes the attributes that set_guest_attributes sets out of `attributes`.
static NSDictionary *take_guest_attributes(NSDictionary **attributes, bool permissions) {
    NSMutableDictionary *taken = [NSMutableDictionary dictionary];
    for (NSFileAttributeKey key in @[
             NSFileOwnerAccountID, NSFileOwnerAccountName, NSFileGroupOwnerAccountID, NSFileGroupOwnerAccountName,
             NSFilePosixPermissions
         ]) {
        if (permissions || ![key isEqualToString:NSFilePosixPermissions]) {
            taken[key] = (*attributes)[key];
        }
    }
    if (taken.count == 0) {
        return nil;
    }
    for (NSFileAttributeKey key in @[ NSFileImmutable, NSFileAppendOnly ]) {
        NSNumber *flag = (*attributes)[key];
        if ([flag isKindOfClass:NSNumber.class] && flag.boolValue) {
            taken[key] = flag;
        }
    }
    NSMutableDictionary *rest = [*attributes mutableCopy];
    [rest removeObjectsForKeys:taken.allKeys];
    *attributes = rest;
    return taken;
}

// MARK: - Table

typedef void *(*forward)(void *, SEL, void *, void *, void *, void *, void *, void *);

typedef struct {
    const char *cls;
    const char *selector;
    bool class_method;
    // Bit n set: argument n (after the selector) is a path that the method follows, or acts on itself.
    uint8_t follow;
    uint8_t nofollow;
    // The NSError ** argument, or -1.
    int8_t error;
    // The receiver is an absolute path (NSString), and so is the result.
    bool self_path;
    bool result_path;
    // Atomic NSData and collection writes replace the link, ordinary writes follow it.
    bool atomic_write;
    bool create_directory;
    bool wrapper_write;
} path_hook;

// What a method does with files, by its selector.
typedef struct {
    // Bit n set: the method can create a file at argument n.
    uint8_t creates;
    // Whether the result is a dictionary of the attributes of the file at the first argument.
    bool describes;
    // The argument with the attributes to set, or -1, and that with the file to set them for.
    int8_t attributes;
    int8_t target;
} file_effect;

static file_effect selector_effect(const path_hook *hook) {
    static const char *const creators[] = {
        "write", "create", "_web_create", "archive", "initWithPath:flags:", "initWithURL:flags:",
    };
    static const char *const descriptions[] = {
        "attributesOfItemAtPath:error:",
        "_attributesOfItemAtPath:filterResourceFork:error:",
        "_attributesOfItemAtURL:filterResourceFork:error:",
        "fileAttributesAtPath:traverseLink:",
    };

    static const struct {
        const char *selector;
        int8_t attributes;
        int8_t target;
    } setters[] = {
        {"setAttributes:ofItemAtPath:error:", 0, 1},
        {"changeFileAttributes:atPath:", 0, 1},
        {"createDirectoryAtPath:attributes:", 1, 0},
        {"createDirectoryAtPath:withIntermediateDirectories:attributes:error:", 2, 0},
        {"createDirectoryAtURL:withIntermediateDirectories:attributes:error:", 2, 0},
        {"createFileAtPath:contents:attributes:", 2, 0},
    };

    file_effect effect = {.attributes = -1};
    for (size_t index = 0; index < sizeof(creators) / sizeof(*creators); ++index) {
        if (strncmp(hook->selector, creators[index], strlen(creators[index])) == 0) {
            effect.creates = hook->follow | hook->nofollow;
        }
    }
    for (size_t index = 0; index < sizeof(descriptions) / sizeof(*descriptions); ++index) {
        effect.describes |= strcmp(hook->selector, descriptions[index]) == 0;
    }
    for (size_t index = 0; index < sizeof(setters) / sizeof(*setters); ++index) {
        if (strcmp(hook->selector, setters[index].selector) == 0) {
            effect.attributes = setters[index].attributes;
            effect.target = setters[index].target;
        }
    }
    return effect;
}

#define ERR(index) .error = index
#define NO_ERR .error = -1

static const path_hook path_hooks[] = {
#include "file_paths.inc"
#include "url_paths.inc"
    {"NSString", "stringByResolvingSymlinksInPath", false, 0, 0, NO_ERR, true, true},
    {"NSString", "stringByStandardizingPath", false, 0, 0, NO_ERR, true, true},
};

// A host implementation can tail-call another routed method with the guest's
// return address. A URL method may also pass the physical path of its URL
// to a path method. Recognize that path only within this forwarding call.
static thread_local id __strong *forwarded_paths;

static bool already_forwarded(id value) {
    if (forwarded_paths != nullptr && value != nil) {
        for (int index = 0; index < 6; ++index) {
            id mapped = forwarded_paths[index];
            if (value == mapped || ([mapped isKindOfClass:NSURL.class] && [value isKindOfClass:NSString.class] &&
                                    [value isEqualToString:[mapped path]])) {
                return true;
            }
        }
    }
    return false;
}

// macOS accepts an existing directory link when creating intermediate
// directories, but rejects a dangling link anywhere in the missing suffix.
static bool can_create_directories(NSURL *url, void *error) {
    if (!url.isFileURL) {
        return true;
    }
    NSString *path = url.path;
    bool blocked = false;
    struct stat info;
    for (NSString *part = path; part.length > 1 && !blocked; part = part.stringByDeletingLastPathComponent) {
        const char *name = part.fileSystemRepresentation;
        if (lstat(name, &info) == 0) {
            if (!S_ISLNK(info.st_mode) || stat(name, &info) == 0) {
                return true;
            }
            blocked = true;
        } else if (errno == ENOTDIR) {
            blocked = true;
        } else if (errno != ENOENT) {
            return true;
        }
    }
    if (blocked && error != nullptr) {
        *(void **)error = autoreleased([NSError errorWithDomain:NSCocoaErrorDomain
                                                           code:NSFileWriteUnknownError
                                                       userInfo:@{NSFilePathErrorKey : path}]);
    }
    return !blocked;
}

// Foundation tests whether the destination exists before replacing it.
// It cannot do that test through an absolute guest link. Write the complete
// wrapper beside the link and exchange the two entries in the guest namespace.
static bool replace_link(NSFileWrapper *wrapper, NSString *path, NSUInteger options, void *error) {
    struct stat info;
    if (stat(path.fileSystemRepresentation, &info) != 0) {
        if (errno != ENOENT) {
            path_error(error);
            return false;
        }
        if (error != nullptr) {
            *(void **)error = autoreleased([NSError errorWithDomain:NSCocoaErrorDomain
                                                               code:NSFileWriteFileExistsError
                                                           userInfo:@{NSFilePathErrorKey : path}]);
        }
        return false;
    }
    NSString *pattern = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".swipterm.XXXXXX"];
    char directory[PATH_MAX];
    if (![pattern getFileSystemRepresentation:directory maxLength:sizeof(directory)]) {
        errno = ENAMETOOLONG;
        path_error(error);
        return false;
    }
    if (mkdtemp(directory) == nullptr) {
        path_error(error);
        return false;
    }
    NSString *parent = @(directory);
    @try {
        NSString *staged = [parent stringByAppendingPathComponent:path.lastPathComponent];
        NSError *failure = nil;
        NSURL *temporary = [NSURL fileURLWithPath:staged isDirectory:wrapper.isDirectory];
        if (![wrapper writeToURL:temporary
                            options:options & ~NSFileWrapperWritingAtomic
                originalContentsURL:nil
                              error:&failure]) {
            if (error != nullptr) {
                *(void **)error = autoreleased(failure);
            }
            return false;
        }
        if (renamex_np(staged.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_SWAP) != 0) {
            path_error(error);
            return false;
        }
        return true;
    } @finally {
        [NSFileManager.defaultManager removeItemAtPath:parent error:nullptr];
    }
}

static NSString *path_of(id file) {
    return [file isKindOfClass:NSURL.class] ? [file path] : file;
}

static NSURL *directory_item(NSURL *item, NSURL *base, NSString *prefix, BOOL relative) {
    if (item == nil || !prefix || ![item.path hasPrefix:prefix]) {
        return guest_url(item);
    }
    NSString *path = [item.path substringFromIndex:prefix.length];
    return relative ? [NSURL fileURLWithPath:path isDirectory:item.hasDirectoryPath relativeToURL:base]
                    : [base.absoluteURL URLByAppendingPathComponent:path isDirectory:item.hasDirectoryPath];
}

@interface SwiptermURLDirectoryEnumerator : NSDirectoryEnumerator <NSURL *>
@property(nonatomic, strong) NSDirectoryEnumerator<NSURL *> *source;
@property(nonatomic, strong) NSURL *base;
@property(nonatomic, copy) NSString *prefix;
@property(nonatomic) BOOL relative;
@end

@implementation SwiptermURLDirectoryEnumerator

- (NSURL *)nextObject {
    return directory_item([_source nextObject], _base, _prefix, _relative);
}

- (void)skipDescendants {
    [_source skipDescendants];
}

- (void)skipDescendents {
    [_source skipDescendants];
}

- (NSUInteger)level {
    return _source.level;
}

- (BOOL)isEnumeratingDirectoryPostOrder {
    return _source.isEnumeratingDirectoryPostOrder;
}

- (NSDictionary *)fileAttributes {
    return _source.fileAttributes;
}

- (NSDictionary *)directoryAttributes {
    return _source.directoryAttributes;
}

@end

static id path_forwarder(IMP original, SEL selector, path_hook hook) {
    forward call = (forward)original;
    file_effect effect = selector_effect(&hook);
    bool enumerate = selector == @selector(enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:);
    bool coordinate = strcmp(hook.cls, "NSFileCoordinator") == 0;
    bool listing = selector == @selector(contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:);
    bool urls = selector == @selector(URLForResource:withExtension:subdirectory:inBundleWithURL:) ||
                selector == @selector(URLsForResourcesWithExtension:subdirectory:inBundleWithURL:);
    bool replacement =
        selector == @selector(replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:) ||
        strcmp(hook.selector, "_replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:") == 0;
    return ^void *(void *self, void *a0, void *a1, void *a2, void *a3, void *a4, void *a5) {
        void *arguments[6] = {a0, a1, a2, a3, a4, a5};
        id holders[6];
        NSString *target = nil;
        NSDictionary *attributes = nil;
        __attribute__((objc_precise_lifetime)) NSDictionary *host_attributes = nil;
        if (effect.describes || effect.attributes >= 0) {
            id file = (__bridge id)arguments[effect.target];
            target = already_forwarded(file) ? nil : path_of(file);
        }
        if (target.length > 0 && effect.attributes >= 0) {
            host_attributes = (__bridge NSDictionary *)arguments[effect.attributes];
            // The host gives the permissions to what it creates.
            attributes = take_guest_attributes(&host_attributes, effect.creates == 0);
            arguments[effect.attributes] = (__bridge void *)host_attributes;
            struct stat info;
            if (strncmp(hook.selector, "createDirectory", 15) == 0 && attributes != nil &&
                lstat(target.fileSystemRepresentation, &info) == 0) {
                attributes = nil;
            }
        }
        for (int index = 0; index < 6; ++index) {
            uint8_t bit = (uint8_t)(1U << index);
            if (((hook.follow | hook.nofollow) & bit) != 0) {
                id value = (__bridge id)arguments[index];
                if (already_forwarded(value)) {
                    holders[index] = value;
                    continue;
                }
                bool follow = (hook.follow & bit) != 0;
                if (hook.atomic_write && ((uintptr_t)a1 & NSDataWritingAtomic) != 0) {
                    follow = false;
                }
                if (hook.create_directory && (BOOL)(uintptr_t)a1) {
                    if (!can_create_directories(value, arguments[hook.error])) {
                        return nullptr;
                    }
                    follow = true;
                }
                if (hook.wrapper_write && index == 0) {
                    NSFileWrapper *wrapper = (__bridge NSFileWrapper *)self;
                    NSUInteger options = (uintptr_t)a1;
                    NSURL *url = value;
                    if (!(options & NSFileWrapperWritingAtomic)) {
                        follow = wrapper.isRegularFile;
                    } else if (url.isFileURL && a2 == nullptr) {
                        struct stat info;
                        NSString *path = url.path;
                        if (lstat(path.fileSystemRepresentation, &info) == 0 && S_ISLNK(info.st_mode)) {
                            bool ok = replace_link(wrapper, path, options, arguments[hook.error]);
                            return (void *)(uintptr_t)ok;
                        }
                    }
                }
                holders[index] =
                    [value isKindOfClass:NSURL.class] ? resource_url(value, follow) : host_path(value, follow);
                if (holders[index] == nil && value != nil) {
                    if (hook.error >= 0) {
                        path_error(arguments[hook.error]);
                    }
                    if (strncmp(hook.selector, "init", 4) == 0) {
                        CFRelease(self);
                    }
                    return nullptr;
                }
                arguments[index] = (__bridge void *)holders[index];
                if (holders[index] == value) {
                    holders[index] = nil;
                }
            }
        }
        NSString *host_self = nil;
        if (hook.self_path && [(__bridge NSString *)self isAbsolutePath]) {
            host_self = host_path((__bridge NSString *)self, true);
            if (host_self == nil) {
                return self;
            }
            self = (__bridge void *)host_self;
        }
        void *creations[6] = {};
        for (int index = 0; index < 6; ++index) {
            if ((effect.creates & (1U << index)) != 0) {
                id file = (__bridge id)arguments[index];
                NSString *path = [file isKindOfClass:NSURL.class] ? [file path] : file;
                creations[index] = swipterm_creation_begin(path.UTF8String);
            }
        }
        __attribute__((objc_precise_lifetime)) id callback = nil;
        if (enumerate && a3) {
            BOOL (^handler)(NSURL *, NSError *) = (__bridge id)a3;
            callback = ^BOOL(NSURL *url, NSError *error) { return handler(guest_url(url), guest_file_error(error)); };
            arguments[3] = (__bridge void *)callback;
        } else if (coordinate && arguments[hook.error + 1]) {
            if (hook.error == 2) {
                void (^accessor)(NSURL *) = (__bridge id)a3;
                callback = ^(NSURL *url) { accessor(guest_url(url)); };
            } else {
                void (^accessor)(NSURL *, NSURL *) = (__bridge id)a5;
                callback = ^(NSURL *first, NSURL *second) { accessor(guest_url(first), guest_url(second)); };
            }
            arguments[hook.error + 1] = (__bridge void *)callback;
        }
        id __strong *previous = forwarded_paths;
        forwarded_paths = holders;
        void *result;
        @try {
            result = call(self, selector, arguments[0], arguments[1], arguments[2], arguments[3], arguments[4],
                          arguments[5]);
        } @finally {
            forwarded_paths = previous;
            for (int index = 0; index < 6; ++index) {
                swipterm_creation_end(creations[index]);
            }
        }
        if (strcmp(hook.cls, "NSOutputStream") == 0 && result != nullptr) {
            id file = (__bridge id)arguments[0];
            objc_setAssociatedObject((__bridge id)result, sel_registerName(SWIPTERM_STREAM_PATH),
                                     [file isKindOfClass:NSURL.class] ? [file path] : file, OBJC_ASSOCIATION_COPY);
        }
        if (hook.error >= 0) {
            guest_error(arguments[hook.error]);
        }
        if (effect.describes && result != nullptr && target.length > 0) {
            struct stat info;
            const char *path = target.fileSystemRepresentation;
            bool follow = strcmp(hook.selector, "fileAttributesAtPath:traverseLink:") == 0 && (BOOL)(uintptr_t)a1;
            if ((follow ? stat(path, &info) : lstat(path, &info)) == 0) {
                result = autoreleased(guest_attributes((__bridge NSDictionary *)result, &info));
            }
        }
        if (attributes != nil && (BOOL)(uintptr_t)result && !set_guest_attributes(target, attributes)) {
            if (hook.error >= 0) {
                path_error(arguments[hook.error]);
            }
            return nullptr;
        }
        if ((enumerate || listing) && result) {
            NSURL *base = (__bridge NSURL *)a0;
            NSString *root = [(__bridge NSURL *)arguments[0] path];
            NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
            BOOL relative = ((uintptr_t)a2 & NSDirectoryEnumerationProducesRelativePathURLs) != 0;
            if (listing) {
                NSArray *files = (__bridge NSArray *)result;
                NSMutableArray *items = [NSMutableArray arrayWithCapacity:files.count];
                for (NSURL *item in files) {
                    [items addObject:directory_item(item, base, prefix, relative)];
                }
                return autoreleased(items);
            }
            SwiptermURLDirectoryEnumerator *enumerator = [SwiptermURLDirectoryEnumerator new];
            enumerator.source = (__bridge NSDirectoryEnumerator *)result;
            enumerator.base = base;
            enumerator.prefix = prefix;
            enumerator.relative = relative;
            return autoreleased(enumerator);
        }
        if (urls && result) {
            return autoreleased(guest_result((__bridge id)result));
        }
        if (replacement && result && a4) {
            *(void **)a4 = autoreleased(guest_url((__bridge NSURL *)*(void **)a4));
        }
        if (hook.result_path && result != nullptr && host_self != nil) {
            NSString *guest = guest_path((__bridge NSString *)result);
            if (guest != (__bridge NSString *)result) {
                result = autoreleased(guest);
            }
        }
        return result;
    };
}

static NSArray<Class> *hook_classes(Class cls) {
    if (cls == NSString.class) {
        return cluster_classes(NSString.class, NSMutableString.class);
    }
    if (cls == NSData.class) {
        return cluster_classes(NSData.class, NSMutableData.class);
    }
    if (cls == NSDictionary.class) {
        return cluster_classes(NSDictionary.class, NSMutableDictionary.class);
    }
    if (cls == NSArray.class) {
        return cluster_classes(NSArray.class, NSMutableArray.class);
    }
    if (cls == NSInputStream.class || cls == NSOutputStream.class || cls == NSFileHandle.class) {
        return cluster_classes(cls, Nil);
    }
    return @[ cls ];
}

static void table_init(void) {
    for (size_t index = 0; index < sizeof(path_hooks) / sizeof(path_hooks[0]); ++index) {
        path_hook hook = path_hooks[index];
        Class cls = objc_getClass(hook.cls);
        if (cls == Nil) {
            continue;
        }
        SEL selector = sel_registerName(hook.selector);
        hook_cluster(hook_classes(cls), selector, hook.class_method,
                     ^id(IMP original) { return path_forwarder(original, selector, hook); });
    }
}

static void streams_init(void) {
    Class stream = object_getClass([NSOutputStream outputStreamToMemory]);
    hook(stream, @selector(open), false, ^id(IMP original) {
        return ^(id self) {
            NSString *path = objc_getAssociatedObject(self, sel_registerName(SWIPTERM_STREAM_PATH));
            void *creation = swipterm_creation_begin(path.UTF8String);
            ((void (*)(id, SEL))original)(self, @selector(open));
            swipterm_creation_end(creation);
        };
    });
}

// MARK: - Strings

// The implementation of stringByStandardizingPath that host code reaches, which takes the path as it is.
static IMP standardize_path;

static void strings_init(void) {
    standardize_path = [NSString instanceMethodForSelector:@selector(stringByStandardizingPath)];
    NSArray<Class> *strings = cluster_classes(NSString.class, NSMutableString.class);
    hook_cluster(strings, @selector(stringByExpandingTildeInPath), false,
                 ^id(IMP original) { return ^NSString *(id self) { return expand_tilde(self); }; });
    hook_cluster(strings, @selector(stringByAbbreviatingWithTildeInPath), false, ^id(IMP original) {
        return ^NSString *(id self) {
            NSString *home = guest_home();
            NSString *standard =
                ((NSString * (*)(id, SEL)) standardize_path)(self, @selector(stringByStandardizingPath));
            if (home.length > 0) {
                if ([standard isEqualToString:home]) {
                    return @"~";
                }
                if ([standard hasPrefix:[home stringByAppendingString:@"/"]]) {
                    return [@"~" stringByAppendingString:[standard substringFromIndex:home.length]];
                }
            }
            return standard;
        };
    });
}

// MARK: - Legacy file functions

SWIPTERM_EXPORT long _NXAccessFile(NSString *path, long mode) {
    return access(path.fileSystemRepresentation, (int)mode);
}

SWIPTERM_EXPORT long _NXStatFile(NSString *path, struct stat *info) {
    return stat(path.fileSystemRepresentation, info);
}

SWIPTERM_EXPORT long _NXRenameFile(NSString *source, NSString *destination) {
    return [NSFileManager.defaultManager moveItemAtPath:source toPath:destination error:nullptr] ? 0 : -1;
}

SWIPTERM_EXPORT long _NXMakeDirs(NSString *path, long mode) {
    NSFileManager *manager = NSFileManager.defaultManager;
    if ([manager fileExistsAtPath:path]) {
        return 0;
    }
    return [manager createDirectoryAtPath:path
               withIntermediateDirectories:YES
                                attributes:@{
                                    NSFilePosixPermissions : @(mode)
                                }
                                     error:nullptr]
               ? 0
               : -1;
}

// MARK: - File manager

static NSError *trash_error(NSURL *url, int code) {
    NSInteger cocoa = NSFileWriteUnknownError;
    switch (code) {
    case ENOENT:
        cocoa = NSFileNoSuchFileError;
        break;
    case EACCES:
    case EPERM:
        cocoa = NSFileWriteNoPermissionError;
        break;
    case EROFS:
        cocoa = NSFeatureUnsupportedError;
        break;
    }
    return [NSError errorWithDomain:NSCocoaErrorDomain
                               code:cocoa
                           userInfo:@{
                               NSURLErrorKey : url,
                               @"NSUserStringVariant" : @"Trash",
                               NSUnderlyingErrorKey : [NSError errorWithDomain:NSPOSIXErrorDomain
                                                                          code:code
                                                                      userInfo:nil],
                           }];
}

static NSString *move_into(NSString *trash, NSString *path) {
    if (mkdir(trash.fileSystemRepresentation, 0700) != 0 && errno != EEXIST) {
        return nil;
    }
    NSString *name = path.lastPathComponent;
    NSString *target = [trash stringByAppendingPathComponent:name];
    while (renamex_np(path.fileSystemRepresentation, target.fileSystemRepresentation, RENAME_EXCL) != 0) {
        if (errno != EEXIST) {
            return nil;
        }
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"HH-mm-ss-SSS";
        NSString *unique = [NSString stringWithFormat:@"%@ %@", name, [formatter stringFromDate:[NSDate date]]];
        if (name.pathExtension.length > 0) {
            unique = [unique stringByAppendingPathExtension:name.pathExtension];
        }
        target = [trash stringByAppendingPathComponent:unique];
    }
    return target;
}

static NSString *move_to_trash(NSString *path) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) {
        return nil;
    }
    NSString *trash = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
    NSString *parent = path.stringByDeletingLastPathComponent;
    if ([parent.stringByStandardizingPath isEqual:trash.stringByStandardizingPath]) {
        return path;
    }
    NSString *target = move_into(trash, path);
    if (target != nil || errno != EXDEV) {
        return target;
    }
    // Other volumes have a trash of their own.
    struct statfs volume;
    if (statfs(parent.fileSystemRepresentation, &volume) != 0) {
        return nil;
    }
    NSString *trashes = [@(volume.f_mntonname) stringByAppendingPathComponent:@".Trashes"];
    if (mkdir(trashes.fileSystemRepresentation, 0333) == 0) {
        chmod(trashes.fileSystemRepresentation, S_ISVTX | 0333);
    } else if (errno != EEXIST) {
        return nil;
    }
    return move_into([trashes stringByAppendingPathComponent:[NSString stringWithFormat:@"%u", getuid()]], path);
}

@interface SwiptermFileManagerDelegate : NSObject <NSFileManagerDelegate>
@property(nonatomic, weak) id<NSFileManagerDelegate> target;
@end

@implementation SwiptermFileManagerDelegate

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [_target respondsToSelector:selector];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    return [(id)_target methodSignatureForSelector:selector] ?: [super methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    id target = _target;
    if ([NSStringFromSelector(invocation.selector) hasPrefix:@"fileManager:"]) {
        NSMethodSignature *signature = invocation.methodSignature;
        [invocation retainArguments];
        for (NSUInteger i = 3; i < signature.numberOfArguments; ++i) {
            if (*[signature getArgumentTypeAtIndex:i] == '@') {
                __unsafe_unretained id value = nil;
                [invocation getArgument:&value atIndex:i];
                id guest = guest_result(value);
                [invocation setArgument:&guest atIndex:i];
            }
        }
    }
    [invocation invokeWithTarget:target];
}

@end

static void file_manager_init(void) {
    Class manager = NSFileManager.class;
    hook(manager, @selector(setDelegate:), false, ^id(IMP original) {
        return ^(id self, id delegate) {
            SwiptermFileManagerDelegate *proxy = nil;
            if (delegate) {
                proxy = [SwiptermFileManagerDelegate new];
                proxy.target = delegate;
            }
            ((void (*)(id, SEL, id))original)(self, @selector(setDelegate:), proxy);
            objc_setAssociatedObject(self, @selector(setDelegate:), proxy, OBJC_ASSOCIATION_RETAIN);
        };
    });
    hook(manager, @selector(delegate), false, ^id(IMP original) {
        return ^id(id self) {
            id delegate = ((id (*)(id, SEL))original)(self, @selector(delegate));
            return [delegate isKindOfClass:SwiptermFileManagerDelegate.class] ? [delegate target] : delegate;
        };
    });
    // The host has a trash only for the documents of its applications.
    hook(manager, @selector(trashItemAtURL:resultingItemURL:error:), false, ^id(IMP original) {
        return ^BOOL(NSFileManager *self, NSURL *url, void *result, void *error) {
            NSString *target = url.isFileURL ? move_to_trash(url.path.stringByStandardizingPath) : nil;
            if (target == nil) {
                if (error != nullptr) {
                    *(void **)error = autoreleased(trash_error(url, url.isFileURL ? errno : EINVAL));
                }
                return NO;
            }
            if (result != nullptr) {
                *(void **)result = autoreleased([NSURL fileURLWithPath:target]);
            }
            return YES;
        };
    });
    // The destination is the text stored in the link, even for absolute paths.
    hook(manager, @selector(createSymbolicLinkAtURL:withDestinationURL:error:), false, ^id(IMP original) {
        return ^BOOL(NSFileManager *self, NSURL *link, NSURL *target, NSError **error) {
            if (!link.isFileURL || !target.isFileURL) {
                return ((BOOL (*)(id, SEL, NSURL *, NSURL *, NSError **))original)(
                    self, @selector(createSymbolicLinkAtURL:withDestinationURL:error:), link, target, error);
            }
            return [self createSymbolicLinkAtPath:link.path withDestinationPath:target.path error:error];
        };
    });
    hook(manager, @selector(getRelationship:ofDirectory:inDomain:toItemAtURL:error:), false, ^id(IMP original) {
        return ^BOOL(NSFileManager *self, NSURLRelationship *relationship, NSSearchPathDirectory directory,
                     NSSearchPathDomainMask domain, NSURL *item, NSError **error) {
            NSURL *base = [self URLForDirectory:directory inDomain:domain appropriateForURL:nil create:NO error:error];
            return base && [self getRelationship:relationship ofDirectoryAtURL:base toItemAtURL:item error:error];
        };
    });

    // The permissions of the host file are not those of the file, and a file the guest can execute may live on a host
    // volume that disallows execution.
    const struct {
        SEL selector;
        int mode;
    } tests[] = {
        {@selector(isReadableFileAtPath:), R_OK},
        {@selector(isWritableFileAtPath:), W_OK},
        {@selector(isExecutableFileAtPath:), X_OK},
    };

    for (size_t index = 0; index < sizeof(tests) / sizeof(*tests); ++index) {
        int mode = tests[index].mode;
        hook(manager, tests[index].selector, false, ^id(IMP original) {
            return ^BOOL(id self, NSString *path) {
                return path.length > 0 && access(path.fileSystemRepresentation, mode) == 0;
            };
        });
    }
    hook(manager, @selector(isDeletableFileAtPath:), false, ^id(IMP original) {
        return ^BOOL(id self, NSString *path) {
            struct stat info;
            if (path.length == 0 || lstat(path.fileSystemRepresentation, &info) != 0) {
                return NO;
            }
            NSString *parent = path.stringByDeletingLastPathComponent;
            return access(parent.length != 0 ? parent.fileSystemRepresentation : ".", W_OK) == 0;
        };
    });
    hook(manager, @selector(currentDirectoryPath), false, ^id(IMP original) {
        return ^NSString *(id self) {
            char path[PATH_MAX];
            return getcwd(path, sizeof(path)) == nullptr ? nil : @(path);
        };
    });
    hook(manager, @selector(changeCurrentDirectoryPath:), false, ^id(IMP original) {
        return ^BOOL(id self, NSString *path) { return chdir(path.fileSystemRepresentation) == 0; };
    });
    hook(manager, @selector(URLsForDirectory:inDomains:), false, ^id(IMP original) {
        return ^NSArray *(id self, NSSearchPathDirectory directory, NSSearchPathDomainMask domains) {
            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            for (NSString *path in guest_search_paths(directory, domains, YES)) {
                [urls addObject:[NSURL fileURLWithPath:path isDirectory:YES]];
            }
            return urls;
        };
    });
    hook(manager, @selector(URLForDirectory:inDomain:appropriateForURL:create:error:), false, ^id(IMP original) {
        typedef NSURL *(*method)(id, SEL, NSSearchPathDirectory, NSSearchPathDomainMask, NSURL *, BOOL, NSError **);
        return ^NSURL *(id self, NSSearchPathDirectory directory, NSSearchPathDomainMask domain, NSURL *near,
                        BOOL create, NSError **error) {
            if (directory == NSItemReplacementDirectory) {
                NSURL *target = resource_url(near, true);
                if (near != nil && target == nil) {
                    path_error(error);
                    return nil;
                }
                NSURL *result =
                    ((method)original)(self, @selector(URLForDirectory:inDomain:appropriateForURL:create:error:),
                                       directory, domain, target, create, error);
                if (result == nil && error) {
                    *error = guest_file_error(*error);
                }
                return guest_url(result);
            }
            NSString *path = guest_search_paths(directory, domain, YES).firstObject;
            if (path == nil) {
                if (error != nullptr) {
                    *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
                }
                return nil;
            }
            NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
            if (create && ![self createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:error]) {
                return nil;
            }
            return url;
        };
    });
    hook(manager, @selector(temporaryDirectory), false, ^id(IMP original) {
        return ^NSURL *(id self) { return [NSURL fileURLWithPath:guest_temporary_directory() isDirectory:YES]; };
    });
}

// MARK: - URLs

static NSURL *working_directory(void) {
    char path[PATH_MAX];
    return getcwd(path, sizeof(path)) != nullptr ? [NSURL fileURLWithPath:@(path) isDirectory:YES] : nil;
}

static bool directory_at(NSString *path) {
    struct stat info;
    return [path hasSuffix:@"/"] ||
           (path.length && stat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode));
}

static BOOL directory_hint(NSString *path, NSURL *base) {
    if (base != nil && !path.isAbsolutePath) {
        return directory_at([NSURL fileURLWithPath:path isDirectory:NO relativeToURL:base].path);
    }
    return directory_at(path);
}

static void urls_file_init(Class url) {
    SEL create = @selector(fileURLWithPath:isDirectory:relativeToURL:);
    SEL initialize = @selector(initFileURLWithPath:isDirectory:relativeToURL:);
    typedef NSURL *(*factory)(id, SEL, NSString *, BOOL, NSURL *);
    typedef void *(*initializer)(void *, SEL, NSString *, BOOL, NSURL *);
    factory make = (factory)class_getMethodImplementation(object_getClass(url), create);
    initializer init = (initializer)class_getMethodImplementation(url, initialize);
    hook(url, @selector(URLByAppendingPathComponent:), false, ^id(IMP original) {
        return ^NSURL *(NSURL *self, NSString *part) {
            if (!self.isFileURL) {
                return ((NSURL * (*)(id, SEL, NSString *)) original)(self, @selector(URLByAppendingPathComponent:),
                                                                     part);
            }
            NSURL *child = [self URLByAppendingPathComponent:part isDirectory:NO];
            return directory_at(child.path) ? [self URLByAppendingPathComponent:part isDirectory:YES] : child;
        };
    });

    hook(url, @selector(fileURLWithPathComponents:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSArray<NSString *> *components) {
            if (components.count == 0) {
                return ((NSURL * (*)(id, SEL, NSArray *)) original)(self, @selector(fileURLWithPathComponents:),
                                                                    components);
            }
            return [self fileURLWithPath:[NSString pathWithComponents:components]];
        };
    });
    hook(url, @selector(fileURLWithPath:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path) {
            return make(self, create, path, directory_hint(path, nil), path.isAbsolutePath ? nil : working_directory());
        };
    });
    hook(url, @selector(fileURLWithPath:isDirectory:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path, BOOL directory) {
            return make(self, create, path, directory, path.isAbsolutePath ? nil : working_directory());
        };
    });
    hook(url, @selector(fileURLWithPath:relativeToURL:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path, NSURL *base) {
            return make(self, create, path, directory_hint(path, base),
                        base || path.isAbsolutePath ? base : working_directory());
        };
    });
    hook(url, create, true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path, BOOL directory, NSURL *base) {
            return make(self, create, path, directory, base || path.isAbsolutePath ? base : working_directory());
        };
    });
    hook(url, @selector(initFileURLWithPath:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *path) {
            return init(self, initialize, path, directory_hint(path, nil),
                        path.isAbsolutePath ? nil : working_directory());
        };
    });
    hook(url, @selector(initFileURLWithPath:isDirectory:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *path, BOOL directory) {
            return init(self, initialize, path, directory, path.isAbsolutePath ? nil : working_directory());
        };
    });
    hook(url, @selector(initFileURLWithPath:relativeToURL:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *path, NSURL *base) {
            return init(self, initialize, path, directory_hint(path, base),
                        base || path.isAbsolutePath ? base : working_directory());
        };
    });
    hook(url, initialize, false, ^id(IMP original) {
        return ^void *(void *self, NSString *path, BOOL directory, NSURL *base) {
            return init(self, initialize, path, directory, base || path.isAbsolutePath ? base : working_directory());
        };
    });
    hook(url, @selector(fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), true, ^id(IMP original) {
        return ^NSURL *(id self, const char *path, BOOL directory, NSURL *base) {
            return ((NSURL * (*)(id, SEL, const char *, BOOL, NSURL *))
                        original)(self, @selector(fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), path,
                                  directory, base || !path || path[0] == '/' ? base : working_directory());
        };
    });
    hook(url, @selector(initFileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), false, ^id(IMP original) {
        return ^void *(void *self, const char *path, BOOL directory, NSURL *base) {
            return ((void *(*)(void *, SEL, const char *, BOOL, NSURL *))original)(
                self, @selector(initFileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), path, directory,
                base || !path || path[0] == '/' ? base : working_directory());
        };
    });
}

static id guest_resource_value(NSURL *url, NSString *key, id value) {
    if ([value isKindOfClass:NSURL.class]) {
        if ([key isEqual:NSURLVolumeURLKey] && url.isFileURL) {
            struct statfs volume;
            if (statfs(url.path.fileSystemRepresentation, &volume) == 0) {
                return [NSURL fileURLWithPath:@(volume.f_mntonname) isDirectory:YES];
            }
        }
        return guest_url(value);
    }
    if ([key isEqual:NSURLTypeIdentifierKey] && url.isFileURL &&
        ([value isEqual:@"public.folder"] || [value isEqual:@"public.directory"] ||
         [value isEqual:@"com.apple.package"])) {
        NSString *path = url.path.stringByStandardizingPath;
        struct statfs volume;
        if (statfs(path.fileSystemRepresentation, &volume) == 0 && [path isEqual:@(volume.f_mntonname)]) {
            return @"public.volume";
        }
        NSDictionary *types = objc_getAssociatedObject(NSURL.class, SWIPTERM_PACKAGE_TYPES);
        return types[url.pathExtension.lowercaseString] ?: value;
    }
    if ([key isEqual:NSURLVolumeIsReadOnlyKey]) {
        CFTypeRef guest = nullptr;
        return CFURLCopyResourcePropertyForKey((__bridge CFURLRef)url, (__bridge CFStringRef)key, &guest, nullptr)
                   ? CFBridgingRelease(guest)
                   : value;
    }
    return guest_result(value);
}

static void bookmarks_init(Class url) {
    SEL create = @selector(bookmarkDataWithOptions:includingResourceValuesForKeys:relativeToURL:error:);
    hook(url, create, false, ^id(IMP original) {
        return ^NSData *(NSURL *self, NSURLBookmarkCreationOptions options, NSArray *keys, NSURL *base, void *error) {
            NSURL *resource = resource_url(self, false);
            NSURL *reference = resource_url(base, true);
            if (!resource || (base && !reference)) {
                path_error(error);
                return nil;
            }
            NSData *data = ((NSData * (*)(id, SEL, NSUInteger, NSArray *, NSURL *, void *))
                                original)(resource, create, options, keys, reference, error);
            if (!data) {
                guest_error(error);
            }
            return data;
        };
    });
    SEL start = @selector(startAccessingSecurityScopedResource);
    SEL resolve = @selector(URLByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:);
    SEL initialize = @selector(initByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:);
    for (NSUInteger i = 0; i < 2; ++i) {
        SEL selector = i == 0 ? resolve : initialize;
        hook(url, selector, i == 0, ^id(IMP original) {
            return ^void *(void *self, NSData *data, NSURLBookmarkResolutionOptions options, NSURL *base, BOOL *stale,
                           void *error) {
                NSURL *reference = resource_url(base, true);
                if (base && !reference) {
                    if (selector == initialize) {
                        CFRelease(self);
                    }
                    path_error(error);
                    return nullptr;
                }
                void *value = ((void *(*)(void *, SEL, NSData *, NSUInteger, NSURL *, BOOL *, void *))original)(
                    self, selector, data, options, reference, stale, error);
                if (!value) {
                    guest_error(error);
                    return nullptr;
                }
                NSURL *host = selector == initialize ? (__bridge_transfer NSURL *)value : (__bridge NSURL *)value;
                NSURL *guest = guest_url(host);
                if (guest != host && (options & NSURLBookmarkResolutionWithSecurityScope)) {
                    objc_setAssociatedObject(guest, start, host, OBJC_ASSOCIATION_RETAIN);
                }
                return selector == initialize ? (__bridge_retained void *)guest : autoreleased(guest);
            };
        });
    }
    hook(url, @selector(resourceValuesForKeys:fromBookmarkData:), true, ^id(IMP original) {
        return ^NSDictionary *(id self, NSArray *keys, NSData *data) {
            return guest_result(((NSDictionary * (*)(id, SEL, NSArray *, NSData *))
                                     original)(self, @selector(resourceValuesForKeys:fromBookmarkData:), keys, data));
        };
    });
    hook(url, @selector(URLByResolvingAliasFileAtURL:options:error:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSURL *source, NSURLBookmarkResolutionOptions options, void *error) {
            NSURL *resource = resource_url(source, false);
            if (!resource) {
                path_error(error);
                return nil;
            }
            NSURL *resolved = ((NSURL * (*)(id, SEL, NSURL *, NSUInteger, void *)) original)(
                self, @selector(URLByResolvingAliasFileAtURL:options:error:), resource, options, error);
            if (!resolved) {
                guest_error(error);
            }
            return guest_url(resolved);
        };
    });
    hook(url, start, false, ^id(IMP original) {
        return ^BOOL(NSURL *self) {
            NSURL *resource = objc_getAssociatedObject(self, start) ?: resource_url(self, true);
            BOOL ok = resource && ((BOOL (*)(id, SEL))original)(resource, start);
            if (ok && resource != self) {
                objc_setAssociatedObject(self, start, resource, OBJC_ASSOCIATION_RETAIN);
            }
            return ok;
        };
    });
    hook(url, @selector(stopAccessingSecurityScopedResource), false, ^id(IMP original) {
        return ^(NSURL *self) {
            NSURL *resource = objc_getAssociatedObject(self, start) ?: resource_url(self, true);
            if (resource) {
                ((void (*)(id, SEL))original)(resource, @selector(stopAccessingSecurityScopedResource));
            }
        };
    });
}

static void urls_init(void) {
    Class url = NSURL.class;
    urls_file_init(url);
    bookmarks_init(url);
    hook(url, @selector(fileReferenceURL), false, ^id(IMP original) {
        return ^NSURL *(NSURL *self) {
            if (!self.isFileURL || self.isFileReferenceURL) {
                return ((NSURL * (*)(id, SEL)) original)(self, @selector(fileReferenceURL));
            }
            return CFBridgingRelease(CFURLCreateFileReferenceURL(nullptr, (__bridge CFURLRef)self, nullptr));
        };
    });
    hook(url, @selector(filePathURL), false, ^id(IMP original) {
        return ^NSURL *(NSURL *self) {
            if (!self.isFileReferenceURL) {
                return ((NSURL * (*)(id, SEL)) original)(self, @selector(filePathURL));
            }
            return CFBridgingRelease(CFURLCreateFilePathURL(nullptr, (__bridge CFURLRef)self, nullptr));
        };
    });
    for (NSString *name in
         @[ @"checkResourceIsReachableAndReturnError:", @"checkPromisedItemIsReachableAndReturnError:" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(url, selector, false, ^id(IMP original) {
            return ^BOOL(NSURL *self, void *error) {
                NSURL *resource = resource_url(self, false);
                if (!resource) {
                    path_error(error);
                    return NO;
                }
                BOOL ok = ((BOOL (*)(id, SEL, void *))original)(resource, selector, error);
                if (!ok) {
                    guest_error(error);
                }
                return ok;
            };
        });
    }
    hook(url, @selector(setResourceValues:error:), false, ^id(IMP original) {
        return ^BOOL(NSURL *self, NSDictionary *values, void *error) {
            NSURL *resource = resource_url(self, false);
            if (!resource) {
                path_error(error);
                return NO;
            }
            BOOL ok = ((BOOL (*)(id, SEL, NSDictionary *, void *))original)(
                resource, @selector(setResourceValues:error:), values, error);
            if (!ok) {
                guest_error(error);
            }
            return ok;
        };
    });
    hook(url, @selector(URLByResolvingSymlinksInPath), false, ^id(IMP original) {
        return ^NSURL *(NSURL *self) {
            if (!self.isFileURL) {
                return ((NSURL * (*)(id, SEL)) original)(self, @selector(URLByResolvingSymlinksInPath));
            }
            char resolved[PATH_MAX];
            if (realpath(self.path.fileSystemRepresentation, resolved) == nullptr) {
                return self;
            }
            return [NSURL fileURLWithPath:@(resolved)];
        };
    });
    for (NSString *name in @[ @"getResourceValue:forKey:error:", @"getPromisedItemResourceValue:forKey:error:" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(url, selector, false, ^id(IMP original) {
            return ^BOOL(NSURL *self, void *value, NSString *key, void *error) {
                NSURL *resource = resource_url(self, false);
                if (resource == nil) {
                    path_error(error);
                    return NO;
                }
                if ([key isEqualToString:@"NSURLQuarantinePropertiesKey"]) {
                    CFTypeRef copied = nullptr;
                    CFErrorRef cf_error = nullptr;
                    Boolean ok = CFURLCopyResourcePropertyForKey((__bridge CFURLRef)self, (__bridge CFStringRef)key,
                                                                 &copied, error == nullptr ? nullptr : &cf_error);
                    if (ok && value != nullptr) {
                        *(void **)value = autoreleased(CFBridgingRelease(copied));
                    } else if (copied != nullptr) {
                        CFRelease(copied);
                    }
                    if (!ok && error != nullptr) {
                        *(void **)error = autoreleased(CFBridgingRelease(cf_error));
                    } else if (cf_error != nullptr) {
                        CFRelease(cf_error);
                    }
                    return ok;
                }
                BOOL ok = ((BOOL (*)(NSURL *, SEL, void *, NSString *, void *))original)(resource, selector, value, key,
                                                                                         error);
                if (ok && value != nullptr) {
                    id host = (__bridge id) * (void **)value;
                    id guest = guest_resource_value(self, key, host);
                    if (guest != host) {
                        *(void **)value = autoreleased(guest);
                    }
                }
                if (!ok) {
                    guest_error(error);
                }
                return ok;
            };
        });
    }
    hook(url, @selector(setResourceValue:forKey:error:), false, ^id(IMP original) {
        return ^BOOL(NSURL *self, id value, NSString *key, void *error) {
            NSURL *resource = resource_url(self, false);
            if (resource == nil) {
                path_error(error);
                return NO;
            }
            if ([key isEqualToString:@"NSURLQuarantinePropertiesKey"]) {
                CFErrorRef cf_error = nullptr;
                Boolean ok = CFURLSetResourcePropertyForKey((__bridge CFURLRef)self, (__bridge CFStringRef)key,
                                                            value == nil ? kCFNull : (__bridge CFTypeRef)value,
                                                            error == nullptr ? nullptr : &cf_error);
                if (!ok && error != nullptr) {
                    *(void **)error = autoreleased(CFBridgingRelease(cf_error));
                } else if (cf_error != nullptr) {
                    CFRelease(cf_error);
                }
                return ok;
            }
            BOOL ok = ((BOOL (*)(NSURL *, SEL, id, NSString *, void *))original)(
                resource, @selector(setResourceValue:forKey:error:), value, key, error);
            if (!ok) {
                guest_error(error);
            }
            return ok;
        };
    });
    for (NSString *name in @[ @"resourceValuesForKeys:error:", @"promisedItemResourceValuesForKeys:error:" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(url, selector, false, ^id(IMP original) {
            return ^NSDictionary *(NSURL *self, NSArray *keys, void *error) {
                NSURL *resource = resource_url(self, false);
                if (resource == nil) {
                    path_error(error);
                    return nil;
                }
                NSDictionary *values =
                    ((NSDictionary * (*)(NSURL *, SEL, NSArray *, void *)) original)(resource, selector, keys, error);
                if (values == nil) {
                    guest_error(error);
                    return nil;
                }
                NSMutableDictionary *result = nil;
                for (NSString *key in values) {
                    id host = values[key];
                    id guest = guest_resource_value(self, key, host);
                    if (guest != host) {
                        result = result ?: [values mutableCopy];
                        result[key] = guest;
                    }
                }
                if ([keys containsObject:@"NSURLQuarantinePropertiesKey"]) {
                    CFTypeRef copied = nullptr;
                    if (CFURLCopyResourcePropertyForKey((__bridge CFURLRef)self, CFSTR("NSURLQuarantinePropertiesKey"),
                                                        &copied, nullptr) &&
                        copied != nullptr) {
                        result = result ?: [values mutableCopy];
                        result[@"NSURLQuarantinePropertiesKey"] = CFBridgingRelease(copied);
                    }
                }
                return result ?: values;
            };
        });
    }
}

// MARK: - Init

void paths_init(void) {
    strings_init();
    table_init();
    streams_init();
    file_manager_init();
    urls_init();
    url_loading_init();
}
