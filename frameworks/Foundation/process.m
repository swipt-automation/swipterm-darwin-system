#import "foundation.h"

#include "bundle_path.h"
#include <crt_externs.h>
#import <objc/runtime.h>
#include <unistd.h>

extern NSOperatingSystemVersion _CFOperatingSystemVersionGetCurrent(void);
extern Boolean _CFOperatingSystemVersionIsAtLeastVersion(NSOperatingSystemVersion version);
extern CFStringRef CFCopySystemVersionString(void);

void process_init(void) {
    NSProcessInfo *process = NSProcessInfo.processInfo;
    process.processName = @(getprogname());
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    NSMutableArray<NSString *> *values = [NSMutableArray arrayWithCapacity:argc];
    for (int i = 0; i < argc; ++i) {
        [values addObject:@(argv[i]) ?: @""];
    }
    NSArray *arguments = [values copy];
    NSArray<Class> *classes =
        [NSOrderedSet orderedSetWithObjects:NSProcessInfo.class, object_getClass(process), nil].array;
    for (NSString *name in @[ @"disableAutomaticTermination:", @"enableAutomaticTermination:" ]) {
        NSInteger delta = [name isEqual:@"disableAutomaticTermination:"] ? 1 : -1;
        hook_cluster(classes, NSSelectorFromString(name), false, ^id(IMP original) {
            return ^(NSProcessInfo *self, NSString *reason) {
                @synchronized(self) {
                    NSString *key = @"automaticTerminationOptOutCounter";
                    NSInteger count = [[self valueForKey:key] integerValue] + delta;
                    [self setValue:@(count) forKey:key];
                }
            };
        });
    }
    hook_cluster(classes, @selector(arguments), false,
                 ^id(IMP original) { return ^NSArray *(id self) { return arguments; }; });
    hook_cluster(classes, @selector(environment), false, ^id(IMP original) {
        return ^NSDictionary *(id self) {
            // The runner undoes the changes of host libraries first.
            _NSGetEnviron();
            return ((NSDictionary * (*)(id, SEL)) original)(self, @selector(environment));
        };
    });
    hook_cluster(classes, @selector(hostName), false, ^id(IMP original) {
        return ^NSString *(id self) {
            char name[256];
            return gethostname(name, sizeof(name)) == 0 ? @(name) : @"";
        };
    });
    hook_cluster(classes, @selector(operatingSystemVersion), false, ^id(IMP original) {
        return ^NSOperatingSystemVersion(id self) { return _CFOperatingSystemVersionGetCurrent(); };
    });
    hook_cluster(classes, @selector(operatingSystemVersionString), false, ^id(IMP original) {
        return ^NSString *(id self) { return CFBridgingRelease(CFCopySystemVersionString()); };
    });
    hook_cluster(classes, @selector(isOperatingSystemAtLeastVersion:), false, ^id(IMP original) {
        return ^BOOL(id self, NSOperatingSystemVersion version) {
            return _CFOperatingSystemVersionIsAtLeastVersion(version);
        };
    });
    for (NSString *name in @[ @"isMacCatalystApp", @"isiOSAppOnMac" ]) {
        hook_cluster(classes, NSSelectorFromString(name), false,
                     ^id(IMP original) { return ^BOOL(id self) { return NO; }; });
    }
    hook_cluster(classes, NSSelectorFromString(@"userName"), false,
                 ^id(IMP original) { return ^NSString *(id self) { return guest_user_name(); }; });
    hook_cluster(classes, NSSelectorFromString(@"fullUserName"), false,
                 ^id(IMP original) { return ^NSString *(id self) { return guest_full_user_name(); }; });
}

// MARK: - Bundles

@interface NSBundle (SwiptermBundle)
- (CFBundleRef)_cfBundle;
@end

static IMP bundle_root_path, bundle_executable_path;

static NSURL *bundle_executable(NSBundle *bundle) {
    CFBundleRef ref = [bundle _cfBundle];
    return ref == nullptr ? nil : CFBridgingRelease(CFBundleCopyExecutableURL(ref));
}

