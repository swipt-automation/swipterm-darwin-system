#import <CoreServices/CoreServices.h>
#import <DiskArbitration/DiskArbitration.h>
#include <dlfcn.h>
#include <sys/mount.h>
#include <sys/stat.h>
#import "appkit.h"
#import "storage.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@class UTType;

extern void _LSOpenURLsWithCompletionHandler(CFArrayRef, CFURLRef, CFDictionaryRef,
                                             void (^)(CFTypeRef, Boolean, CFErrorRef));
extern const CFStringRef _kLSOpenOptionArgumentsKey, _kLSOpenOptionEnvironmentVariablesKey;
extern void DARegisterIdleCallback(DASessionRef, void (*)(void *), void *);

extern NSString *const NSWorkspaceApplicationKey,
    *const NSWorkspaceWillLaunchApplicationNotification,
        *const NSWorkspaceDidLaunchApplicationNotification,
            *const NSWorkspaceDidTerminateApplicationNotification,
                *const NSWorkspaceVolumeURLKey,
                    *const NSWorkspaceVolumeLocalizedNameKey,
                        *const NSWorkspaceDidMountNotification,
                            *const NSWorkspaceDidUnmountNotification,
                                *const NSWorkspaceWillUnmountNotification,
                                    *const NSWorkspaceLaunchConfigurationArguments,
                                        *const NSWorkspaceLaunchConfigurationEnvironment,
                                            *const NSWorkspaceMoveOperation,
                                                *const NSWorkspaceCopyOperation,
                                                    *const NSWorkspaceLinkOperation,
                                                        *const NSWorkspaceDestroyOperation,
                                                            *const NSWorkspaceRecycleOperation,
                                                                *const NSWorkspaceDuplicateOperation;

SWIPTERM_EXPORT
@interface NSWorkspaceOpenConfiguration : NSObject <NSCopying>
@property BOOL promptsUserIfNeeded;
@property BOOL addsToRecentItems;
@property BOOL activates;
@property BOOL hides;
@property BOOL hidesOthers;
@property(getter=isForPrinting) BOOL forPrinting;
@property BOOL createsNewApplicationInstance;
@property BOOL allowsRunningApplicationSubstitution;
@property(copy) NSArray<NSString *> *arguments;
@property(copy) NSDictionary<NSString *, NSString *> *environment;
@property(strong) id appleEvent;
@property cpu_type_t architecture;
@property BOOL requiresUniversalLinks;
@end

@implementation NSWorkspaceOpenConfiguration

+ (instancetype)configuration {
    return [self new];
}

