#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach-o/utils.h>
#include <sys/file.h>
#include <unistd.h>
#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define LS_KEY(name, value) SWIPTERM_EXPORT const CFStringRef _kLS##name##Key = CFSTR(value)
LS_KEY(ASN, "LSASN");
LS_KEY(ApplicationBackgroundOnlyType, "BackgroundOnly");
LS_KEY(ApplicationForegroundType, "Foreground");
LS_KEY(ApplicationType, "ApplicationType");
LS_KEY(ApplicationUIElementType, "UIElement");
LS_KEY(AuditToken, "LSAuditToken");
LS_KEY(BundleIdentifierLowerCase, "BundleIdentifierLowerCase");
LS_KEY(BundlePath, "LSBundlePath");
LS_KEY(DataContainerPersonalityIcon, "icon");
LS_KEY(DisplayName, "LSDisplayName");
LS_KEY(ExecutablePath, "CFBundleExecutablePath");
LS_KEY(PID, "pid");
LS_KEY(PermittedFrontASNsArray, "LSPermittedFrontASNs");
LS_KEY(SessionAttributes, "LSSessionAttributes");

#define LS_OPTION(name) LS_KEY(OpenOption##name, "_kLSOpenOption" #name "Key")
LS_OPTION(Activate);
LS_OPTION(AddToRecents);
LS_OPTION(Architecture);
LS_OPTION(ArchitectureSubtype);
LS_OPTION(Arguments);
LS_OPTION(BackgroundLaunch);
LS_OPTION(EnvironmentVariables);
LS_OPTION(Hide);
LS_OPTION(IncludeCurrentEnvironmentValues);
LS_OPTION(LaunchStdErrPath);
LS_OPTION(LaunchStdInPath);
LS_OPTION(LaunchStdOutPath);
LS_OPTION(PreferRunningInstance);
LS_OPTION(StopProcess);
LS_OPTION(WaitForApplicationToCheckIn);

static NSString *const signatures = @"LSTrustedCodeSignatures";
static NSString *const registered = @"LSRegisteredApplications";
static NSString *const handlers = @"LSURLSchemeHandlers";
static NSString *const type_handlers = @"LSContentTypeHandlers";

static NSUserDefaults *preferences(void) {
    static NSUserDefaults *defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.LaunchServices"]; });
    return defaults;
}

static NSDictionary *info_for(NSString *path) {
    return [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
}

static NSArray *code_hashes(NSURL *url) {
    NSMutableOrderedSet *hashes = [NSMutableOrderedSet orderedSet];
    void (^collect)(uint64_t) = ^(uint64_t offset) {
        NSDictionary *attributes = offset
                                       ? @{(__bridge NSString *)kSecCodeAttributeUniversalFileOffset : @(offset)}
                                       : nil;
        SecStaticCodeRef code = nullptr;
        if (SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)url, 0, (__bridge CFDictionaryRef)attributes,
                                                     &code)) {
            return;
        }
        CFDictionaryRef result = nullptr;
        OSStatus status = SecCodeCopySigningInformation(code, 0, &result);
        CFRelease(code);
        if (status) {
            return;
        }
        NSDictionary *info = CFBridgingRelease(result);
        NSData *hash = info[(__bridge NSString *)kSecCodeInfoUnique];
        if (hash) {
            [hashes addObject:hash];
        }
    };
    if (@available(macOS 13, *)) {
        macho_for_each_slice(url.fileSystemRepresentation,
                             ^(const struct mach_header *, uint64_t offset, size_t, bool *) { collect(offset); });
    } else {
        collect(0);
    }
    return hashes.count ? hashes.array : nil;
}

