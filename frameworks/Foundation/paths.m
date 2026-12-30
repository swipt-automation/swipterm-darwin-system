#import "foundation.h"
#include "url_append.h"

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

// Shows the guest path in an error a guest receives through `slot` (an NSError **).
static void guest_error(void *slot) {
    if (slot == nullptr) {
        return;
    }
    NSError *error = (__bridge NSError *)*(void **)slot;
    if (error == nil) {
        return;
    }
    NSMutableDictionary *info = nil;
    for (NSString *key in @[ NSFilePathErrorKey, @"NSSourceFilePathErrorKey", @"NSDestinationFilePath" ]) {
        NSString *path = error.userInfo[key];
        if (![path isKindOfClass:NSString.class]) {
            continue;
        }
        NSString *guest = guest_path(path);
        if (guest != path) {
            info = info ?: [error.userInfo mutableCopy];
            info[key] = guest;
        }
    }
    if (info != nil) {
        *(void **)slot = autoreleased([NSError errorWithDomain:error.domain code:error.code userInfo:info]);
    }
}

static NSString *(*physical_path)(NSURL *, SEL);
static void *(*init_file_url)(void *, SEL, NSString *, BOOL);
static NSURL *(*file_url)(id, SEL, NSString *, BOOL);

NSURL *url_for_host_path(NSString *host, BOOL directory) {
    return host == nil ? nil : file_url(NSURL.class, @selector(fileURLWithPath:isDirectory:), host, directory);
}