- (instancetype)init {
    if ((self = [super init])) {
        _promptsUserIfNeeded = YES;
        _addsToRecentItems = YES;
        _activates = YES;
        _allowsRunningApplicationSubstitution = YES;
        _arguments = @[];
        _environment = @{};
        _architecture = CPU_TYPE_ANY;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NSWorkspaceOpenConfiguration *copy = [[self.class allocWithZone:zone] init];
    copy.promptsUserIfNeeded = self.promptsUserIfNeeded;
    copy.addsToRecentItems = self.addsToRecentItems;
    copy.activates = self.activates;
    copy.hides = self.hides;
    copy.hidesOthers = self.hidesOthers;
    copy.forPrinting = self.forPrinting;
    copy.createsNewApplicationInstance = self.createsNewApplicationInstance;
    copy.allowsRunningApplicationSubstitution = self.allowsRunningApplicationSubstitution;
    copy.arguments = self.arguments;
    copy.environment = self.environment;
    copy.appleEvent = self.appleEvent;
    copy.architecture = self.architecture;
    copy.requiresUniversalLinks = self.requiresUniversalLinks;
    return copy;
}

@end

// MARK: - Notifications

// Follows the volumes from the first observer of their notifications on.
@interface SwiptermWorkspaceCenter : NSNotificationCenter
@end

@implementation SwiptermWorkspaceCenter {
    id _session;
    BOOL _knowsVolumes;
}

static void post_volume(void *context, DADiskRef disk, NSString *name) {
    SwiptermWorkspaceCenter *center = (__bridge SwiptermWorkspaceCenter *)context;
    NSDictionary *info = CFBridgingRelease(DADiskCopyDescription(disk));
    NSURL *url = info[(__bridge NSString *)kDADiskDescriptionVolumePathKey];
    if (!center->_knowsVolumes || !url) {
        return;
    }
    NSString *volume = info[(__bridge NSString *)kDADiskDescriptionVolumeNameKey] ?: url.lastPathComponent;
    [center postNotificationName:name
                          object:NSWorkspace.sharedWorkspace
                        userInfo:@{
                            NSWorkspaceVolumeURLKey : url,
                            NSWorkspaceVolumeLocalizedNameKey : volume,
                            @"NSDevicePath" : url.path,
                        }];
}

static void volume_appeared(DADiskRef disk, void *context) {
    post_volume(context, disk, NSWorkspaceDidMountNotification);
}

static void volume_disappeared(DADiskRef disk, void *context) {
    post_volume(context, disk, NSWorkspaceDidUnmountNotification);
}

// Disk Arbitration first tells of the volumes that are already there.
static void volumes_known(void *context) {
    ((__bridge SwiptermWorkspaceCenter *)context)->_knowsVolumes = YES;
}

- (void)watchVolumesForNotification:(NSString *)name {
    if (name && ![name isEqual:NSWorkspaceDidMountNotification] && ![name isEqual:NSWorkspaceDidUnmountNotification]) {
        return;
    }
    @synchronized(self) {
        if (_session) {
            return;
        }
        DASessionRef session = DASessionCreate(nullptr);
        _session = CFBridgingRelease(session);
        void *context = (__bridge void *)self;
        DARegisterDiskAppearedCallback(session, nullptr, volume_appeared, context);
        DARegisterDiskDisappearedCallback(session, nullptr, volume_disappeared, context);
        DARegisterIdleCallback(session, volumes_known, context);
        DASessionSetDispatchQueue(session, dispatch_get_main_queue());
    }
}

- (void)addObserver:(id)observer selector:(SEL)selector name:(NSString *)name object:(id)object {
    [super addObserver:observer selector:selector name:name object:object];
    [self watchVolumesForNotification:name];
}

- (id<NSObject>)addObserverForName:(NSString *)name
                            object:(id)object
                             queue:(NSOperationQueue *)queue
                        usingBlock:(void (^)(NSNotification *))block {
    id token = [super addObserverForName:name object:object queue:queue usingBlock:block];
    [self watchVolumesForNotification:name];
    return token;
}

@end

@implementation NSWorkspace

@synthesize notificationCenter = _notificationCenter;

+ (NSWorkspace *)sharedWorkspace {
    static NSWorkspace *workspace;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ workspace = [self new]; });
    return workspace;
}

- (instancetype)init {
    if ((self = [super init])) {
        _notificationCenter = [SwiptermWorkspaceCenter new];
    }
    return self;
}

static NSDictionary *legacy_info(NSRunningApplication *application) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"NSApplicationPath"] = application.bundleURL.path;
    info[@"NSApplicationName"] = application.localizedName;
    info[@"NSApplicationBundleIdentifier"] = application.bundleIdentifier;
    info[@"NSApplicationProcessIdentifier"] = @(application.processIdentifier);
    info[@"NSApplicationProcessSerialNumberHigh"] = @0;
    info[@"NSApplicationProcessSerialNumberLow"] = @(application.processIdentifier);
    return info;
}

- (void)post:(NSString *)name application:(NSRunningApplication *)application {
    NSMutableDictionary *info = [legacy_info(application) mutableCopy];
    info[NSWorkspaceApplicationKey] = application;
    dispatch_async(dispatch_get_main_queue(),
                   ^{ [self.notificationCenter postNotificationName:name object:self userInfo:info]; });
}

- (void)followApplication:(NSRunningApplication *)application {
    [self post:NSWorkspaceDidLaunchApplicationNotification application:application];
    dispatch_source_t source =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)application.processIdentifier, DISPATCH_PROC_EXIT,
                               dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
        [self post:NSWorkspaceDidTerminateApplicationNotification application:application];
        dispatch_source_cancel(source);
    });
    dispatch_activate(source);
}

// MARK: - Accessibility