OSStatus swipterm_register_application(NSURL *url, BOOL add, NSString *trustedExecutable) {
    NSString *path = url.path;
    if (!url.isFileURL || !path.length) {
        return paramErr;
    }
    NSArray *hashes = nil;
    if (trustedExecutable.length) {
        NSURL *binary =
            [[url URLByAppendingPathComponent:@"Contents/MacOS"] URLByAppendingPathComponent:trustedExecutable];
        hashes = code_hashes(binary);
    }
    int lock = open(NSHomeDirectory().fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (lock < 0) {
        return permErr;
    }
    if (flock(lock, LOCK_EX)) {
        close(lock);
        return permErr;
    }
    NSMutableOrderedSet *paths =
        [NSMutableOrderedSet orderedSetWithArray:[preferences() arrayForKey:registered] ?: @[]];
    NSMutableDictionary *trustedCodes =
        [[preferences() dictionaryForKey:signatures] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (add) {
        [paths addObject:path];
    } else {
        [paths removeObject:path];
    }
    trustedCodes[path] = hashes;
    NSDictionary *values = @{registered : paths.array, signatures : trustedCodes};
    CFPreferencesSetMultiple((__bridge CFDictionaryRef)values, nullptr, CFSTR("com.apple.LaunchServices"),
                             kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    BOOL saved = [[preferences() arrayForKey:registered] isEqual:paths.array] &&
                 [[preferences() dictionaryForKey:signatures] isEqual:trustedCodes];
    close(lock);
    return saved ? noErr : permErr;
}

SWIPTERM_EXPORT OSStatus _LSUnregisterURL(CFURLRef url) {
    return swipterm_register_application((__bridge NSURL *)url, NO, nil);
}

static void add_applications(NSMutableOrderedSet<NSString *> *paths, NSString *directory) {
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:nil]) {
        if ([name.pathExtension.lowercaseString isEqual:@"app"]) {
            [paths addObject:[directory stringByAppendingPathComponent:name]];
        }
    }
}

static NSArray<NSString *> *applications(void) {
    NSMutableOrderedSet<NSString *> *paths =
        [NSMutableOrderedSet orderedSetWithArray:[preferences() arrayForKey:registered] ?: @[]];
    add_applications(paths, @"/Applications");
    add_applications(paths, @"/System/Applications");
    add_applications(paths, [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]);
    // Every Xcode brings applications of its own, wherever it is installed.
    for (NSString *path in paths.array) {
        add_applications(paths, [path stringByAppendingPathComponent:@"Contents/Applications"]);
        add_applications(paths, [path stringByAppendingPathComponent:@"Contents/Developer/Applications"]);
    }
    return paths.array;
}

static NSArray<NSURL *> *matching(BOOL (^accept)(NSString *, NSDictionary *)) {
    NSMutableArray *results = [NSMutableArray array];
    for (NSString *path in applications()) {
        NSDictionary *info = info_for(path);
        if (info && accept(path, info)) {
            [results addObject:[NSURL fileURLWithPath:path isDirectory:YES]];
        }
    }
    return results;
}

static void no_app(CFErrorRef *error) {
    if (error) {
        *error = CFErrorCreate(nullptr, kCFErrorDomainOSStatus, kLSApplicationNotFoundErr, nullptr);
    }
}

SWIPTERM_EXPORT CFArrayRef LSCopyApplicationURLsForBundleIdentifier(CFStringRef identifier, CFErrorRef *error) {
    NSArray *urls = matching(^BOOL(NSString *path, NSDictionary *info) {
        (void)path;
        return [info[@"CFBundleIdentifier"] isEqual:(__bridge NSString *)identifier];
    });
    if (!urls.count) {
        no_app(error);
        return nullptr;
    }
    return (__bridge_retained CFArrayRef)urls;
}

static BOOL supports(NSDictionary *info, NSString *scheme, NSString *uti, NSString *extension, LSRolesMask roles) {
    for (NSDictionary *entry in info[@"CFBundleURLTypes"]) {
        for (NSString *candidate in entry[@"CFBundleURLSchemes"]) {
            if (scheme && [candidate caseInsensitiveCompare:scheme] == NSOrderedSame) {
                return YES;
            }
        }
    }
    if (scheme) {
        return NO;
    }
    for (NSDictionary *entry in info[@"CFBundleDocumentTypes"]) {
        NSString *role = entry[@"CFBundleTypeRole"];
        if ([role isEqual:@"Editor"] && !(roles & kLSRolesEditor)) {
            continue;
        }
        if ([role isEqual:@"Viewer"] && !(roles & kLSRolesViewer)) {
            continue;
        }
        for (NSString *candidate in entry[@"CFBundleTypeExtensions"]) {
            if (extension &&
                ([candidate isEqual:@"*"] || [candidate caseInsensitiveCompare:extension] == NSOrderedSame)) {
                return YES;
            }
        }
        for (NSString *candidate in entry[@"LSItemContentTypes"]) {
            if (uti && UTTypeConformsTo((__bridge CFStringRef)uti, (__bridge CFStringRef)candidate)) {
                return YES;
            }
        }
    }
    return NO;
}

// Whether it names the type itself, rather than one that the type conforms to.
static BOOL names_type(NSDictionary *info, NSString *uti) {
    for (NSDictionary *entry in info[@"CFBundleDocumentTypes"]) {
        if ([entry[@"LSItemContentTypes"] containsObject:uti]) {
            return YES;
        }
    }
    return NO;
}

static NSArray *identifiers(NSString *scheme, NSString *uti, LSRolesMask roles) {
    NSMutableOrderedSet *result = [NSMutableOrderedSet orderedSet];
    NSString *preferred = scheme ? [preferences() dictionaryForKey:handlers][scheme.lowercaseString]
                                 : [preferences() dictionaryForKey:type_handlers][uti.lowercaseString];
    if (preferred) {
        [result addObject:preferred];
    }
    NSMutableArray *general = [NSMutableArray array];
    for (NSString *path in applications()) {
        NSDictionary *info = info_for(path);
        if (info[@"CFBundleIdentifier"] && supports(info, scheme, uti, nil, roles)) {
            [uti && !names_type(info, uti) ? general : (id)result addObject:info[@"CFBundleIdentifier"]];
        }
    }
    [result addObjectsFromArray:general];
    return result.array;
}

SWIPTERM_EXPORT CFArrayRef LSCopyAllHandlersForURLScheme(CFStringRef scheme) {
    return (__bridge_retained CFArrayRef)identifiers((__bridge NSString *)scheme, nil, kLSRolesAll);
}

SWIPTERM_EXPORT CFStringRef LSCopyDefaultHandlerForURLScheme(CFStringRef scheme) {
    return (__bridge_retained CFStringRef)identifiers((__bridge NSString *)scheme, nil, kLSRolesAll).firstObject;
}

static OSStatus set_handler(NSString *map, CFStringRef key, CFStringRef identifier) {
    if (!key || !identifier) {
        return paramErr;
    }
    @synchronized(preferences()) {
        NSMutableDictionary *entries =
            [[preferences() dictionaryForKey:map] mutableCopy] ?: [NSMutableDictionary dictionary];
        entries[((__bridge NSString *)key).lowercaseString] = (__bridge NSString *)identifier;
        [preferences() setObject:entries forKey:map];
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus LSSetDefaultHandlerForURLScheme(CFStringRef scheme, CFStringRef identifier) {
    return set_handler(handlers, scheme, identifier);
}

SWIPTERM_EXPORT OSStatus LSSetDefaultRoleHandlerForContentType(CFStringRef type, LSRolesMask roles,
                                                               CFStringRef identifier) {
    (void)roles;
    return set_handler(type_handlers, type, identifier);
}

SWIPTERM_EXPORT CFArrayRef LSCopyAllRoleHandlersForContentType(CFStringRef type, LSRolesMask roles) {
    return (__bridge_retained CFArrayRef)identifiers(nil, (__bridge NSString *)type, roles);
}

SWIPTERM_EXPORT CFStringRef LSCopyDefaultRoleHandlerForContentType(CFStringRef type, LSRolesMask roles) {
    return (__bridge_retained CFStringRef)identifiers(nil, (__bridge NSString *)type, roles).firstObject;
}

SWIPTERM_EXPORT CFURLRef LSCopyDefaultApplicationURLForContentType(CFStringRef type, LSRolesMask roles,
                                                                   CFErrorRef *error) {
    NSArray *urls = nil;
    for (NSString *identifier in identifiers(nil, (__bridge NSString *)type, roles)) {
        urls = CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)identifier, nullptr));
        if (urls.count) {
            break;
        }
    }
    if (!urls.count) {
        no_app(error);
    }
    return (__bridge_retained CFURLRef)urls.firstObject;
}

