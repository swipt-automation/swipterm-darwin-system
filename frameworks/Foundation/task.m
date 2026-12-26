#import "foundation.h"

#include <pthread.h>
#include <pthread/spawn.h>
#include <spawn.h>
#include <sys/wait.h>

extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *attributes, int disclaim);

// The NSTask of guests, which bind the class (the linker exports it as NSTask) and its notification name here: the
// system NSTask is no interface of iOS.
@interface SwiptermTask : NSObject
@property(atomic, copy) NSString *launchPath;
@property(atomic, copy) NSArray<NSString *> *arguments;
@property(atomic, copy) NSDictionary<NSString *, NSString *> *environment;
@property(atomic, copy) NSString *currentDirectoryPath;
@property(atomic, strong) id standardInput;
@property(atomic, strong) id standardOutput;
@property(atomic, strong) id standardError;
@property(atomic) NSQualityOfService qualityOfService;
@property(atomic, copy) NSArray<NSNumber *> *preferredArchitectures;
@property(atomic, getter=isSpawnedProcessDisclaimed) BOOL spawnedProcessDisclaimed;
@property(atomic, copy) NSData *launchRequirementData;
@property(copy) void (^terminationHandler)(SwiptermTask *);
@property(readonly) int processIdentifier;
@property(readonly, getter=isRunning) BOOL running;
@property(readonly) int terminationStatus;
@property(readonly) NSTaskTerminationReason terminationReason;
@property(readonly) NSInteger suspendCount;
- (BOOL)launchAndReturnError:(NSError **)error;
@end

SWIPTERM_EXPORT NSNotificationName const NSTaskDidTerminateNotification = @"NSTaskDidTerminateNotification";

static id child_end(NSPipe *pipe, int stream) {
    return stream == STDIN_FILENO ? pipe.fileHandleForReading : pipe.fileHandleForWriting;
}

static dispatch_queue_t handler_queue(void) {
    const unsigned long overcommit = 2;
    return dispatch_get_global_queue(qos_class_main(), overcommit);
}

static void ignore([[maybe_unused]] void *info) {}

static NSError *missing_file(NSString *path) {
    return [NSError errorWithDomain:NSCocoaErrorDomain
                               code:NSFileNoSuchFileError
                           userInfo:path ? @{NSFilePathErrorKey : path} : nil];
}

@implementation SwiptermTask {
    void (^_termination)(SwiptermTask *);
    bool _process_group, _errors, _launched, _running, _handled, _posted;
    uint64_t _thread;
    pid_t _pid;
    int _status;
    // Each wakes a run loop that waits for the process.
    NSMutableArray<dispatch_block_t> *_waiters;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _currentDirectoryPath = NSFileManager.defaultManager.currentDirectoryPath;
        _standardInput = NSFileHandle.fileHandleWithStandardInput;
        _standardOutput = NSFileHandle.fileHandleWithStandardOutput;
        _standardError = NSFileHandle.fileHandleWithStandardError;
        _qualityOfService = NSQualityOfServiceDefault;
        _process_group = true;
        _waiters = [NSMutableArray array];
    }
    return self;
}

+ (SwiptermTask *)launchedTaskWithLaunchPath:(NSString *)path arguments:(NSArray<NSString *> *)arguments {
    if (arguments == nil) {
        [NSException raise:NSInvalidArgumentException format:@"must provide array of arguments"];
    }
    SwiptermTask *task = [[SwiptermTask alloc] init];
    task.launchPath = path;
    task.arguments = arguments;
    [task launch];
    return task;
}

+ (SwiptermTask *)launchedTaskWithExecutableURL:(NSURL *)url
                                      arguments:(NSArray<NSString *> *)arguments
                                          error:(NSError **)error
                             terminationHandler:(void (^)(SwiptermTask *))handler {
    SwiptermTask *task = [[SwiptermTask alloc] init];
    task.executableURL = url;
    task.arguments = arguments;
    task.terminationHandler = handler;
    return [task launchAndReturnError:error] ? task : nil;
}

- (NSURL *)executableURL {
    NSString *path = self.launchPath;
    return path == nil ? nil : [NSURL fileURLWithPath:path isDirectory:NO];
}

- (void)setExecutableURL:(NSURL *)url {
    self.launchPath = url.standardizedURL.path;
}

- (NSURL *)currentDirectoryURL {
    return [NSURL fileURLWithPath:self.currentDirectoryPath isDirectory:YES];
}

- (void)setCurrentDirectoryURL:(NSURL *)url {
    self.currentDirectoryPath =
        url == nil ? NSFileManager.defaultManager.currentDirectoryPath : url.standardizedURL.path;
}

- (void)setStartsNewProcessGroup:(BOOL)value {
    _process_group = value;
}

- (void (^)(SwiptermTask *))terminationHandler {
    @synchronized(self) {
        return _termination;
    }
}