static BOOL accessibility_setting(const char *name) {
    static void *ui;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ui = dlopen("@host/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY); });
    BOOL (*enabled)(void) = ui ? dlsym(ui, name) : nullptr;
    return enabled && enabled();
}

- (BOOL)accessibilityDisplayShouldDifferentiateWithoutColor {
    return accessibility_setting("UIAccessibilityShouldDifferentiateWithoutColor");
}

- (BOOL)accessibilityDisplayShouldIncreaseContrast {
    return accessibility_setting("UIAccessibilityDarkerSystemColorsEnabled");
}

- (BOOL)accessibilityDisplayShouldInvertColors {
    return accessibility_setting("UIAccessibilityIsInvertColorsEnabled");
}

- (BOOL)accessibilityDisplayShouldReduceMotion {
    return accessibility_setting("UIAccessibilityIsReduceMotionEnabled");
}

- (BOOL)accessibilityDisplayShouldReduceTransparency {
    return accessibility_setting("UIAccessibilityIsReduceTransparencyEnabled");
}

- (BOOL)isSwitchControlEnabled {
    return accessibility_setting("UIAccessibilityIsSwitchControlRunning");
}

- (BOOL)isVoiceOverEnabled {
    return accessibility_setting("UIAccessibilityIsVoiceOverRunning");
}

// MARK: - Finding applications

- (NSArray<NSURL *> *)URLsForApplicationsWithBundleIdentifier:(NSString *)identifier {
    return CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)identifier, nullptr))
               ?: @[];
}

- (NSURL *)URLForApplicationWithBundleIdentifier:(NSString *)identifier {
    return [self URLsForApplicationsWithBundleIdentifier:identifier].firstObject;
}

- (NSString *)absolutePathForAppBundleWithIdentifier:(NSString *)identifier {
    return [self URLForApplicationWithBundleIdentifier:identifier].path;
}

- (NSArray<NSURL *> *)URLsForApplicationsToOpenURL:(NSURL *)url {
    return CFBridgingRelease(LSCopyApplicationURLsForURL((__bridge CFURLRef)url, kLSRolesAll)) ?: @[];
}

- (NSURL *)URLForApplicationToOpenURL:(NSURL *)url {
    return CFBridgingRelease(LSCopyDefaultApplicationURLForURL((__bridge CFURLRef)url, kLSRolesAll, nullptr));
}

- (NSArray<NSURL *> *)URLsForApplicationsToOpenContentType:(UTType *)type {
    NSString *identifier = [(id)type identifier];
    NSMutableOrderedSet *urls = [NSMutableOrderedSet orderedSet];
    for (NSString *handler in CFBridgingRelease(
             LSCopyAllRoleHandlersForContentType((__bridge CFStringRef)identifier, kLSRolesAll))) {
        [urls addObjectsFromArray:[self URLsForApplicationsWithBundleIdentifier:handler]];
    }
    return urls.array;
}

- (NSURL *)URLForApplicationToOpenContentType:(UTType *)type {
    return CFBridgingRelease(
        LSCopyDefaultApplicationURLForContentType((__bridge CFStringRef)[(id)type identifier], kLSRolesAll, nullptr));
}

- (NSString *)fullPathForApplication:(NSString *)name {
    if (name.isAbsolutePath) {
        return [NSFileManager.defaultManager fileExistsAtPath:name] ? name : nil;
    }
    NSString *file =
        [name.pathExtension.lowercaseString isEqual:@"app"] ? name : [name stringByAppendingString:@".app"];
    CFURLRef url = nullptr;
    LSFindApplicationForInfo(kLSUnknownCreator, nullptr, (__bridge CFStringRef)file, nullptr, &url);
    return ((NSURL *)CFBridgingRelease(url)).path;
}

static void finish(OSStatus status, void (^completion)(NSError *)) {
    if (!completion) {
        return;
    }
    NSError *error = status ? [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil] : nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ completion(error); });
}

static NSString *identifier_of(NSURL *application) {
    return [NSBundle bundleWithURL:application].bundleIdentifier;
}

- (void)setDefaultApplicationAtURL:(NSURL *)application
              toOpenURLsWithScheme:(NSString *)scheme
                 completionHandler:(void (^)(NSError *))completion {
    finish(
        LSSetDefaultHandlerForURLScheme((__bridge CFStringRef)scheme, (__bridge CFStringRef)identifier_of(application)),
        completion);
}