SWIPTERM_EXPORT CFArrayRef LSCopyApplicationURLsForURL(CFURLRef ref, LSRolesMask roles) {
    NSURL *url = (__bridge NSURL *)ref;
    if (url.isFileURL && [url.pathExtension.lowercaseString isEqual:@"app"]) {
        return (__bridge_retained CFArrayRef) @[ url ];
    }
    NSString *scheme = url.isFileURL ? nil : url.scheme;
    NSString *uti = nil;
    if (url.isFileURL && url.pathExtension.length) {
        uti = CFBridgingRelease(UTTypeCreatePreferredIdentifierForTag(
            kUTTagClassFilenameExtension, (__bridge CFStringRef)url.pathExtension, nullptr));
    }
    NSString *preferred = scheme ? [preferences() dictionaryForKey:handlers][scheme.lowercaseString]
                                 : [preferences() dictionaryForKey:type_handlers][uti.lowercaseString];
    NSMutableArray *urls = [matching(^BOOL(NSString *path, NSDictionary *info) {
        (void)path;
        return supports(info, scheme, uti, url.pathExtension, roles);
    }) mutableCopy];
    for (NSURL *candidate in [urls copy]) {
        if ([info_for(candidate.path)[@"CFBundleIdentifier"] isEqual:preferred]) {
            [urls removeObject:candidate];
            [urls insertObject:candidate atIndex:0];
        }
    }
    return (__bridge_retained CFArrayRef)urls;
}