static NSString *host_executable_of(NSBundle *bundle) {
    NSString *path = ((NSString * (*)(id, SEL)) bundle_executable_path)(bundle, @selector(executablePath));
    return path ?: host_path(bundle_executable(bundle).path, true);
}

static bool in_container(NSString *host) {
    char guest[PATH_MAX];
    const char *path = host.UTF8String;
    return path != nullptr && swipterm_path_to_guest(path, guest);
}

static NSBundle *main_bundle(void) {
    static dispatch_once_t once;
    static NSBundle *bundle;
    dispatch_once(&once, ^{
        NSURL *url = CFBridgingRelease(CFBundleCopyBundleURL(CFBundleGetMainBundle()));
        bundle = [NSBundle bundleWithURL:url];
    });
    return bundle;
}

static bool is_main_bundle(id bundle) {
    return bundle == main_bundle();
}

static bool visible_bundle(NSBundle *bundle) {
    NSString *root = ((NSString * (*)(id, SEL)) bundle_root_path)(bundle, @selector(bundlePath));
    if (is_main_bundle(bundle) || visible_bundle_root(root.UTF8String)) {
        return true;
    }
    NSString *executable = ((NSString * (*)(id, SEL)) bundle_executable_path)(bundle, @selector(executablePath));
    return mapped_bundle_executable(executable.UTF8String);
}

// NSBundle takes one initial snapshot for both lists. Subsequent lookups and explicit opens add entries to
// the host registry, including bundles whose executable has not yet loaded.
static void register_image_bundles(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t index = 0, count = _dyld_image_count(); index < count; ++index) {
            char path[PATH_MAX];
            if (image_bundle(index, path)) {
                [NSBundle bundleWithPath:@(path)];
            }
        }
    });
}