static OSStatus set_type_handler(NSString *type, NSURL *application) {
    return LSSetDefaultRoleHandlerForContentType((__bridge CFStringRef)type, kLSRolesAll,
                                                 (__bridge CFStringRef)identifier_of(application));
}

- (void)setDefaultApplicationAtURL:(NSURL *)application
                 toOpenContentType:(UTType *)type
                 completionHandler:(void (^)(NSError *))completion {
    finish(set_type_handler([(id)type identifier], application), completion);
}

- (void)setDefaultApplicationAtURL:(NSURL *)application
      toOpenContentTypeOfFileAtURL:(NSURL *)url
                 completionHandler:(void (^)(NSError *))completion {
    finish(set_type_handler([self typeOfFile:url.path error:nil], application), completion);
}

// MARK: - Opening

static NSError *open_error(NSURL *url, NSError *reason) {
    BOOL missing = url.isFileURL && ![NSFileManager.defaultManager fileExistsAtPath:url.path];
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[NSURLErrorKey] = url;
    info[NSUnderlyingErrorKey] =
        missing ? [NSError errorWithDomain:NSOSStatusErrorDomain code:fnfErr userInfo:nil] : reason;
    return [NSError errorWithDomain:NSCocoaErrorDomain
                               code:missing ? NSFileReadNoSuchFileError : NSFileReadUnknownError
                           userInfo:info];
}