SWIPTERM_EXPORT CFURLRef LSCopyDefaultApplicationURLForURL(CFURLRef url, LSRolesMask roles, CFErrorRef *error) {
    NSArray *urls = CFBridgingRelease(LSCopyApplicationURLsForURL(url, roles));
    if (!urls.count) {
        no_app(error);
    }
    return (__bridge_retained CFURLRef)urls.firstObject;
}

SWIPTERM_EXPORT OSStatus LSFindApplicationForInfo(OSType creator, CFStringRef identifier, CFStringRef name, FSRef *ref,
                                                  CFURLRef *out) {
    NSArray *urls = matching(^BOOL(NSString *path, NSDictionary *info) {
        if (identifier && ![info[@"CFBundleIdentifier"] isEqual:(__bridge NSString *)identifier]) {
            return NO;
        }
        if (name && [path.lastPathComponent caseInsensitiveCompare:(__bridge NSString *)name] != NSOrderedSame) {
            return NO;
        }
        if (creator && UTGetOSTypeFromString((__bridge CFStringRef)info[@"CFBundleSignature"]) != creator) {
            return NO;
        }
        return YES;
    });
    NSURL *url = urls.firstObject;
    if (!url) {
        return kLSApplicationNotFoundErr;
    }
    if (out) {
        *out = (__bridge_retained CFURLRef)url;
    }
    return ref ? FSPathMakeRef((const UInt8 *)url.fileSystemRepresentation, ref, nullptr) : noErr;
}

SWIPTERM_EXPORT OSStatus LSCopyItemInfoForURL(CFURLRef ref, LSRequestedInfo request, LSItemInfoRecord *record) {
    NSURL *url = (__bridge NSURL *)ref;
    BOOL directory = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&directory]) {
        return fnfErr;
    }
    memset(record, 0, sizeof(*record));
    record->flags = directory ? kLSItemInfoIsContainer : kLSItemInfoIsPlainFile;
    if (directory && [url.pathExtension.lowercaseString isEqual:@"app"]) {
        record->flags |= kLSItemInfoIsApplication | kLSItemInfoIsPackage;
    }
    if (url.lastPathComponent.length && [url.lastPathComponent hasPrefix:@"."]) {
        record->flags |= kLSItemInfoIsInvisible;
    }
    if (request & kLSRequestExtension) {
        record->extension = (__bridge_retained CFStringRef)url.pathExtension;
    }
    return noErr;
}

static NSData *audit_token_of(pid_t pid) {
    mach_port_t task;
    if (task_name_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) {
        return nil;
    }
    audit_token_t token;
    mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
    kern_return_t result = task_info(task, TASK_AUDIT_TOKEN, (task_info_t)&token, &count);
    mach_port_deallocate(mach_task_self(), task);
    return result == KERN_SUCCESS ? [NSData dataWithBytes:&token length:sizeof(token)] : nil;
}

