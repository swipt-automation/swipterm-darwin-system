#import "foundation.h"

#include <spawn.h>
#include <sys/wait.h>

static NSError *posix_error(int code, NSString *path) {
    NSDictionary *info = path == nil ? nil : @{NSFilePathErrorKey : path};
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:info];
}

// The NSTask of guests, which bind the class (the linker exports it as NSTask) and its notification name here: the
// system NSTask is no interface of iOS.
@interface SwiptermTask : NSObject
@end

SWIPTERM_EXPORT NSNotificationName const NSTaskDidTerminateNotification = @"NSTaskDidTerminateNotification";

@implementation SwiptermTask {
    NSURL *_executable;
    NSArray<NSString *> *_arguments;
    NSDictionary<NSString *, NSString *> *_environment;
    NSURL *_directory;
    id _standard[3];
    pid_t _pid;
    BOOL _launched;
    BOOL _running;
    int _status;
    NSTaskTerminationReason _reason;
    NSInteger _suspensions;
    NSQualityOfService _qos;
    void (^_termination)(SwiptermTask *);
    dispatch_group_t _exited;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _exited = dispatch_group_create();
        _qos = NSQualityOfServiceDefault;
    }
    return self;
}

+ (SwiptermTask *)launchedTaskWithLaunchPath:(NSString *)path arguments:(NSArray<NSString *> *)arguments {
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
    return _executable;
}

- (void)setExecutableURL:(NSURL *)url {
    _executable = [url copy];
}

- (NSString *)launchPath {
    return _executable.path;
}

- (void)setLaunchPath:(NSString *)path {
    _executable = path == nil ? nil : [NSURL fileURLWithPath:path isDirectory:NO];
}

- (NSArray<NSString *> *)arguments {
    return _arguments;
}

- (void)setArguments:(NSArray<NSString *> *)arguments {
    _arguments = [arguments copy];
}

- (NSDictionary<NSString *, NSString *> *)environment {
    return _environment;
}

- (void)setEnvironment:(NSDictionary<NSString *, NSString *> *)environment {
    _environment = [environment copy];
}

- (NSURL *)currentDirectoryURL {
    return _directory;
}

- (void)setCurrentDirectoryURL:(NSURL *)url {
    _directory = [url copy];
}

- (NSString *)currentDirectoryPath {
    if (_directory != nil) {
        return _directory.path;
    }
    return NSFileManager.defaultManager.currentDirectoryPath;
}

- (void)setCurrentDirectoryPath:(NSString *)path {
    _directory = path == nil ? nil : [NSURL fileURLWithPath:path isDirectory:YES];
}

- (id)standardInput {
    return _standard[0];
}

- (void)setStandardInput:(id)value {
    _standard[0] = value;
}

- (id)standardOutput {
    return _standard[1];
}

- (void)setStandardOutput:(id)value {
    _standard[1] = value;
}

- (id)standardError {
    return _standard[2];
}

- (void)setStandardError:(id)value {
    _standard[2] = value;
}

- (NSQualityOfService)qualityOfService {
    return _qos;
}

- (void)setQualityOfService:(NSQualityOfService)qos {
    _qos = qos;
}

- (void (^)(SwiptermTask *))terminationHandler {
    @synchronized(self) {
        return _termination;
    }
}

- (void)setTerminationHandler:(void (^)(SwiptermTask *))handler {
    @synchronized(self) {
        _termination = [handler copy];
    }
}

- (int)processIdentifier {
    return _pid;
}

- (BOOL)isRunning {
    @synchronized(self) {
        return _running;
    }
}

- (int)terminationStatus {
    @synchronized(self) {
        if (!_launched || _running) {
            [NSException raise:NSInvalidArgumentException format:@"task still running"];
        }
        return _status;
    }
}

- (NSTaskTerminationReason)terminationReason {
    @synchronized(self) {
        if (!_launched || _running) {
            [NSException raise:NSInvalidArgumentException format:@"task still running"];
        }
        return _reason;
    }
}

// The descriptor `value` (a file handle or a pipe) gives the child for a standard stream; the child end of a pipe.
static int standard_descriptor(id value, int stream) {
    if (value == nil) {
        return stream;
    }
    if ([value isKindOfClass:NSPipe.class]) {
        NSPipe *pipe = value;
        value = stream == STDIN_FILENO ? pipe.fileHandleForReading : pipe.fileHandleForWriting;
    }
    return [value fileDescriptor];
}

- (char **)environmentBlock {
    NSDictionary<NSString *, NSString *> *environment = _environment;
    if (environment == nil) {
        environment = NSProcessInfo.processInfo.environment;
    }
    char **block = calloc(environment.count + 1, sizeof(char *));
    size_t index = 0;
    for (NSString *key in environment) {
        block[index++] = strdup([NSString stringWithFormat:@"%@=%@", key, environment[key]].UTF8String);
    }
    return block;
}