- (NSRunningApplication *)launch:(NSURL *)application
                            open:(NSArray<NSURL *> *)urls
                       arguments:(NSArray<NSString *> *)arguments
                     environment:(NSDictionary<NSString *, NSString *> *)environment
                     newInstance:(BOOL)separate
                           error:(NSError **)error {
    for (NSURL *url in application ? [urls arrayByAddingObject:application] : urls) {
        if (url.isFileURL && ![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
            if (error) {
                *error = open_error(url, nil);
            }
            return nil;
        }
    }
    NSURL *target = application ?: [self URLForApplicationToOpenURL:urls.firstObject];
    if (!target) {
        if (error) {
            NSError *reason = [NSError errorWithDomain:NSOSStatusErrorDomain
                                                  code:kLSApplicationNotFoundErr
                                              userInfo:nil];
            *error = open_error(urls.firstObject, reason);
        }
        return nil;
    }
    // Without Apple events, a running application can be brought back but not given anything to open.
    if (!separate && !urls.count) {
        for (NSRunningApplication *running in NSRunningApplication.runningApplications) {
            if ([running.bundleURL.path.stringByStandardizingPath isEqual:target.path.stringByStandardizingPath]) {
                return running;
            }
        }
    }
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    options[(__bridge NSString *)_kLSOpenOptionArgumentsKey] = arguments;
    options[(__bridge NSString *)_kLSOpenOptionEnvironmentVariablesKey] = environment;
    __block pid_t pid = -1;
    __block NSError *reason;
    _LSOpenURLsWithCompletionHandler((__bridge CFArrayRef)urls, (__bridge CFURLRef)target,
                                     (__bridge CFDictionaryRef)options, ^(CFTypeRef asn, Boolean, CFErrorRef failure) {
                                         if (asn) {
                                             pid = [(__bridge NSNumber *)asn intValue];
                                         } else {
                                             reason = (__bridge NSError *)failure;
                                         }
                                     });
    if (pid < 0) {
        if (error) {
            *error = open_error(target, reason);
        }
        return nil;
    }
    NSRunningApplication *opened = [[NSRunningApplication alloc] initWithProcessIdentifier:pid bundleURL:target];
    [self followApplication:opened];
    return opened;
}

- (void)launch:(NSURL *)application
             open:(NSArray<NSURL *> *)urls
    configuration:(NSWorkspaceOpenConfiguration *)configuration
       completion:(void (^)(NSRunningApplication *, NSError *))completion {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(
        &once, ^{ queue = dispatch_queue_create("com.apple.launchservices.open-queue", DISPATCH_QUEUE_CONCURRENT); });
    NSWorkspaceOpenConfiguration *settings = [configuration copy];
    dispatch_async(queue, ^{
        NSError *error = nil;
        NSRunningApplication *opened = [self launch:application
                                               open:urls
                                          arguments:settings.arguments
                                        environment:settings.environment
                                        newInstance:settings.createsNewApplicationInstance
                                              error:&error];
        if (completion) {
            completion(opened, error);
        }
    });
}

- (BOOL)openURL:(NSURL *)url {
    return url && [self launch:nil open:@[ url ] arguments:nil environment:nil newInstance:NO error:nil];
}

- (void)openURL:(NSURL *)url
        configuration:(NSWorkspaceOpenConfiguration *)configuration
    completionHandler:(void (^)(NSRunningApplication *, NSError *))completion {
    [self launch:nil open:@[ url ] configuration:configuration completion:completion];
}

- (void)openURLs:(NSArray<NSURL *> *)urls
    withApplicationAtURL:(NSURL *)application
           configuration:(NSWorkspaceOpenConfiguration *)configuration
       completionHandler:(void (^)(NSRunningApplication *, NSError *))completion {
    [self launch:application open:urls configuration:configuration completion:completion];
}

- (void)openApplicationAtURL:(NSURL *)application
               configuration:(NSWorkspaceOpenConfiguration *)configuration
           completionHandler:(void (^)(NSRunningApplication *, NSError *))completion {
    [self launch:application open:@[] configuration:configuration completion:completion];
}

enum { LaunchNewInstance = 0x00080000 };

- (NSRunningApplication *)openURLs:(NSArray<NSURL *> *)urls
              withApplicationAtURL:(NSURL *)application
                           options:(NSUInteger)options
                     configuration:(NSDictionary *)configuration
                             error:(NSError **)error {
    return [self launch:application
                   open:urls
              arguments:configuration[NSWorkspaceLaunchConfigurationArguments]
            environment:configuration[NSWorkspaceLaunchConfigurationEnvironment]
            newInstance:(options & LaunchNewInstance) != 0
                  error:error];
}

- (NSRunningApplication *)openURL:(NSURL *)url
                          options:(NSUInteger)options
                    configuration:(NSDictionary *)configuration
                            error:(NSError **)error {
    return [self openURLs:@[ url ] withApplicationAtURL:nil options:options configuration:configuration error:error];
}

- (NSRunningApplication *)launchApplicationAtURL:(NSURL *)url
                                         options:(NSUInteger)options
                                   configuration:(NSDictionary *)configuration
                                           error:(NSError **)error {
    return [self openURLs:@[] withApplicationAtURL:url options:options configuration:configuration error:error];
}

- (BOOL)openURLs:(NSArray<NSURL *> *)urls
           withAppBundleIdentifier:(NSString *)identifier
                           options:(NSUInteger)options
    additionalEventParamDescriptor:(id)descriptor
                 launchIdentifiers:(NSArray<NSNumber *> **)identifiers {
    NSURL *application = identifier ? [self URLForApplicationWithBundleIdentifier:identifier] : nil;
    if (identifier && !application) {
        return NO;
    }
    NSRunningApplication *opened = [self openURLs:urls ?: @[]
                             withApplicationAtURL:application
                                          options:options
                                    configuration:nil
                                            error:nil];
    if (opened && identifiers) {
        *identifiers = @[ @(opened.processIdentifier) ];
    }
    return opened != nil;
}

- (BOOL)launchAppWithBundleIdentifier:(NSString *)identifier
                              options:(NSUInteger)options
       additionalEventParamDescriptor:(id)descriptor
                     launchIdentifier:(NSNumber **)result {
    NSArray *identifiers = nil;
    BOOL opened = [self openURLs:@[]
               withAppBundleIdentifier:identifier
                               options:options
        additionalEventParamDescriptor:descriptor
                     launchIdentifiers:&identifiers];
    if (opened && result) {
        *result = identifiers.firstObject;
    }
    return opened;
}

- (BOOL)openFile:(NSString *)path withApplication:(NSString *)name {
    NSString *application = name ? [self fullPathForApplication:name] : nil;
    if (!path || (name && !application)) {
        return NO;
    }
    return [self launch:application ? [NSURL fileURLWithPath:application] : nil
                      open:@[ [NSURL fileURLWithPath:path] ]
                 arguments:nil
               environment:nil
               newInstance:NO
                     error:nil] != nil;
}

- (BOOL)openFile:(NSString *)path {
    return [self openFile:path withApplication:nil];
}

- (BOOL)openFile:(NSString *)path withApplication:(NSString *)name andDeactivate:(BOOL)deactivate {
    return [self openFile:path withApplication:name];
}

- (BOOL)launchApplication:(NSString *)name {
    NSString *path = [self fullPathForApplication:name];
    return path && [self launchApplicationAtURL:[NSURL fileURLWithPath:path] options:0 configuration:nil error:nil];
}

- (BOOL)launchApplication:(NSString *)name showIcon:(BOOL)icon autolaunch:(BOOL)autolaunch {
    return [self launchApplication:name];
}

// MARK: - Running applications

- (NSArray<NSRunningApplication *> *)runningApplications {
    return NSRunningApplication.runningApplications;
}

- (NSRunningApplication *)frontmostApplication {
    return nil;
}

- (NSRunningApplication *)menuBarOwningApplication {
    return nil;
}

- (NSDictionary *)activeApplication {
    return nil;
}

- (NSArray<NSDictionary *> *)launchedApplications {
    NSMutableArray *result = [NSMutableArray array];
    for (NSRunningApplication *application in NSRunningApplication.runningApplications) {
        [result addObject:legacy_info(application)];
    }
    return result;
}

- (void)hideOtherApplications {
}

- (NSInteger)extendPowerOffBy:(NSInteger)requested {
    return 0;
}

// MARK: - Files

// The container has no Finder that could show files.
- (BOOL)selectFile:(NSString *)path inFileViewerRootedAtPath:(NSString *)root {
    return NO;
}

- (void)activateFileViewerSelectingURLs:(NSArray<NSURL *> *)urls {
}

- (BOOL)showSearchResultsForQueryString:(NSString *)query {
    return NO;
}

- (NSArray<NSString *> *)fileLabels {
    return @[ @"None", @"Gray", @"Green", @"Purple", @"Blue", @"Yellow", @"Red", @"Orange" ];
}

- (void)noteFileSystemChanged {
}

- (void)noteFileSystemChanged:(NSString *)path {
}

- (BOOL)isFilePackageAtPath:(NSString *)path {
    NSNumber *package = nil;
    return [[NSURL fileURLWithPath:path] getResourceValue:&package forKey:NSURLIsPackageKey error:nil] &&
           package.boolValue;
}

- (BOOL)getInfoForFile:(NSString *)path application:(NSString **)application type:(NSString **)type {
    if (!path.isAbsolutePath) {
        if (application) {
            *application = nil;
        }
        if (type) {
            *type = nil;
        }
        return NO;
    }
    struct stat info;
    BOOL exists = lstat(path.fileSystemRepresentation, &info) == 0;
    BOOL opens = exists && (S_ISREG(info.st_mode) || S_ISDIR(info.st_mode) || S_ISLNK(info.st_mode));
    if (application) {
        *application = opens ? [self URLForApplicationToOpenURL:[NSURL fileURLWithPath:path]].path : nil;
    }
    if (type) {
        NSString *extension = opens && !S_ISLNK(info.st_mode) ? path.pathExtension : @"";
        // A file without an extension has the empty type code of HFS.
        *type = extension.length || !opens || S_ISDIR(info.st_mode) ? extension : @"''";
    }
    return opens;
}

- (NSString *)typeOfFile:(NSString *)path error:(NSError **)error {
    NSString *type = nil;
    return [[NSURL fileURLWithPath:path] getResourceValue:&type forKey:NSURLTypeIdentifierKey error:error] ? type : nil;
}

- (NSString *)localizedDescriptionForType:(NSString *)type {
    return CFBridgingRelease(UTTypeCopyDescription((__bridge CFStringRef)type));
}

- (NSString *)preferredFilenameExtensionForType:(NSString *)type {
    return CFBridgingRelease(UTTypeCopyPreferredTagWithClass((__bridge CFStringRef)type, kUTTagClassFilenameExtension));
}

- (BOOL)type:(NSString *)type conformsToType:(NSString *)other {
    return UTTypeConformsTo((__bridge CFStringRef)type, (__bridge CFStringRef)other);
}

- (BOOL)filenameExtension:(NSString *)extension isValidForType:(NSString *)type {
    for (NSString *candidate in CFBridgingRelease(UTTypeCreateAllIdentifiersForTag(
             kUTTagClassFilenameExtension, (__bridge CFStringRef)extension, nullptr))) {
        if ([self type:candidate conformsToType:type]) {
            return YES;
        }
    }
    return NO;
}

static NSImage *bundle_icon(NSString *path) {
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleIconFile"];
    if (!name.length) {
        return nil;
    }
    NSString *file = [bundle pathForResource:name.stringByDeletingPathExtension
                                      ofType:name.pathExtension.length ? name.pathExtension : @"icns"];
    return file ? [[NSImage alloc] initWithContentsOfFile:file] : nil;
}

static NSImage *icon(NSImage *image) {
    image = image ?: [NSImage new];
    image.size = CGSizeMake(32, 32);
    return image;
}

- (NSImage *)iconForFile:(NSString *)path {
    return icon(bundle_icon(path));
}

- (NSImage *)iconForFiles:(NSArray<NSString *> *)paths {
    return icon(paths.count == 1 ? bundle_icon(paths.firstObject) : nil);
}

- (NSImage *)iconForContentType:(UTType *)type {
    return icon(nil);
}

- (NSImage *)iconForFileType:(NSString *)type {
    return icon(nil);
}

static NSString *item_name(NSURL *url, NSUInteger copy) {
    NSString *extension = url.pathExtension;
    NSString *name = [url.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@" copy"];
    if (copy > 1) {
        name = [name stringByAppendingFormat:@" %lu", (unsigned long)copy];
    }
    return extension.length ? [name stringByAppendingPathExtension:extension] : name;
}

static NSURL *duplicate(NSURL *url, NSError **error) {
    NSURL *folder = url.URLByDeletingLastPathComponent;
    for (NSUInteger copy = 1;; ++copy) {
        NSURL *target = [folder URLByAppendingPathComponent:item_name(url, copy)];
        struct stat info;
        if (lstat(target.fileSystemRepresentation, &info) == 0) {
            continue;
        }
        return [NSFileManager.defaultManager copyItemAtURL:url toURL:target error:error] ? target : nil;
    }
}

static NSURL *recycle(NSURL *url, NSError **error) {
    NSURL *target = nil;
    return [NSFileManager.defaultManager trashItemAtURL:url resultingItemURL:&target error:error] ? target : nil;
}

static void change_files(NSArray<NSURL *> *urls, NSURL *(*change)(NSURL *, NSError **),
                         void (^completion)(NSDictionary *, NSError *)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSMutableDictionary<NSURL *, NSURL *> *changed = [NSMutableDictionary dictionary];
        NSError *failure = nil;
        for (NSURL *url in urls) {
            NSError *error = nil;
            NSURL *target = change(url, &error);
            if (target) {
                changed[url] = target;
            } else {
                failure = failure ?: error;
            }
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(changed, failure); });
        }
    });
}