// Nil for a process that is not the executable of an application, as command line tools inside of one.
static NSDictionary *running_info(pid_t pid) {
    char executable[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, executable, sizeof(executable)) <= 0) {
        return nil;
    }
    NSString *path = @(executable);
    NSString *directory = path.stringByDeletingLastPathComponent;
    NSString *bundle = directory.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    if (![directory hasSuffix:@".app/Contents/MacOS"]) {
        return nil;
    }
    NSDictionary *properties = info_for(bundle);
    if (![properties[@"CFBundleExecutable"] isEqual:path.lastPathComponent]) {
        return nil;
    }
    NSMutableDictionary *info = [properties mutableCopy];
    NSString *name = properties[@"CFBundleDisplayName"]
                         ?: properties[@"CFBundleName"] ?: bundle.lastPathComponent.stringByDeletingPathExtension;
    CFStringRef type = [properties[@"LSBackgroundOnly"] boolValue] ? _kLSApplicationBackgroundOnlyTypeKey
                       : [properties[@"LSUIElement"] boolValue]    ? _kLSApplicationUIElementTypeKey
                                                                   : _kLSApplicationForegroundTypeKey;
    info[(__bridge NSString *)_kLSPIDKey] = @(pid);
    info[(__bridge NSString *)_kLSASNKey] = @(pid);
    info[(__bridge NSString *)_kLSAuditTokenKey] = audit_token_of(pid);
    info[(__bridge NSString *)_kLSBundlePathKey] = bundle;
    info[(__bridge NSString *)_kLSExecutablePathKey] = path;
    info[(__bridge NSString *)_kLSDisplayNameKey] = name;
    info[(__bridge NSString *)_kLSBundleIdentifierLowerCaseKey] = [properties[@"CFBundleIdentifier"] lowercaseString];
    info[(__bridge NSString *)_kLSApplicationTypeKey] = (__bridge NSString *)type;
    return info;
}

static NSArray *matching_processes(NSUInteger count, CFStringRef *keys, CFTypeRef *values) {
    pid_t pids[2048];
    int total = proc_listallpids(pids, sizeof(pids));
    NSMutableArray *results = [NSMutableArray array];
    for (int i = 0; i < total && i < 2048; ++i) {
        NSDictionary *info = running_info(pids[i]);
        if (!info) {
            continue;
        }
        BOOL matches = YES;
        for (NSUInteger j = 0; j < count; ++j) {
            id actual = info[(__bridge NSString *)keys[j]];
            if (![actual isEqual:(__bridge id)values[j]]) {
                matches = NO;
            }
        }
        if (matches) {
            [results addObject:info[(__bridge NSString *)_kLSASNKey]];
        }
    }
    return results;
}

SWIPTERM_EXPORT CFTypeID _LSASNGetTypeID(void) {
    return CFNumberGetTypeID();
}

SWIPTERM_EXPORT CFTypeRef _LSASNCreate(CFAllocatorRef allocator, uint32_t high, uint32_t low) {
    (void)allocator;
    return (__bridge_retained CFTypeRef) @(((uint64_t)high << 32) | low);
}

SWIPTERM_EXPORT CFTypeRef _LSASNCreateWithPid(CFAllocatorRef allocator, pid_t pid) {
    return _LSASNCreate(allocator, 0, pid);
}

SWIPTERM_EXPORT CFTypeRef _LSCopyLSASNForAuditToken(int session, audit_token_t token) {
    (void)session;
    // What audit_token_to_pid(3) takes from a token.
    pid_t pid = (pid_t)token.val[5];
    return running_info(pid) ? _LSASNCreateWithPid(nullptr, pid) : nullptr;
}

SWIPTERM_EXPORT void _LSASNExtractHighAndLowParts(CFTypeRef asn, uint32_t *high, uint32_t *low) {
    uint64_t value = [(__bridge NSNumber *)asn unsignedLongLongValue];
    if (high) {
        *high = (uint32_t)(value >> 32);
    }
    if (low) {
        *low = (uint32_t)value;
    }
}

