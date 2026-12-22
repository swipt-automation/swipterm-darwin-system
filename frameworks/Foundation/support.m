#import "foundation.h"

#import <objc/runtime.h>
#include <pwd.h>
#include <unistd.h>

// MARK: - Hooks

void hook(Class cls, SEL selector, bool class_method, hook_factory factory) {
    Class target = class_method ? object_getClass(cls) : cls;
    if (target == Nil) {
        return;
    }
    Method method = class_getInstanceMethod(target, selector);
    Class superclass = class_getSuperclass(target);
    if (method == nullptr || (superclass != Nil && class_getInstanceMethod(superclass, selector) == method)) {
        return;
    }
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(factory(original));
    swipterm_objc_route(target, selector, replacement);
}

void hook_cluster(NSArray<Class> *classes, SEL selector, bool class_method, hook_factory factory) {
    for (Class cls in classes) {
        hook(cls, selector, class_method, factory);
    }
}

NSArray<Class> *cluster_classes(Class cls, Class mutable_class) {
    NSMutableArray<Class> *classes = [NSMutableArray array];
    for (Class root in @[ cls, mutable_class ?: cls ]) {
        if (![classes containsObject:root]) {
            [classes addObject:root];
        }
        Class placeholder = object_getClass([root alloc]);
        if (placeholder != Nil && ![classes containsObject:placeholder]) {
            [classes addObject:placeholder];
        }
    }
    return classes;
}

void hook_alloc(Class cls, Class replacement) {
    Class meta = object_getClass(cls);
    SEL selector = @selector(allocWithZone:);
    IMP original = method_getImplementation(class_getInstanceMethod(meta, selector));
    IMP replaced = imp_implementationWithBlock(^void *(Class self, NSZone *zone) {
        return ((void *(*)(Class, SEL, NSZone *))original)(self == cls ? replacement : self, selector, zone);
    });
    swipterm_objc_route(meta, selector, replaced);
}

// MARK: - Paths

NSString *host_path(NSString *path, bool follow) {
    if (path.length == 0) {
        return path;
    }
    const char *guest = path.UTF8String;
    char host[PATH_MAX];
    const char *translated = host_cpath(guest, follow, host);
    if (translated == nullptr) {
        return nil;
    }
    return strcmp(translated, guest) == 0 ? path : @(translated);
}

NSString *guest_path(NSString *host) {
    if (![host hasPrefix:@"/"]) {
        return host;
    }
    char guest[PATH_MAX];
    swipterm_path_to_guest(host.UTF8String, guest);
    return strcmp(guest, host.UTF8String) == 0 ? host : @(guest);
}

NSArray *guest_paths(NSArray *hosts) {
    if (hosts.count == 0) {
        return hosts;
    }
    NSMutableArray *guests = [NSMutableArray arrayWithCapacity:hosts.count];
    for (id host in hosts) {
        [guests addObject:guest_path(host)];
    }
    return guests;
}

// MARK: - Users and directories

NSString *guest_home(void) {
    NSURL *url = CFBridgingRelease(CFCopyHomeDirectoryURLForUser(nullptr));
    return url.path;
}

NSString *guest_user_name(void) {
    struct passwd *entry = getpwuid(geteuid());
    if (entry != nullptr && entry->pw_name != nullptr && entry->pw_name[0] != '\0') {
        return @(entry->pw_name);
    }
    const char *name = getenv("LOGNAME") ?: getenv("USER");
    return name != nullptr ? @(name) : @"";
}

NSString *guest_full_user_name(void) {
    struct passwd *entry = getpwuid(geteuid());
    return entry != nullptr && entry->pw_gecos != nullptr && entry->pw_gecos[0] != '\0' ? @(entry->pw_gecos)
                                                                                        : guest_user_name();
}

NSString *guest_temporary_directory(void) {
    char path[PATH_MAX];
    if (confstr(_CS_DARWIN_USER_TEMP_DIR, path, sizeof(path)) != 0) {
        return @(path);
    }
    return @"/tmp/";
}