- (void)recycleURLs:(NSArray<NSURL *> *)urls completionHandler:(void (^)(NSDictionary *, NSError *))completion {
    change_files(urls, recycle, completion);
}

- (void)duplicateURLs:(NSArray<NSURL *> *)urls completionHandler:(void (^)(NSDictionary *, NSError *))completion {
    change_files(urls, duplicate, completion);
}

- (BOOL)performFileOperation:(NSString *)operation
                      source:(NSString *)source
                 destination:(NSString *)destination
                       files:(NSArray<NSString *> *)files
                         tag:(NSInteger *)tag {
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL success = YES;
    for (NSString *file in files) {
        NSString *path = [source stringByAppendingPathComponent:file];
        NSString *target = [destination stringByAppendingPathComponent:file];
        if ([operation isEqual:NSWorkspaceMoveOperation]) {
            success = [manager moveItemAtPath:path toPath:target error:nil] && success;
        } else if ([operation isEqual:NSWorkspaceCopyOperation]) {
            success = [manager copyItemAtPath:path toPath:target error:nil] && success;
        } else if ([operation isEqual:NSWorkspaceLinkOperation]) {
            success = [manager linkItemAtPath:path toPath:target error:nil] && success;
        } else if ([operation isEqual:NSWorkspaceDestroyOperation]) {
            success = [manager removeItemAtPath:path error:nil] && success;
        } else if ([operation isEqual:NSWorkspaceRecycleOperation]) {
            success = recycle([NSURL fileURLWithPath:path], nil) && success;
        } else if ([operation isEqual:NSWorkspaceDuplicateOperation]) {
            success = duplicate([NSURL fileURLWithPath:path], nil) && success;
        } else {
            success = NO;
        }
    }
    if (tag) {
        *tag = success ? 0 : -1;
    }
    return success;
}

