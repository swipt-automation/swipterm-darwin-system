#import <CoreServices/CoreServices.h>
#include <libproc.h>
#include <signal.h>
#import "appkit.h"

extern CFArrayRef _LSCopyRunningApplicationArray(int session);
extern CFDictionaryRef _LSCopyApplicationInformation(int session, CFTypeRef asn, CFArrayRef keys);
extern const CFStringRef _kLSBundlePathKey;

typedef NS_ENUM(NSInteger, ActivationPolicy) {
    ActivationPolicyNone = -1,
    ActivationPolicyRegular,
    ActivationPolicyAccessory,
    ActivationPolicyProhibited,
};

@implementation NSRunningApplication {
    NSBundle *_bundle;
    dispatch_source_t _exit;
    BOOL _exited;
}

// macOS describes a process that is no application as one that has ended.
- (instancetype)init {
    if ((self = [super init])) {
        _processIdentifier = -1;
        _exited = YES;
    }
    return self;
}

- (instancetype)initWithProcessIdentifier:(pid_t)pid bundleURL:(NSURL *)url {
    if ((self = [super init])) {
        _processIdentifier = pid;
        _bundle = [NSBundle bundleWithURL:url];
        struct proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)) {
            NSTimeInterval start = (NSTimeInterval)info.pbi_start_tvsec + (NSTimeInterval)info.pbi_start_tvusec / 1e6;
            _launchDate = [NSDate dateWithTimeIntervalSince1970:start];
        }
        __weak NSRunningApplication *application = self;
        _exit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT,
                                       dispatch_get_main_queue());
        dispatch_source_set_event_handler(_exit, ^{ [application exited]; });
        dispatch_activate(_exit);
    }
    return self;
}

- (void)dealloc {
    if (_exit) {
        dispatch_source_cancel(_exit);
    }
}

- (void)exited {
    [self willChangeValueForKey:@"terminated"];
    [self willChangeValueForKey:@"isTerminated"];
    _exited = YES;
    [self didChangeValueForKey:@"isTerminated"];
    [self didChangeValueForKey:@"terminated"];
}

- (BOOL)isTerminated {
    return _exited || (kill(_processIdentifier, 0) != 0 && errno == ESRCH);
}

- (BOOL)isFinishedLaunching {
    return _bundle && !self.terminated;
}

- (BOOL)isHidden {
    return NO;
}

- (BOOL)isActive {
    return NO;
}

- (BOOL)ownsMenuBar {
    return NO;
}

- (NSInteger)activationPolicy {
    if (!_bundle) {
        return ActivationPolicyNone;
    }
    if ([[_bundle objectForInfoDictionaryKey:@"LSBackgroundOnly"] boolValue]) {
        return ActivationPolicyProhibited;
    }
    return [[_bundle objectForInfoDictionaryKey:@"LSUIElement"] boolValue] ? ActivationPolicyAccessory
                                                                           : ActivationPolicyRegular;
}

- (NSString *)localizedName {
    return [_bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]
               ?: [_bundle objectForInfoDictionaryKey:@"CFBundleName"]
               ?: _bundle.bundleURL.lastPathComponent.stringByDeletingPathExtension;
}

- (NSString *)bundleIdentifier {
    return _bundle.bundleIdentifier;
}

- (NSURL *)bundleURL {
    return _bundle.bundleURL;
}

- (NSURL *)executableURL {
    return _bundle.executableURL;
}

- (NSImage *)icon {
    return _bundle ? [NSWorkspace.sharedWorkspace iconForFile:_bundle.bundlePath] : nil;
}

- (NSInteger)executableArchitecture {
    return _bundle ? NSBundleExecutableArchitectureARM64 : -1;
}

// The container has no window server that could show or hide applications.
- (BOOL)hide {
    return NO;
}

- (BOOL)unhide {
    return NO;
}

- (BOOL)activateWithOptions:(NSUInteger)options {
    return NO;
}

- (BOOL)activateFromApplication:(NSRunningApplication *)application options:(NSUInteger)options {
    return NO;
}

- (BOOL)terminate {
    return !self.terminated && kill(_processIdentifier, SIGTERM) == 0;
}

- (BOOL)forceTerminate {
    return !self.terminated && kill(_processIdentifier, SIGKILL) == 0;
}

- (BOOL)isEqual:(NSRunningApplication *)other {
    return self == other || ([other isKindOfClass:NSRunningApplication.class] && _bundle && other->_bundle &&
                             _processIdentifier == other->_processIdentifier &&
                             (_launchDate == other->_launchDate || [_launchDate isEqual:other->_launchDate]));
}

- (NSUInteger)hash {
    return (NSUInteger)_processIdentifier;
}

- (NSString *)description {
    return
        [NSString stringWithFormat:@"<%@: %p (%@ - %d)>", self.class, self, self.bundleIdentifier, _processIdentifier];
}

+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid {
    NSDictionary *info = CFBridgingRelease(_LSCopyApplicationInformation(0, (__bridge CFTypeRef) @(pid), nullptr));
    NSString *path = info[(__bridge NSString *)_kLSBundlePathKey];
    return path ? [[self alloc] initWithProcessIdentifier:pid bundleURL:[NSURL fileURLWithPath:path isDirectory:YES]]
                : nil;
}

+ (NSRunningApplication *)currentApplication {
    static NSRunningApplication *current;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ current = [self runningApplicationWithProcessIdentifier:getpid()] ?: [self new]; });
    return current;
}

+ (NSArray<NSRunningApplication *> *)runningApplications {
    NSArray<NSNumber *> *pids = CFBridgingRelease(_LSCopyRunningApplicationArray(0));
    NSMutableArray *result = [NSMutableArray array];
    for (NSNumber *pid in [pids sortedArrayUsingSelector:@selector(compare:)]) {
        NSRunningApplication *application = [self runningApplicationWithProcessIdentifier:pid.intValue];
        if (application) {
            [result addObject:application];
        }
    }
    return result;
}

+ (NSArray<NSRunningApplication *> *)runningApplicationsWithBundleIdentifier:(NSString *)identifier {
    NSPredicate *matches = [NSPredicate predicateWithBlock:^BOOL(NSRunningApplication *application, NSDictionary *) {
        return [application.bundleIdentifier isEqual:identifier];
    }];
    return [self.runningApplications filteredArrayUsingPredicate:matches];
}

+ (void)terminateAutomaticallyTerminableApplications {
}

@end