- (void)setTerminationHandler:(void (^)(SwiptermTask *))handler {
    @synchronized(self) {
        _termination = [handler copy];
        if (handler != nil && _launched && !_running) {
            _handled = true;
            dispatch_async(handler_queue(), ^{ handler(self); });
        }
    }
}

- (int)processIdentifier {
    @synchronized(self) {
        return _pid;
    }
}

- (BOOL)isRunning {
    @synchronized(self) {
        return _running;
    }
}

- (int)exitStatus {
    @synchronized(self) {
        if (!_launched || _running) {
            [NSException raise:NSInvalidArgumentException
                        format:_launched ? @"task still running" : @"task not launched"];
        }
        return _status;
    }
}

- (int)terminationStatus {
    int status = self.exitStatus;
    return WIFEXITED(status) ? WEXITSTATUS(status) : WIFSIGNALED(status) ? WTERMSIG(status) : 0;
}

- (NSTaskTerminationReason)terminationReason {
    int status = self.exitStatus;
    return WIFEXITED(status)     ? NSTaskTerminationReasonExit
           : WIFSIGNALED(status) ? NSTaskTerminationReasonUncaughtSignal
                                 : 0;
}

- (void)exited {
    int status;
    pid_t reaped;
    do {
        reaped = waitpid(_pid, &status, 0);
    } while (reaped < 0 && errno == EINTR);
    @synchronized(self) {
        _status = reaped < 0 ? -1 : status;
        _running = false;
    }
}

// The rest of `launch` after the process started. The end of the process goes to the run loop of the thread that
// launched it, unless a termination handler takes it.
- (void)monitor {
    pthread_threadid_np(nullptr, &_thread);
    CFRunLoopRef loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    CFRunLoopSourceContext context = {};
    CFRunLoopSourceRef running = CFRunLoopSourceCreate(nullptr, 0, &context);
    CFRunLoopAddSource(loop, running, kCFRunLoopDefaultMode);
    dispatch_source_t source =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)_pid, DISPATCH_PROC_EXIT, handler_queue());
    dispatch_source_set_event_handler(source, ^{
        dispatch_source_cancel(source);
        [self exited];
        @synchronized(self) {
            void (^handler)(SwiptermTask *) = self->_termination;
            if (handler != nil) {
                self->_handled = true;
                dispatch_async(handler_queue(), ^{
                    handler(self);
                    self.terminationHandler = nil;
                });
            } else {
                CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
                    @synchronized(self) {
                        if (self->_handled) {
                            return;
                        }
                        self->_posted = true;
                    }
                    [NSNotificationCenter.defaultCenter postNotificationName:NSTaskDidTerminateNotification
                                                                      object:self];
                });
            }
            for (dispatch_block_t wake in self->_waiters) {
                wake();
            }
        }
        CFRunLoopRemoveSource(loop, running, kCFRunLoopDefaultMode);
        CFRunLoopWakeUp(loop);
        CFRelease(running);
        CFRelease(loop);
    });
    dispatch_activate(source);
}

- (int)spawn:(const char *)path arguments:(char *const *)argv environment:(char *const *)envp {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    int duplicates[3] = {-1, -1, -1};
    int null = open("/dev/null", O_RDWR | O_CLOEXEC);
    int result = posix_spawn_file_actions_addchdir_np(
        &actions, self.currentDirectoryPath.stringByStandardizingPath.fileSystemRepresentation);
    id streams[] = {self.standardInput, self.standardOutput, self.standardError};
    for (int stream = 0; !result && stream < 3; ++stream) {
        id value = streams[stream];
        if ([value isKindOfClass:NSPipe.class]) {
            value = child_end(value, stream);
        }
        int fd = value == nil ? null : [value fileDescriptor];
        // A descriptor already in its place needs a copy to survive the closing of the others.
        if (fd == stream) {
            fd = duplicates[stream] = fcntl(fd, F_DUPFD_CLOEXEC, 3);
        }
        result = posix_spawn_file_actions_adddup2(&actions, fd < 0 ? null : fd, stream);
    }
    sigset_t signals;
    sigemptyset(&signals);
    posix_spawnattr_setsigmask(&attributes, &signals);
    sigfillset(&signals);
    posix_spawnattr_setsigdefault(&attributes, &signals);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK |
                                              (_process_group ? POSIX_SPAWN_SETPGROUP : 0));
    NSQualityOfService service = self.qualityOfService;
    if (service == NSQualityOfServiceBackground || service == NSQualityOfServiceUtility) {
        posix_spawnattr_set_qos_class_np(&attributes, (qos_class_t)service);
    }
    responsibility_spawnattrs_setdisclaim(&attributes, self.spawnedProcessDisclaimed);
    if (!result) {
        for (int attempt = 0; attempt < 10; ++attempt) {
            result = posix_spawn(&_pid, path, &actions, &attributes, argv, envp);
            if (result != EAGAIN) {
                break;
            }
            nanosleep(&(struct timespec){.tv_nsec = 300 * NSEC_PER_MSEC}, nullptr);
        }
    }
    for (int stream = 0; stream < 3; ++stream) {
        if (duplicates[stream] >= 0) {
            close(duplicates[stream]);
        }
        if ([streams[stream] isKindOfClass:NSPipe.class] && (stream != 2 || streams[2] != streams[1])) {
            [child_end(streams[stream], stream) closeFile];
        }
    }
    close(null);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    return result;
}