// MARK: - Volumes

- (BOOL)getFileSystemInfoForPath:(NSString *)path
                     isRemovable:(BOOL *)removable
                      isWritable:(BOOL *)writable
                   isUnmountable:(BOOL *)unmountable
                     description:(NSString **)description
                            type:(NSString **)type {
    struct statfs info;
    BOOL found = path.length && statfs(path.fileSystemRepresentation, &info) == 0;
    NSString *kind = found ? @(info.f_fstypename) : nil;
    if (removable) {
        *removable = NO;
    }
    if (writable) {
        *writable = found && !(info.f_flags & MNT_RDONLY);
    }
    if (unmountable) {
        NSString *device = found ? [NSString stringWithFormat:@"disk%u", (unsigned)info.f_fsid.val[0]] : nil;
        *unmountable = device && storage_image(device, nil, nil);
    }
    if (description) {
        *description = kind;
    }
    if (type) {
        *type = kind;
    }
    return found;
}

typedef struct {
    dispatch_semaphore_t done;
    DAReturn status;
} DiskRequest;

static void disk_finished(DADiskRef disk, DADissenterRef dissenter, void *context) {
    DiskRequest *request = context;
    request->status = dissenter ? DADissenterGetStatus(dissenter) : kDAReturnSuccess;
    dispatch_semaphore_signal(request->done);
}