NSString *expand_tilde(NSString *path) {
    if (![path hasPrefix:@"~"]) {
        return path;
    }
    NSRange slash = [path rangeOfString:@"/"];
    NSUInteger end = slash.location == NSNotFound ? path.length : slash.location;
    NSString *user = [path substringWithRange:NSMakeRange(1, end - 1)];
    NSString *home = user.length == 0 ? guest_home() : NSHomeDirectoryForUser(user);
    return home != nil ? [home stringByAppendingString:[path substringFromIndex:end]] : path;
}

typedef struct {
    NSSearchPathDirectory directory;
    // Paths in the user, local, network and system domains, nullptr where the domain has none.
    const char *paths[4];
} search_path;

static const search_path search_paths[] = {
    {NSApplicationDirectory, {"~/Applications", "/Applications", "/Network/Applications", "/System/Applications"}},
    {NSDemoApplicationDirectory,
     {"~/Applications/Demos", "/Applications/Demos", "/Network/Applications/Demos", "/System/Applications/Demos"}},
    {NSDeveloperApplicationDirectory,
     {"~/Developer/Applications", "/Developer/Applications", "/Network/Developer/Applications",
      "/Developer/Applications"}},
    {NSAdminApplicationDirectory,
     {"~/Applications/Utilities", "/Applications/Utilities", "/Network/Applications/Utilities",
      "/System/Applications/Utilities"}},
    {NSLibraryDirectory, {"~/Library", "/Library", "/Network/Library", "/System/Library"}},
    {NSDeveloperDirectory, {"~/Developer", "/Developer", "/Network/Developer", "/Developer"}},
    {NSUserDirectory, {nullptr, "/Users", "/Network/Users", nullptr}},
    {NSDocumentationDirectory,
     {"~/Library/Documentation", "/Library/Documentation", "/Network/Library/Documentation",
      "/System/Library/Documentation"}},
    {NSDocumentDirectory, {"~/Documents", nullptr, nullptr, nullptr}},
    {NSCoreServiceDirectory, {nullptr, nullptr, nullptr, "/System/Library/CoreServices"}},
    {NSAutosavedInformationDirectory, {"~/Library/Autosave Information", nullptr, nullptr, nullptr}},
    {NSDesktopDirectory, {"~/Desktop", nullptr, nullptr, nullptr}},
    {NSCachesDirectory, {"~/Library/Caches", "/Library/Caches", nullptr, "/System/Library/Caches"}},
    {NSApplicationSupportDirectory,
     {"~/Library/Application Support", "/Library/Application Support", "/Network/Library/Application Support",
      nullptr}},
    {NSDownloadsDirectory, {"~/Downloads", nullptr, nullptr, nullptr}},
    {NSInputMethodsDirectory,
     {"~/Library/Input Methods", "/Library/Input Methods", "/Network/Library/Input Methods",
      "/System/Library/Input Methods"}},
    {NSMoviesDirectory, {"~/Movies", nullptr, nullptr, nullptr}},
    {NSMusicDirectory, {"~/Music", nullptr, nullptr, nullptr}},
    {NSPicturesDirectory, {"~/Pictures", nullptr, nullptr, nullptr}},
    {NSPrinterDescriptionDirectory, {nullptr, nullptr, nullptr, "/System/Library/Printers/PPDs"}},
    {NSSharedPublicDirectory, {"~/Public", nullptr, nullptr, nullptr}},
    {NSPreferencePanesDirectory,
     {"~/Library/PreferencePanes", "/Library/PreferencePanes", nullptr, "/System/Library/PreferencePanes"}},
    {NSTrashDirectory, {"~/.Trash", nullptr, nullptr, nullptr}},
};