- (NSError *)start {
    NSString *path = self.launchPath.stringByStandardizingPath, *directory = self.currentDirectoryPath;
    if (path == nil || access(path.fileSystemRepresentation, X_OK)) {
        if (!_errors) {
            [NSException raise:NSInvalidArgumentException format:@"launch path not accessible"];
        }
        return missing_file(path);
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:directory.stringByStandardizingPath]) {
        if (!_errors) {
            [NSException raise:NSInvalidArgumentException format:@"working directory doesn't exist."];
        }
        return missing_file(directory);
    }
    NSArray<NSString *> *arguments = [@[ path ] arrayByAddingObjectsFromArray:self.arguments ?: @[]];
    NSDictionary<NSString *, NSString *> *environment = self.environment;
    char *argv[arguments.count + 1], *envp[environment.count + 1];
    size_t index = 0;
    for (NSString *argument in arguments) {
        argv[index++] = strdup(argument.length ? argument.fileSystemRepresentation : "");
    }
    argv[index] = nullptr;
    index = 0;
    for (NSString *key in environment) {
        envp[index++] = strdup([NSString stringWithFormat:@"%@=%@", key, environment[key]].fileSystemRepresentation);
    }
    envp[index] = nullptr;
    extern char **environ;
    int result = [self spawn:argv[0] arguments:argv environment:environment == nil ? environ : envp];
    for (char **cursor = argv; *cursor != nullptr; ++cursor) {
        free(*cursor);
    }
    for (char **cursor = envp; *cursor != nullptr; ++cursor) {
        free(*cursor);
    }
    if (result && !_errors) {
        [NSException raise:NSInternalInconsistencyException format:@"Couldn't posix_spawn: error %d", result];
    }
    return result ? [NSError errorWithDomain:NSPOSIXErrorDomain code:result userInfo:nil] : nil;
}

- (NSError *)launchProcess {
    @synchronized(self) {
        if (_launched) {
            if (!_errors) {
                [NSException raise:NSInvalidArgumentException format:@"task already launched"];
            }
            return [NSError errorWithDomain:NSCocoaErrorDomain code:NSExecutableLoadError userInfo:nil];
        }
        NSError *error = [self start];
        if (error == nil) {
            _launched = _running = true;
            [self monitor];
        }
        return error;
    }
}

- (BOOL)launchAndReturnError:(NSError **)error {
    _errors = true;
    NSError *failure = [self launchProcess];
    if (failure != nil && error != nullptr) {
        *error = failure;
    }
    return failure == nil;
}

- (void)launch {
    [self launchProcess];
}

// On the thread that launched the process, this includes the notification of its end.
- (bool)waits {
    uint64_t thread;
    pthread_threadid_np(nullptr, &thread);
    @synchronized(self) {
        return _running || (_launched && _thread == thread && !_handled && !_posted);
    }
}

// The run loop keeps going, for the output of the process that arrives there.
- (void)waitUntilExit {
    CFRunLoopRef loop = CFRunLoopGetCurrent();
    CFRunLoopSourceContext context = {.perform = ignore};
    CFRunLoopSourceRef source = CFRunLoopSourceCreate(nullptr, 0, &context);
    dispatch_block_t wake = ^{
        CFRunLoopSourceSignal(source);
        CFRunLoopWakeUp(loop);
    };
    CFRunLoopAddSource(loop, source, kCFRunLoopDefaultMode);
    @synchronized(self) {
        [_waiters addObject:wake];
        if (!_running) {
            wake();
        }
    }
    while (self.waits) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1e10, true);
        }
    }
    @synchronized(self) {
        [_waiters removeObjectIdenticalTo:wake];
    }
    CFRunLoopRemoveSource(loop, source, kCFRunLoopDefaultMode);
    CFRelease(source);
}

- (void)signalGroup:(int)signal {
    @synchronized(self) {
        if (!_launched) {
            [NSException raise:NSInvalidArgumentException format:@"task not launched"];
        }
        if (_running) {
            kill(_process_group ? -_pid : _pid, signal);
        }
    }
}

- (void)interrupt {
    [self signalGroup:SIGINT];
}

- (void)terminate {
    [self signalGroup:SIGTERM];
}

- (BOOL)suspend {
    @synchronized(self) {
        if (kill(_pid, SIGSTOP)) {
            return NO;
        }
        _suspendCount++;
        return YES;
    }
}

- (BOOL)resume {
    @synchronized(self) {
        if (_suspendCount == 1 && kill(_pid, SIGCONT)) {
            return NO;
        }
        _suspendCount--;
        return YES;
    }
}

@end