SWIPTERM_EXPORT CFTypeRef _LSGetCurrentApplicationASN(void) {
    static NSNumber *current;
    @synchronized(preferences()) {
        if (current.intValue != getpid()) {
            current = running_info(getpid())[(__bridge NSString *)_kLSASNKey];
        }
        return (__bridge CFTypeRef)current;
    }
}

SWIPTERM_EXPORT CFArrayRef _LSCopyRunningApplicationArray(int session) {
    (void)session;
    return (__bridge_retained CFArrayRef)matching_processes(0, nullptr, nullptr);
}

SWIPTERM_EXPORT CFArrayRef _LSCopyMatchingApplicationsWithItems(int session, NSUInteger count, CFStringRef *keys,
                                                                CFTypeRef *values) {
    (void)session;
    return (__bridge_retained CFArrayRef)matching_processes(count, keys, values);
}

SWIPTERM_EXPORT CFDictionaryRef _LSCopyApplicationInformation(int session, CFTypeRef asn, CFArrayRef keys) {
    (void)session;
    NSDictionary *info = running_info([(__bridge NSNumber *)asn intValue]);
    if (!info || !keys) {
        return (__bridge_retained CFDictionaryRef)info;
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *key in (__bridge NSArray *)keys) {
        result[key] = info[key];
    }
    return (__bridge_retained CFDictionaryRef)result;
}

SWIPTERM_EXPORT CFTypeRef _LSCopyApplicationInformationItem(int session, CFTypeRef asn, CFStringRef key) {
    NSDictionary *info = CFBridgingRelease(_LSCopyApplicationInformation(session, asn, nullptr));
    return (__bridge_retained CFTypeRef)info[(__bridge NSString *)key];
}

static NSFileHandle *output_file(NSString *path) {
    int file = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
    return file < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:file closeOnDealloc:YES];
}

static pid_t open_urls(NSArray<NSURL *> *items, NSURL *application, NSDictionary *options, NSError **error) {
    if (!application) {
        application = CFBridgingRelease(
            LSCopyDefaultApplicationURLForURL((__bridge CFURLRef)items.firstObject, kLSRolesAll, nullptr));
    }
    NSString *name = info_for(application.path)[@"CFBundleExecutable"];
    if (!name.length) {
        if (error) {
            *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:kLSApplicationNotFoundErr userInfo:nil];
        }
        return -1;
    }
    NSTask *task = [NSTask new];
    task.executableURL =
        [application URLByAppendingPathComponent:[@"Contents/MacOS" stringByAppendingPathComponent:name]];
    NSMutableArray *args =
        [options[(__bridge NSString *)_kLSOpenOptionArgumentsKey] mutableCopy] ?: [NSMutableArray array];
    for (NSURL *url in items) {
        if (![url isEqual:application]) {
            [args addObject:url.isFileURL ? url.path : url.absoluteString];
        }
    }
    task.arguments = args;
    BOOL inherits = ![options[(__bridge NSString *)_kLSOpenOptionIncludeCurrentEnvironmentValuesKey] isEqual:@NO];
    NSMutableDictionary *environment =
        inherits ? [NSProcessInfo.processInfo.environment mutableCopy] : [NSMutableDictionary dictionary];
    [environment addEntriesFromDictionary:options[(__bridge NSString *)_kLSOpenOptionEnvironmentVariablesKey] ?: @{}];
    task.environment = environment;
    NSString *input = options[(__bridge NSString *)_kLSOpenOptionLaunchStdInPathKey];
    NSString *output = options[(__bridge NSString *)_kLSOpenOptionLaunchStdOutPathKey];
    NSString *errors = options[(__bridge NSString *)_kLSOpenOptionLaunchStdErrPathKey];
    if (input) {
        task.standardInput = [NSFileHandle fileHandleForReadingAtPath:input];
    }
    if (output) {
        task.standardOutput = output_file(output);
    }
    if (errors) {
        task.standardError = output_file(errors);
    }
    return [task launchAndReturnError:error] ? task.processIdentifier : -1;
}