static void path_error(void *slot) {
    if (slot != nullptr) {
        *(void **)slot = autoreleased([NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
    }
}

static NSURL *resource_url(NSURL *url, bool follow) {
    if (!url.isFileURL) {
        return url;
    }
    NSString *source = url.path;
    NSString *host = host_path(source, follow);
    return source == host ? url : url_for_host_path(host, url.hasDirectoryPath);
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
                                    [value isEqualToString:physical_path(mapped, @selector(path))])) {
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

static id path_forwarder(IMP original, SEL selector, path_hook hook) {
    forward call = (forward)original;
    file_effect effect = selector_effect(&hook);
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
                NSString *path = [file isKindOfClass:NSURL.class] ? physical_path(file, @selector(path)) : file;
                creations[index] = swipterm_creation_begin(path.UTF8String);
            }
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
                                     [file isKindOfClass:NSURL.class] ? physical_path(file, @selector(path)) : file,
                                     OBJC_ASSOCIATION_COPY);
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

static void file_manager_init(void) {
    Class manager = NSFileManager.class;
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
    hook(NSFileWrapper.class, @selector(initSymbolicLinkWithDestinationURL:), false, ^id(IMP original) {
        return ^void *(void *self, NSURL *url) {
            // This URL supplies the link text, not a file for the host to open.
            if (url.isFileURL && !url.baseURL) {
                url = url_for_host_path(url.path, url.hasDirectoryPath);
            }
            return ((void *(*)(void *, SEL, NSURL *))original)(self, @selector(initSymbolicLinkWithDestinationURL:),
                                                               url);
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
                return ((method)original)(self, @selector(URLForDirectory:inDomain:appropriateForURL:create:error:),
                                          directory, domain, near, create, error);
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

// The guest path of a file URL, which holds a host path.
static NSString *url_guest_path(NSURL *url, IMP path) {
    NSString *host = ((NSString * (*)(id, SEL)) path)(url, @selector(path));
    return guest_path(host);
}

static NSString *url_string_with_path(NSURLComponents *components, NSString *path) {
    if ([components.path hasSuffix:@"/"] && ![path hasSuffix:@"/"]) {
        path = [path stringByAppendingString:@"/"];
    }
    components.path = path;
    return components.string;
}

// Paths relative to a base URL stay relative to it; others name files of the process.
static NSString *url_host_path(NSString *path, bool based) {
    if (already_forwarded(path)) {
        return path;
    }
    return based && ![path isAbsolutePath] ? path : (host_path(path, false) ?: path);
}

// NSURL infers the directory hint through a link, even if the destination
// is an absolute guest path that the host cannot follow.
static bool link_directory_hint(NSString *path, BOOL *directory) {
    const char *name = path.fileSystemRepresentation;
    struct stat info;
    if (name == nullptr || lstat(name, &info) != 0 || !S_ISLNK(info.st_mode)) {
        return false;
    }
    *directory = stat(name, &info) == 0 && S_ISDIR(info.st_mode);
    return true;
}

static NSURL *appended_url(NSURL *base, NSURL *result, bool check_directory) {
    if (!base.isFileURL || !result.isFileURL) {
        return result;
    }
    NSString *child = physical_path(result, @selector(path));
    char guest[PATH_MAX], mapped[PATH_MAX];
    if (!hidden_path(child.fileSystemRepresentation, guest) ||
        !appended_path(physical_path(base, @selector(path)).fileSystemRepresentation, child.fileSystemRepresentation,
                       guest, mapped)) {
        return result;
    }
    NSString *host = @(mapped);
    NSURLComponents *components = [NSURLComponents componentsWithURL:result resolvingAgainstBaseURL:YES];
    BOOL directory = result.hasDirectoryPath;
    if (check_directory) {
        // The overload without a hint checked the shadowed directory.
        struct stat info;
        directory = stat(guest, &info) == 0 && S_ISDIR(info.st_mode);
    }
    if (directory && ![host hasSuffix:@"/"]) {
        host = [host stringByAppendingString:@"/"];
    }
    components.path = host;
    return components.URL ?: result;
}

static void urls_file_init(Class url) {
    hook(url, @selector(URLByAppendingPathComponent:), false, ^id(IMP original) {
        return ^NSURL *(NSURL *self, NSString *part) {
            NSURL *child =
                ((NSURL * (*)(id, SEL, NSString *)) original)(self, @selector(URLByAppendingPathComponent:), part);
            return appended_url(self, child, true);
        };
    });
    hook(url, @selector(URLByAppendingPathComponent:isDirectory:), false, ^id(IMP original) {
        return ^NSURL *(NSURL *self, NSString *part, BOOL directory) {
            NSURL *child = ((NSURL * (*)(id, SEL, NSString *, BOOL))
                                original)(self, @selector(URLByAppendingPathComponent:isDirectory:), part, directory);
            return appended_url(self, child, false);
        };
    });
    hook(url, @selector(fileURLWithPath:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path) {
            NSString *host = url_host_path(path, false);
            BOOL directory;
            if (link_directory_hint(path, &directory)) {
                return file_url(self, @selector(fileURLWithPath:isDirectory:), host, directory);
            }
            return ((NSURL * (*)(id, SEL, NSString *)) original)(self, @selector(fileURLWithPath:), host);
        };
    });
    hook(url, @selector(fileURLWithPath:isDirectory:), true, ^id(IMP original) {
        file_url = (typeof(file_url))original;
        return ^NSURL *(id self, NSString *path, BOOL directory) {
            NSString *host = url_host_path(path, false);
            return ((NSURL * (*)(id, SEL, NSString *, BOOL)) original)(self, @selector(fileURLWithPath:isDirectory:),
                                                                       host, directory);
        };
    });
    hook(url, @selector(fileURLWithPath:relativeToURL:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path, NSURL *base) {
            NSString *host = url_host_path(path, base != nil);
            return ((NSURL * (*)(id, SEL, NSString *, NSURL *))
                        original)(self, @selector(fileURLWithPath:relativeToURL:), host, base);
        };
    });
    hook(url, @selector(fileURLWithPath:isDirectory:relativeToURL:), true, ^id(IMP original) {
        return ^NSURL *(id self, NSString *path, BOOL directory, NSURL *base) {
            NSString *host = url_host_path(path, base != nil);
            return ((NSURL * (*)(id, SEL, NSString *, BOOL, NSURL *))
                        original)(self, @selector(fileURLWithPath:isDirectory:relativeToURL:), host, directory, base);
        };
    });
    hook(url, @selector(fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), true, ^id(IMP original) {
        return ^NSURL *(id self, const char *path, BOOL directory, NSURL *base) {
            char host[PATH_MAX];
            const char *translated = path;
            if (path != nullptr && (base == nil || path[0] == '/')) {
                translated = host_cpath(path, false, host) ?: path;
            }
            return ((NSURL * (*)(id, SEL, const char *, BOOL, NSURL *))
                        original)(self, @selector(fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:),
                                  translated, directory, base);
        };
    });
    hook(url, @selector(initFileURLWithPath:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *path) {
            NSString *host = url_host_path(path, false);
            BOOL directory;
            if (link_directory_hint(path, &directory)) {
                return init_file_url(self, @selector(initFileURLWithPath:isDirectory:), host, directory);
            }
            return ((void *(*)(void *, SEL, NSString *))original)(self, @selector(initFileURLWithPath:), host);
        };
    });
    hook(url, @selector(initFileURLWithPath:isDirectory:), false, ^id(IMP original) {
        init_file_url = (typeof(init_file_url))original;
        return ^void *(void *self, NSString *path, BOOL directory) {
            NSString *host = url_host_path(path, false);
            return ((void *(*)(void *, SEL, NSString *, BOOL))original)(
                self, @selector(initFileURLWithPath:isDirectory:), host, directory);
        };
    });
    hook(url, @selector(initFileURLWithPath:relativeToURL:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *path, NSURL *base) {
            NSString *host = url_host_path(path, base != nil);
            return ((void *(*)(void *, SEL, NSString *, NSURL *))original)(
                self, @selector(initFileURLWithPath:relativeToURL:), host, base);
        };
    });
    hook(url, @selector(initFileURLWithPath:isDirectory:relativeToURL:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *path, BOOL directory, NSURL *base) {
            NSString *host = url_host_path(path, base != nil);
            return ((void *(*)(void *, SEL, NSString *, BOOL, NSURL *))original)(
                self, @selector(initFileURLWithPath:isDirectory:relativeToURL:), host, directory, base);
        };
    });
    hook(url, @selector(initFileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), false, ^id(IMP original) {
        return ^void *(void *self, const char *path, BOOL directory, NSURL *base) {
            char host[PATH_MAX];
            const char *translated = path;
            if (path != nullptr && (base == nil || path[0] == '/')) {
                translated = host_cpath(path, false, host) ?: path;
            }
            return ((void *(*)(void *, SEL, const char *, BOOL, NSURL *))original)(
                self, @selector(initFileURLWithFileSystemRepresentation:isDirectory:relativeToURL:), translated,
                directory, base);
        };
    });
    hook(url, @selector(initWithString:relativeToURL:), false, ^id(IMP original) {
        return ^void *(void *self, NSString *string, NSURL *base) {
            if ([string rangeOfString:@"file:" options:NSAnchoredSearch | NSCaseInsensitiveSearch].length) {
                NSURLComponents *components = [NSURLComponents componentsWithString:string];
                NSString *guest = components.path;
                NSString *host = host_path(guest, false);
                if (host != guest) {
                    if (host == nil) {
                        CFRelease(self);
                        return nullptr;
                    }
                    string = url_string_with_path(components, host);
                }
            }
            return ((void *(*)(void *, SEL, NSString *, NSURL *))original)(
                self, @selector(initWithString:relativeToURL:), string, base);
        };
    });
}