static void search_paths_append(NSMutableArray<NSString *> *result, NSSearchPathDirectory directory, NSUInteger domains,
                                BOOL expand) {
    if (directory == NSApplicationScriptsDirectory && (domains & NSUserDomainMask)) {
        NSString *name = NSBundle.mainBundle.bundleIdentifier ?: NSProcessInfo.processInfo.processName;
        NSString *base = [guest_home() stringByAppendingPathComponent:@"Library/Application Scripts"];
        if (name.length && base) {
            [result addObject:[base stringByAppendingPathComponent:name]];
        }
        return;
    }
    NSString *home = nil;
    for (size_t index = 0; index < sizeof(search_paths) / sizeof(search_paths[0]); ++index) {
        if (search_paths[index].directory != directory) {
            continue;
        }
        for (int domain = 0; domain < 4; ++domain) {
            const char *path = search_paths[index].paths[domain];
            if ((domains & (1U << domain)) == 0 || path == nullptr) {
                continue;
            }
            NSString *string = @(path);
            if (path[0] == '~' && expand) {
                home = home ?: guest_home();
                if (home == nil) {
                    continue;
                }
                string = [home stringByAppendingString:[string substringFromIndex:1]];
            }
            if (![result containsObject:string]) {
                [result addObject:string];
            }
        }
    }
}

NSArray<NSString *> *guest_search_paths(NSUInteger directory, NSUInteger domains, BOOL expand) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    // macOS also accepts bit 16 for the user home outside the app sandbox. A guest has one home.
    // Aggregate searches visit each domain in turn, with a different order for bit 16 alone.
    const NSUInteger outside = 1U << 16;
    BOOL reverseUser = (domains & outside) && !(domains & NSUserDomainMask);
    if (domains & outside) {
        domains |= NSUserDomainMask;
    }
    if (directory != NSAllApplicationsDirectory && directory != NSAllLibrariesDirectory) {
        search_paths_append(result, directory, domains, expand);
        return result;
    }
    const NSSearchPathDirectory applications[] = {NSApplicationDirectory, NSAdminApplicationDirectory,
                                                  NSDeveloperApplicationDirectory, NSDemoApplicationDirectory};
    const NSSearchPathDirectory libraries[] = {NSLibraryDirectory, NSDeveloperDirectory};
    BOOL apps = directory == NSAllApplicationsDirectory;
    const NSSearchPathDirectory *entries = apps ? applications : libraries;
    NSUInteger count = apps ? 4 : 2;
    for (NSUInteger bit = NSUserDomainMask; bit <= NSSystemDomainMask; bit <<= 1) {
        if (!(domains & bit)) {
            continue;
        }
        for (NSUInteger i = 0; i < count; i++) {
            NSUInteger index = bit == NSUserDomainMask && reverseUser ? count - i - 1 : i;
            search_paths_append(result, entries[index], bit, expand);
        }
    }
    return result;
}

SWIPTERM_EXPORT NSString *NSHomeDirectory(void) {
    return guest_home();
}

SWIPTERM_EXPORT NSString *NSHomeDirectoryForUser(NSString *name) {
    NSURL *url = CFBridgingRelease(CFCopyHomeDirectoryURLForUser((__bridge CFStringRef)name));
    return url.path;
}

SWIPTERM_EXPORT NSString *NSTemporaryDirectory(void) {
    return guest_temporary_directory();
}

SWIPTERM_EXPORT NSString *NSUserName(void) {
    return guest_user_name();
}

SWIPTERM_EXPORT NSString *NSFullUserName(void) {
    return guest_full_user_name();
}

SWIPTERM_EXPORT NSString *NSOpenStepRootDirectory(void) {
    return @"/";
}

SWIPTERM_EXPORT NSArray<NSString *> *NSSearchPathForDirectoriesInDomains(NSSearchPathDirectory directory,
                                                                         NSSearchPathDomainMask domains, BOOL expand) {
    return guest_search_paths(directory, domains, expand);
}

// MARK: - Load

__attribute__((constructor)) static void foundation_init(void) {
    paths_init();
    process_init();
    bundles_init();
    defaults_init();
}