- (BOOL)launchAndReturnError:(NSError **)error {
    if (_launched) {
        [NSException raise:NSInvalidArgumentException format:@"task already launched"];
    }
    if (_executable == nil) {
        [NSException raise:NSInvalidArgumentException format:@"must provide launch path"];
    }
    NSString *path = _executable.path;
    NSMutableArray<NSString *> *argument_list = [NSMutableArray arrayWithObject:path];
    [argument_list addObjectsFromArray:_arguments ?: @[]];
    char **argv = calloc(argument_list.count + 1, sizeof(char *));
    for (NSUInteger index = 0; index < argument_list.count; ++index) {
        argv[index] = strdup(argument_list[index].UTF8String);
    }
    char **envp = [self environmentBlock];

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    for (int stream = 0; stream < 3; ++stream) {
        int fd = standard_descriptor(_standard[stream], stream);
        if (fd == stream) {
            posix_spawn_file_actions_addinherit_np(&actions, stream);
        } else {
            posix_spawn_file_actions_adddup2(&actions, fd, stream);
        }
    }
    if (_directory != nil) {
        posix_spawn_file_actions_addchdir_np(&actions, _directory.path.fileSystemRepresentation);
    }
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    sigset_t all;
    sigfillset(&all);
    posix_spawnattr_setsigdefault(&attributes, &all);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF);
    pid_t pid = 0;
    int result = posix_spawn(&pid, path.fileSystemRepresentation, &actions, &attributes, argv, envp);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    for (char **cursor = argv; *cursor != nullptr; ++cursor) {
        free(*cursor);
    }
    free(argv);
    for (char **cursor = envp; *cursor != nullptr; ++cursor) {
        free(*cursor);
    }
    free(envp);
    if (result != 0) {
        if (error != nullptr) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                         code:result == ENOENT ? NSFileNoSuchFileError : NSFileReadUnknownError
                                     userInfo:@{
                                         NSFilePathErrorKey : path,
                                         NSUnderlyingErrorKey : posix_error(result, path),
                                     }];
        }
        return NO;
    }
    // The child holds its ends of pipes now.
    for (int stream = 0; stream < 3; ++stream) {
        if ([_standard[stream] isKindOfClass:NSPipe.class]) {
            NSPipe *pipe = _standard[stream];
            [stream == STDIN_FILENO ? pipe.fileHandleForReading : pipe.fileHandleForWriting closeFile];
        }
    }
    @synchronized(self) {
        _pid = pid;
        _launched = YES;
        _running = YES;
    }
    dispatch_group_enter(_exited);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT,
                                                      dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
    dispatch_source_set_event_handler(source, ^{
        dispatch_source_cancel(source);
        int status = 0;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        void (^handler)(SwiptermTask *);
        @synchronized(self) {
            self->_running = NO;
            if (WIFSIGNALED(status)) {
                self->_status = WTERMSIG(status);
                self->_reason = NSTaskTerminationReasonUncaughtSignal;
            } else {
                self->_status = WEXITSTATUS(status);
                self->_reason = NSTaskTerminationReasonExit;
            }
            handler = self->_termination;
            self->_termination = nil;
        }
        if (handler != nil) {
            handler(self);
        }
        [NSNotificationCenter.defaultCenter postNotificationName:NSTaskDidTerminateNotification object:self];
        dispatch_group_leave(self->_exited);
    });
    dispatch_activate(source);
    return YES;
}

- (void)launch {
    NSError *error = nil;
    if (![self launchAndReturnError:&error]) {
        [NSException raise:NSInvalidArgumentException format:@"launch path not accessible"];
    }
}

- (void)waitUntilExit {
    if (_launched) {
        dispatch_group_wait(_exited, DISPATCH_TIME_FOREVER);
    }
}

- (void)signal:(int)signal {
    if (!_launched) {
        [NSException raise:NSInvalidArgumentException format:@"task not launched"];
    }
    if (self.isRunning) {
        kill(_pid, signal);
    }
}

- (void)interrupt {
    [self signal:SIGINT];
}

- (void)terminate {
    [self signal:SIGTERM];
}

- (BOOL)suspend {
    @synchronized(self) {
        if (_suspensions++ == 0) {
            kill(_pid, SIGSTOP);
        }
    }
    return YES;
}

- (BOOL)resume {
    @synchronized(self) {
        if (_suspensions > 0 && --_suspensions == 0) {
            kill(_pid, SIGCONT);
        }
    }
    return YES;
}

@end