static id guest_resource_value(NSURL *url, NSString *key, id value) {
    if (([key isEqual:NSURLPathKey] || [key isEqual:NSURLCanonicalPathKey]) && [value isKindOfClass:NSString.class]) {
        return guest_path(value);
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
    return value;
}

static void urls_init(void) {
    Class url = NSURL.class;
    urls_file_init(url);
    IMP path = method_getImplementation(class_getInstanceMethod(url, @selector(path)));
    physical_path = (typeof(physical_path))path;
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
    hook(url, @selector(getResourceValue:forKey:error:), false, ^id(IMP original) {
        return ^BOOL(NSURL *self, void *value, NSString *key, void *error) {
            NSURL *resource = resource_url(self, false);
            if (resource == nil) {
                path_error(error);
                return NO;
            }
            if ([key isEqualToString:@"NSURLQuarantinePropertiesKey"]) {
                CFTypeRef copied = nullptr;
                CFErrorRef cf_error = nullptr;
                Boolean ok = CFURLCopyResourcePropertyForKey((__bridge CFURLRef)resource, (__bridge CFStringRef)key,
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
            BOOL ok = ((BOOL (*)(NSURL *, SEL, void *, NSString *, void *))original)(
                resource, @selector(getResourceValue:forKey:error:), value, key, error);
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
    hook(url, @selector(setResourceValue:forKey:error:), false, ^id(IMP original) {
        return ^BOOL(NSURL *self, id value, NSString *key, void *error) {
            NSURL *resource = resource_url(self, false);
            if (resource == nil) {
                path_error(error);
                return NO;
            }
            if ([key isEqualToString:@"NSURLQuarantinePropertiesKey"]) {
                CFErrorRef cf_error = nullptr;
                Boolean ok = CFURLSetResourcePropertyForKey((__bridge CFURLRef)resource, (__bridge CFStringRef)key,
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
    hook(url, @selector(resourceValuesForKeys:error:), false, ^id(IMP original) {
        return ^NSDictionary *(NSURL *self, NSArray *keys, void *error) {
            NSURL *resource = resource_url(self, false);
            if (resource == nil) {
                path_error(error);
                return nil;
            }
            NSDictionary *values = ((NSDictionary * (*)(NSURL *, SEL, NSArray *, void *))
                                        original)(resource, @selector(resourceValuesForKeys:error:), keys, error);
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
                if (CFURLCopyResourcePropertyForKey((__bridge CFURLRef)resource, CFSTR("NSURLQuarantinePropertiesKey"),
                                                    &copied, nullptr) &&
                    copied != nullptr) {
                    result = result ?: [values mutableCopy];
                    result[@"NSURLQuarantinePropertiesKey"] = CFBridgingRelease(copied);
                }
            }
            return result ?: values;
        };
    });
    hook(url, @selector(path), false, ^id(IMP original) {
        return ^NSString *(NSURL *self) {
            NSString *result = ((NSString * (*)(id, SEL)) original)(self, @selector(path));
            return self.isFileURL ? guest_path(result) : result;
        };
    });
    hook(url, @selector(relativePath), false, ^id(IMP original) {
        return ^NSString *(NSURL *self) {
            NSString *result = ((NSString * (*)(id, SEL)) original)(self, @selector(relativePath));
            return self.isFileURL ? guest_path(result) : result;
        };
    });
    hook(url, @selector(pathComponents), false, ^id(IMP original) {
        return ^NSArray *(NSURL *self) {
            if (!self.isFileURL || self.baseURL != nil) {
                return ((NSArray * (*)(id, SEL)) original)(self, @selector(pathComponents));
            }
            return url_guest_path(self, path).pathComponents;
        };
    });
    hook(url, @selector(lastPathComponent), false, ^id(IMP original) {
        return ^NSString *(NSURL *self) {
            if (!self.isFileURL) {
                return ((NSString * (*)(id, SEL)) original)(self, @selector(lastPathComponent));
            }
            return url_guest_path(self, path).lastPathComponent;
        };
    });
    for (NSString *name in @[ @"absoluteString", @"description" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(url, selector, false, ^id(IMP original) {
            return ^NSString *(NSURL *self) {
                NSString *result = ((NSString * (*)(id, SEL)) original)(self, selector);
                if (!self.isFileURL) {
                    return result;
                }
                NSString *host = ((NSString * (*)(id, SEL)) path)(self, @selector(path));
                NSString *guest = guest_path(host);
                if (guest == host) {
                    return result;
                }
                return url_string_with_path([NSURLComponents componentsWithURL:self resolvingAgainstBaseURL:YES],
                                            guest);
            };
        });
    }
    hook(url, @selector(fileSystemRepresentation), false, ^id(IMP original) {
        return ^const char *(NSURL *self) {
            const char *result = ((const char *(*)(id, SEL))original)(self, @selector(fileSystemRepresentation));
            if (result == nullptr || result[0] != '/') {
                return result;
            }
            char guest[PATH_MAX];
            swipterm_path_to_guest(result, guest);
            return strcmp(guest, result) == 0 ? result : @(guest).fileSystemRepresentation;
        };
    });
    hook(url, @selector(getFileSystemRepresentation:maxLength:), false, ^id(IMP original) {
        return ^BOOL(NSURL *self, char *buffer, NSUInteger length) {
            char host[PATH_MAX];
            if (!((BOOL (*)(id, SEL, char *, NSUInteger))original)(
                    self, @selector(getFileSystemRepresentation:maxLength:), host, sizeof(host))) {
                return NO;
            }
            char guest[PATH_MAX];
            if (host[0] == '/') {
                swipterm_path_to_guest(host, guest);
            } else {
                strlcpy(guest, host, sizeof(guest));
            }
            return strlcpy(buffer, guest, length) < length;
        };
    });
}

// MARK: - URL loading

static NSURL *default_cache_directory(void) {
    NSString *base = guest_search_paths(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *name = NSBundle.mainBundle.bundleIdentifier ?: @(getprogname());
    return url_for_host_path(host_path([base stringByAppendingPathComponent:name], true), YES);
}

// CFNetwork creates the shared cache itself, so a route limited to guest callers misses its initializer.
static void url_cache_init(void) {
    typedef void *(*initializer)(void *, SEL, NSUInteger, NSUInteger, id);
    Class cache = objc_lookUpClass("NSURLCache");
    SEL directory = @selector(initWithMemoryCapacity:diskCapacity:directoryURL:);
    initializer init_directory = (initializer)method_getImplementation(class_getInstanceMethod(cache, directory));
    SEL selectors[] = { directory, @selector(initWithMemoryCapacity:diskCapacity:diskPath:) };
    for (size_t i = 0; i < sizeof(selectors) / sizeof(*selectors); ++i) {
        SEL selector = selectors[i];
        Method method = class_getInstanceMethod(cache, selector);
        initializer original = (initializer)method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^void *(void *self, NSUInteger memory, NSUInteger disk, id path) {
            if (disk == 0 || path != nil) {
                return original(self, selector, memory, disk, path);
            }
            NSURL *url = default_cache_directory();
            return init_directory(self, directory, memory, url == nil ? 0 : disk, url);
        });
        method_setImplementation(method, replacement);
    }
}

@interface NSURLSessionConfiguration (SwiptermDownloads)
@property(nonatomic, copy) NSURL *_directoryForDownloadedFiles;
@end

static NSURLSessionConfiguration *download_configuration(NSURLSessionConfiguration *configuration, id delegate) {
    if (configuration.identifier != nil ||
        ![configuration respondsToSelector:@selector(_directoryForDownloadedFiles)] ||
        ![configuration respondsToSelector:@selector(set_directoryForDownloadedFiles:)] ||
        configuration._directoryForDownloadedFiles != nil ||
        [delegate respondsToSelector:sel_registerName("_URLSession:downloadTaskNeedsDownloadDirectory:")]) {
        return configuration;
    }
    // CFNetwork creates the file in the host namespace before handing its URL to the guest.
    NSString *host = host_path(guest_temporary_directory(), true);
    if (host == nil) {
        return configuration;
    }
    NSURLSessionConfiguration *copy = [configuration copy];
    copy._directoryForDownloadedFiles = url_for_host_path(host, YES);
    return copy;
}

static void downloads_init(void) {
    hook(NSURLSession.class, @selector(sessionWithConfiguration:), true, ^id(IMP original) {
        return ^NSURLSession *(id self, NSURLSessionConfiguration *configuration) {
            return ((NSURLSession * (*)(id, SEL, NSURLSessionConfiguration *)) original)(
                self, @selector(sessionWithConfiguration:), download_configuration(configuration, nil));
        };
    });
    hook(NSURLSession.class, @selector(sessionWithConfiguration:delegate:delegateQueue:), true, ^id(IMP original) {
        typedef NSURLSession *(*method)(id, SEL, NSURLSessionConfiguration *, id, NSOperationQueue *);
        return ^NSURLSession *(id self, NSURLSessionConfiguration *configuration, id delegate,
                               NSOperationQueue *queue) {
            return ((method)original)(self, @selector(sessionWithConfiguration:delegate:delegateQueue:),
                                      download_configuration(configuration, delegate), delegate, queue);
        };
    });
}

// MARK: - Init

void paths_init(void) {
    strings_init();
    table_init();
    streams_init();
    file_manager_init();
    urls_init();
    url_cache_init();
    downloads_init();
}