- (BOOL)unmountAndEjectDeviceAtURL:(NSURL *)url error:(NSError **)error {
    id session = CFBridgingRelease(DASessionCreate(nullptr));
    DASessionSetDispatchQueue((__bridge DASessionRef)session, dispatch_queue_create("eject", DISPATCH_QUEUE_SERIAL));
    id disk =
        CFBridgingRelease(DADiskCreateFromVolumePath(nullptr, (__bridge DASessionRef)session, (__bridge CFURLRef)url));
    DiskRequest request = {.done = dispatch_semaphore_create(0), .status = kDAReturnNotFound};
    if (disk) {
        [self.notificationCenter postNotificationName:NSWorkspaceWillUnmountNotification
                                               object:self
                                             userInfo:@{
                                                 NSWorkspaceVolumeURLKey : url,
                                                 NSWorkspaceVolumeLocalizedNameKey : url.lastPathComponent,
                                                 @"NSDevicePath" : url.path,
                                             }];
        DADiskUnmount((__bridge DADiskRef)disk, kDADiskUnmountOptionDefault, disk_finished, &request);
        dispatch_semaphore_wait(request.done, DISPATCH_TIME_FOREVER);
    }
    if (request.status == kDAReturnSuccess) {
        DADiskEject((__bridge DADiskRef)disk, kDADiskEjectOptionDefault, disk_finished, &request);
        dispatch_semaphore_wait(request.done, DISPATCH_TIME_FOREVER);
    }
    if (request.status != kDAReturnSuccess && error) {
        OSStatus code = request.status == kDAReturnBusy ? fBsyErr : ioErr;
        *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:code userInfo:nil];
    }
    return request.status == kDAReturnSuccess;
}

- (BOOL)unmountAndEjectDeviceAtPath:(NSString *)path {
    return [self unmountAndEjectDeviceAtURL:[NSURL fileURLWithPath:path isDirectory:YES] error:nil];
}

- (NSArray<NSString *> *)mountedLocalVolumePaths {
    NSArray<NSURL *> *urls = [NSFileManager.defaultManager
        mountedVolumeURLsIncludingResourceValuesForKeys:nil
                                                options:NSVolumeEnumerationSkipHiddenVolumes];
    return [urls valueForKey:@"path"];
}

- (NSArray<NSString *> *)mountedRemovableMedia {
    return @[];
}

@end
