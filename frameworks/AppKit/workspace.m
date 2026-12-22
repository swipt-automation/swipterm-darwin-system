#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <signal.h>
#include "swipterm.h"

extern void _LSOpenURLsWithCompletionHandler(CFArrayRef, CFURLRef, CFDictionaryRef,
                                             void (^)(CFTypeRef, Boolean, CFErrorRef));

SWIPTERM_EXPORT NSString *const NSWorkspaceLaunchConfigurationArguments = @"NSWorkspaceLaunchConfigurationArguments";
SWIPTERM_EXPORT NSString *const NSWorkspaceLaunchConfigurationEnvironment =
    @"NSWorkspaceLaunchConfigurationEnvironment";

SWIPTERM_EXPORT
@interface NSRunningApplication : NSObject
@property(nonatomic, readonly) pid_t processIdentifier;
@property(nonatomic, readonly) NSURL *bundleURL;
@property(nonatomic, readonly) NSString *bundleIdentifier;
@end

@implementation NSRunningApplication

- (instancetype)initWithURL:(NSURL *)url processIdentifier:(pid_t)pid {
    self = [super init];
    if (self) {
        _processIdentifier = pid;
        _bundleURL = url;
        NSURL *info = [url URLByAppendingPathComponent:@"Contents/Info.plist"];
        _bundleIdentifier = [NSDictionary dictionaryWithContentsOfURL:info error:nil][@"CFBundleIdentifier"];
    }
    return self;
}

- (BOOL)isTerminated {
    return kill(_processIdentifier, 0) < 0 && errno == ESRCH;
}

- (BOOL)isFinishedLaunching {
    return !self.isTerminated;
}

@end

SWIPTERM_EXPORT
@interface NSWorkspace : NSObject
@end

@implementation NSWorkspace

+ (instancetype)sharedWorkspace {
    static NSWorkspace *workspace;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ workspace = [self new]; });
    return workspace;
}

static BOOL accessibility_setting(const char *name) {
    static void *ui;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ui = dlopen("@host/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY); });
    BOOL (*enabled)(void) = ui ? dlsym(ui, name) : nullptr;
    return enabled && enabled();
}

- (BOOL)accessibilityDisplayShouldReduceMotion {
    return accessibility_setting("UIAccessibilityIsReduceMotionEnabled");
}

- (BOOL)isVoiceOverEnabled {
    return accessibility_setting("UIAccessibilityIsVoiceOverRunning");
}

- (NSArray<NSURL *> *)URLsForApplicationsWithBundleIdentifier:(NSString *)identifier {
    return CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)identifier, nullptr))
               ?: @[];
}

- (NSURL *)URLForApplicationWithBundleIdentifier:(NSString *)identifier {
    return [self URLsForApplicationsWithBundleIdentifier:identifier].firstObject;
}

- (NSArray<NSURL *> *)URLsForApplicationsToOpenURL:(NSURL *)url {
    return CFBridgingRelease(LSCopyApplicationURLsForURL((__bridge CFURLRef)url, kLSRolesAll));
}

- (NSURL *)URLForApplicationToOpenURL:(NSURL *)url {
    return CFBridgingRelease(LSCopyDefaultApplicationURLForURL((__bridge CFURLRef)url, kLSRolesAll, nullptr));
}

- (BOOL)openURL:(NSURL *)url {
    return LSOpenCFURLRef((__bridge CFURLRef)url, nullptr) == noErr;
}

- (NSRunningApplication *)openURLs:(NSArray<NSURL *> *)urls
              withApplicationAtURL:(NSURL *)app
                           options:(NSUInteger)options
                     configuration:(NSDictionary *)configuration
                             error:(NSError **)error {
    NSMutableDictionary *launch = [NSMutableDictionary dictionary];
    launch[@"OpenOptionArguments"] = configuration[NSWorkspaceLaunchConfigurationArguments];
    launch[@"OpenOptionEnvironmentVariables"] = configuration[NSWorkspaceLaunchConfigurationEnvironment];
    __block NSRunningApplication *result;
    __block NSError *failure;
    _LSOpenURLsWithCompletionHandler((__bridge CFArrayRef)urls, (__bridge CFURLRef)app,
                                     (__bridge CFDictionaryRef)launch, ^(CFTypeRef asn, Boolean, CFErrorRef err) {
                                         if (asn) {
                                             result = [[NSRunningApplication alloc]
                                                       initWithURL:app
                                                 processIdentifier:[(__bridge NSNumber *)asn intValue]];
                                         } else {
                                             failure = (__bridge NSError *)err;
                                         }
                                     });
    if (!result && error) {
        *error = failure;
    }
    return result;
}

- (NSRunningApplication *)openURL:(NSURL *)url
                          options:(NSUInteger)options
                    configuration:(NSDictionary *)configuration
                            error:(NSError **)error {
    return [self openURLs:@[ url ]
        withApplicationAtURL:[self URLForApplicationToOpenURL:url]
                     options:options
               configuration:configuration
                       error:error];
}

@end