void bundles_init(void) {
    Class bundle = NSBundle.class;
    bundle_root_path = method_getImplementation(class_getInstanceMethod(bundle, @selector(bundlePath)));
    bundle_executable_path = method_getImplementation(class_getInstanceMethod(bundle, @selector(executablePath)));
    for (NSString *name in @[ @"allFrameworks", @"allBundles" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, true, ^id(IMP original) {
            return ^NSArray *(id self) {
                register_image_bundles();
                NSArray *bundles = ((NSArray * (*)(id, SEL)) original)(self, selector);
                NSMutableArray *result = [NSMutableArray arrayWithCapacity:bundles.count];
                for (NSBundle *candidate in bundles) {
                    if (visible_bundle(candidate)) {
                        [result addObject:candidate];
                    }
                }
                return result.copy;
            };
        });
    }
    hook(bundle, @selector(mainBundle), true,
         ^id(IMP original) { return ^NSBundle *(id self) { return main_bundle(); }; });
    hook(bundle, @selector(bundleWithIdentifier:), true, ^id(IMP original) {
        return ^NSBundle *(id self, NSString *identifier) {
            NSBundle *found =
                ((NSBundle * (*)(id, SEL, NSString *)) original)(self, @selector(bundleWithIdentifier:), identifier);
            if (found != nil) {
                return found;
            }
            CFBundleRef candidate = CFBundleGetBundleWithIdentifier((__bridge CFStringRef)identifier);
            if (candidate == nullptr) {
                return nil;
            }
            NSURL *url = CFBridgingRelease(CFBundleCopyBundleURL(candidate));
            return url == nil ? nil : [self bundleWithURL:url];
        };
    });
    hook(bundle, @selector(initWithURL:), false, ^id(IMP original) {
        return ^void *(void *self, NSURL *url) {
            if (!url.isFileURL) {
                return ((void *(*)(void *, SEL, NSURL *))original)(self, @selector(initWithURL:), url);
            }
            return (__bridge_retained void *)[(__bridge_transfer NSBundle *)self initWithPath:url.path];
        };
    });
    hook(bundle, @selector(pathForResource:ofType:inDirectory:), true, ^id(IMP original) {
        return ^NSString *(id self, NSString *name, NSString *type, NSString *directory) {
            NSString *host = host_path(directory, true);
            if (host == nil) {
                return nil;
            }
            NSString *result = ((NSString * (*)(id, SEL, NSString *, NSString *, NSString *))
                                    original)(self, @selector(pathForResource:ofType:inDirectory:), name, type, host);
            return guest_path(result);
        };
    });
    hook(bundle, @selector(pathsForResourcesOfType:inDirectory:), true, ^id(IMP original) {
        return ^NSArray *(id self, NSString *type, NSString *directory) {
            NSString *host = host_path(directory, true);
            if (host == nil) {
                return @[];
            }
            NSArray *result = ((NSArray * (*)(id, SEL, NSString *, NSString *))
                                   original)(self, @selector(pathsForResourcesOfType:inDirectory:), type, host);
            return guest_paths(result);
        };
    });
    for (NSString *name in @[
             @"bundlePath", @"resourcePath", @"privateFrameworksPath", @"sharedFrameworksPath", @"sharedSupportPath",
             @"builtInPlugInsPath", @"bundleURL", @"resourceURL", @"privateFrameworksURL", @"sharedFrameworksURL",
             @"sharedSupportURL", @"builtInPlugInsURL", @"appStoreReceiptURL", @"_infoPropertyListURL",
             @"_wrappedBundleURL", @"_wrapperContainerURL"
         ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^id(id self) { return guest_result(((id (*)(id, SEL))original)(self, selector)); };
        });
    }
    hook(bundle, @selector(description), false, ^id(IMP original) {
        return ^NSString *(id self) {
            NSString *description = ((NSString * (*)(id, SEL)) original)(self, @selector(description));
            NSString *root = ((NSString * (*)(id, SEL)) bundle_root_path)(self, @selector(bundlePath));
            NSString *guest = guest_path(root);
            return guest == root ? description
                                 : [description stringByReplacingOccurrencesOfString:root withString:guest];
        };
    });
    hook(bundle, @selector(executablePath), false, ^id(IMP original) {
        return ^NSString *(id self) {
            if (is_main_bundle(self)) {
                char path[PATH_MAX];
                uint32_t size = sizeof(path);
                return _NSGetExecutablePath(path, &size) == 0 ? @(path) : nil;
            }
            NSString *path = bundle_executable(self).path;
            return path ?: guest_path(((NSString * (*)(id, SEL)) original)(self, @selector(executablePath)));
        };
    });
    hook(bundle, @selector(executableURL), false, ^id(IMP original) {
        return ^NSURL *(id self) {
            if (is_main_bundle(self)) {
                return CFBridgingRelease(CFBundleCopyExecutableURL(CFBundleGetMainBundle()));
            }
            return bundle_executable(self)
                       ?: guest_url(((NSURL * (*)(id, SEL)) original)(self, @selector(executableURL)));
        };
    });
    for (NSString *name in @[ @"pathForAuxiliaryExecutable:", @"URLForAuxiliaryExecutable:" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^id(id self, NSString *executable) {
                return guest_result(((id (*)(id, SEL, NSString *))original)(self, selector, executable));
            };
        });
    }
    for (NSString *name in @[
             @"pathForResource:ofType:", @"pathsForResourcesOfType:inDirectory:", @"URLForResource:withExtension:",
             @"URLsForResourcesWithExtension:subdirectory:"
         ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^id(id self, id first, id second) {
                return guest_result(((id (*)(id, SEL, id, id))original)(self, selector, first, second));
            };
        });
    }
    for (NSString *name in @[
             @"pathForResource:ofType:inDirectory:", @"pathsForResourcesOfType:inDirectory:forLocalization:",
             @"pathsForResourcesOfType:inDirectory:forLanguage:", @"_pathsForResourcesOfType:inDirectory:forRegion:",
             @"URLForResource:withExtension:subdirectory:", @"URLsForResourcesWithExtension:subdirectory:localization:"
         ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^id(id self, id first, id second, id third) {
                return guest_result(((id (*)(id, SEL, id, id, id))original)(self, selector, first, second, third));
            };
        });
    }
    for (NSString *name in @[
             @"pathForResource:ofType:inDirectory:forLocalization:", @"pathForResource:ofType:inDirectory:forLanguage:",
             @"_pathForResource:ofType:inDirectory:forRegion:",
             @"URLForResource:withExtension:subdirectory:localization:"
         ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^id(id self, id resource, id type, id directory, id localization) {
                return guest_result(((id (*)(id, SEL, id, id, id, id))original)(self, selector, resource, type,
                                                                                directory, localization));
            };
        });
    }

    // The main bundle of a guest describes its executable.
    for (NSString *name in @[ @"infoDictionary", @"localizedInfoDictionary" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^NSDictionary *(id self) {
                return is_main_bundle(self)
                           ? (__bridge NSDictionary *)CFBundleGetInfoDictionary(CFBundleGetMainBundle())
                           : ((NSDictionary * (*)(id, SEL)) original)(self, selector);
            };
        });
    }
    hook(bundle, @selector(bundleIdentifier), false, ^id(IMP original) {
        return ^NSString *(id self) {
            return is_main_bundle(self) ? (__bridge NSString *)CFBundleGetIdentifier(CFBundleGetMainBundle())
                                        : ((NSString * (*)(id, SEL)) original)(self, @selector(bundleIdentifier));
        };
    });
    hook(bundle, @selector(objectForInfoDictionaryKey:), false, ^id(IMP original) {
        return ^id(id self, NSString *key) {
            return is_main_bundle(self)
                       ? (__bridge id)CFBundleGetValueForInfoDictionaryKey(CFBundleGetMainBundle(),
                                                                           (__bridge CFStringRef)key)
                       : ((id (*)(id, SEL, NSString *))original)(self, @selector(objectForInfoDictionaryKey:), key);
        };
    });

    for (NSString *name in @[ @"preflightAndReturnError:", @"loadAndReturnError:" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(bundle, selector, false, ^id(IMP original) {
            return ^BOOL(NSBundle *self, NSError **error) {
                if (selector == @selector(loadAndReturnError:) && in_container(host_executable_of(self))) {
                    CFErrorRef failure = nullptr;
                    BOOL loaded = CFBundleLoadExecutableAndReturnError([self _cfBundle], error ? &failure : nullptr);
                    if (error != nullptr) {
                        *error = guest_file_error(CFBridgingRelease(failure));
                    }
                    return loaded;
                }
                BOOL ok = ((BOOL (*)(id, SEL, NSError **))original)(self, selector, error);
                if (!ok && error != nullptr) {
                    *error = guest_file_error(*error);
                }
                return ok;
            };
        });
    }
    hook(bundle, @selector(load), false, ^id(IMP original) {
        return ^BOOL(id self) {
            if (!in_container(host_executable_of(self))) {
                return ((BOOL (*)(id, SEL))original)(self, @selector(load));
            }
            return CFBundleLoadExecutable([self _cfBundle]);
        };
    });
    hook(bundle, @selector(isLoaded), false, ^id(IMP original) {
        return ^BOOL(id self) {
            if (is_main_bundle(self)) {
                return YES;
            }
            if (!in_container(host_executable_of(self))) {
                return ((BOOL (*)(id, SEL))original)(self, @selector(isLoaded));
            }
            return CFBundleIsExecutableLoaded([self _cfBundle]);
        };
    });
    hook(bundle, @selector(principalClass), false, ^id(IMP original) {
        return ^Class(id self) {
            if (!in_container(host_executable_of(self))) {
                return ((Class (*)(id, SEL))original)(self, @selector(principalClass));
            }
            if (!CFBundleLoadExecutable([self _cfBundle])) {
                return Nil;
            }
            NSString *name = [self objectForInfoDictionaryKey:@"NSPrincipalClass"];
            return [name isKindOfClass:NSString.class] ? NSClassFromString(name) : Nil;
        };
    });
    hook(bundle, @selector(classNamed:), false, ^id(IMP original) {
        return ^Class(id self, NSString *name) {
            if (!in_container(host_executable_of(self))) {
                return ((Class (*)(id, SEL, NSString *))original)(self, @selector(classNamed:), name);
            }
            return CFBundleLoadExecutable([self _cfBundle]) ? NSClassFromString(name) : Nil;
        };
    });
}