SWIPTERM_EXPORT OSStatus LSOpenFromURLSpec(const LSLaunchURLSpec *spec, CFURLRef *out) {
    if (!spec) {
        return paramErr;
    }
    NSArray *items = (__bridge NSArray *)spec->itemURLs;
    NSURL *app = (__bridge NSURL *)spec->appURL;
    if (!app && items.count) {
        app = CFBridgingRelease(
            LSCopyDefaultApplicationURLForURL((__bridge CFURLRef)items.firstObject, kLSRolesAll, nullptr));
    }
    if (!app) {
        return kLSApplicationNotFoundErr;
    }
    NSError *error = nil;
    if (open_urls(items, app, nil, &error) < 0) {
        return error && error.code ? (OSStatus)error.code : kLSUnknownErr;
    }
    if (out) {
        *out = (__bridge_retained CFURLRef)app;
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus LSOpenCFURLRef(CFURLRef url, CFURLRef *out) {
    if (!url) {
        return paramErr;
    }
    NSArray *items = @[ (__bridge NSURL *)url ];
    LSLaunchURLSpec spec = {.itemURLs = (__bridge CFArrayRef)items};
    return LSOpenFromURLSpec(&spec, out);
}

SWIPTERM_EXPORT OSStatus LSOpenURLsWithRole(CFArrayRef urls, LSRolesMask roles, const AEKeyDesc *event,
                                            const LSApplicationParameters *params, ProcessSerialNumber *psns,
                                            CFIndex count) {
    (void)event;
    NSArray *items = (__bridge NSArray *)urls;
    NSURL *app = nil;
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    if (params) {
        if (params->application) {
            UInt8 name[PATH_MAX];
            OSStatus code = FSRefMakePath(params->application, name, sizeof(name));
            if (code) {
                return code;
            }
            app = [NSURL fileURLWithPath:@((const char *)name)];
        }
        options[(__bridge NSString *)_kLSOpenOptionArgumentsKey] = (__bridge NSArray *)params->argv;
        options[(__bridge NSString *)_kLSOpenOptionEnvironmentVariablesKey] =
            (__bridge NSDictionary *)params->environment;
    }
    if (!app && items.count) {
        app =
            CFBridgingRelease(LSCopyDefaultApplicationURLForURL((__bridge CFURLRef)items.firstObject, roles, nullptr));
    }
    NSError *error = nil;
    pid_t pid = open_urls(items, app, options, &error);
    if (pid < 0) {
        return error && error.code ? (OSStatus)error.code : kLSUnknownErr;
    }
    for (CFIndex i = 0; psns && i < count && i < (CFIndex)items.count; i++) {
        psns[i] = (ProcessSerialNumber){0, (UInt32)pid};
    }
    return noErr;
}

SWIPTERM_EXPORT void _LSOpenURLsWithCompletionHandler(CFArrayRef items, CFURLRef app, CFDictionaryRef options,
                                                      void (^completion)(CFTypeRef, Boolean, CFErrorRef)) {
    NSError *error = nil;
    pid_t pid = open_urls((__bridge NSArray *)items, (__bridge NSURL *)app, (__bridge NSDictionary *)options, &error);
    if (completion) {
        completion(pid > 0 ? (__bridge CFTypeRef) @(pid) : nullptr, false, (__bridge CFErrorRef)error);
    }
}

SWIPTERM_EXPORT const CFStringRef kUTTagClassOSType = CFSTR("com.apple.ostype");

SWIPTERM_EXPORT CFStringRef UTCreateStringForOSType(OSType type) {
    uint32_t value = CFSwapInt32HostToBig(type);
    return CFStringCreateWithBytes(nullptr, (const UInt8 *)&value, sizeof(value), kCFStringEncodingMacRoman, false);
}

SWIPTERM_EXPORT OSType UTGetOSTypeFromString(CFStringRef string) {
    uint32_t value;
    if (!string || CFStringGetLength(string) != 4 ||
        CFStringGetBytes(string, CFRangeMake(0, 4), kCFStringEncodingMacRoman, 0, false, (UInt8 *)&value, 4, nullptr) !=
            4) {
        return 0;
    }
    return CFSwapInt32BigToHost(value);
}
