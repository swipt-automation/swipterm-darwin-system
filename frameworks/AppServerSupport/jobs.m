#import <Foundation/Foundation.h>
#include <errno.h>
#include <sys/wait.h>
#include <unistd.h>
#import "swipterm.h"

extern const char *xpc_strerror(int error);

// The domain types of launchd.
enum { DOMAIN_SYSTEM = 1, DOMAIN_USER = 2, DOMAIN_CURRENT = 7, DOMAIN_LOGIN = 8 };

typedef NS_ENUM(NSInteger, JobState) {
    JOB_NEVER_RAN = 1,
    JOB_RUNNING = 2,
    JOB_SPAWN_FAILED = 3,
    JOB_EXITED = 4,
};

// Error numbers of launchd that launchctl(1) describes.
enum { ERROR_NOT_FOUND = 113 };

@interface SwiptermLaunchdDomain : NSObject
@property(readonly) int type;
@property(readonly) uint64_t handle;
- (instancetype)initWithType:(int)type handle:(uint64_t)handle;
@end

@implementation SwiptermLaunchdDomain

- (instancetype)initWithType:(int)type handle:(uint64_t)handle {
    self = [super init];
    if (self) {
        _type = type;
        _handle = handle;
    }
    return self;
}

+ (instancetype)systemDomain {
    return [[self alloc] initWithType:DOMAIN_SYSTEM handle:0];
}

+ (instancetype)currentDomain {
    return [[self alloc] initWithType:DOMAIN_CURRENT handle:0];
}

+ (instancetype)domainForUser:(uid_t)user {
    return [[self alloc] initWithType:DOMAIN_LOGIN handle:user];
}

+ (instancetype)domainForBackgroundUser:(uid_t)user {
    return [[self alloc] initWithType:DOMAIN_USER handle:user];
}

+ (instancetype)domainForRoleAccountUser:(uid_t)user {
    return [[self alloc] initWithType:DOMAIN_USER handle:user];
}

- (int64_t)owner {
    switch (_type) {
    case DOMAIN_SYSTEM:
        return -1;
    case DOMAIN_CURRENT:
        return geteuid() ? (int64_t)geteuid() : -1;
    default:
        return (int64_t)_handle;
    }
}

- (BOOL)isEqual:(id)other {
    SwiptermLaunchdDomain *domain = [other isKindOfClass:SwiptermLaunchdDomain.class] ? other : nil;
    return domain && domain->_type == _type && domain->_handle == _handle;
}

- (NSUInteger)hash {
    return (NSUInteger)_type ^ (NSUInteger)_handle;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<OSLaunchdDomain type %d, handle %llu>", _type, _handle];
}

@end

@interface SwiptermLaunchdJobExitStatus : NSObject
@property(readonly) int wait4Status;
@property(readonly) uint32_t os_reason_namespace;
@property(readonly) uint64_t os_reason_code;
@property(readonly) uint64_t os_reason_flags;
@end

@implementation SwiptermLaunchdJobExitStatus

- (instancetype)initWithWait4Status:(int)status {
    enum { OS_REASON_SIGNAL = 2 };

    self = [super init];
    if (self) {
        _wait4Status = status;
        if (WIFSIGNALED(status)) {
            _os_reason_namespace = OS_REASON_SIGNAL;
            _os_reason_code = (uint64_t)WTERMSIG(status);
        }
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"status=%#x, reason namespace=%u, code=%#llx, flags=%#llx", _wait4Status,
                                      _os_reason_namespace, _os_reason_code, _os_reason_flags];
}

@end

@interface SwiptermLaunchdJobInfo : NSObject
@property(readonly) JobState state;
@property(readonly) pid_t pid;
@property(readonly) int lastSpawnError;
@property(readonly) SwiptermLaunchdJobExitStatus *lastExitStatus;
@property(readonly) NSDictionary *additionalPropertiesDictionary;
@property(readonly) BOOL removing;
@property(readonly) NSUUID *instance;
@property(readonly) NSString *program;
@end

@implementation SwiptermLaunchdJobInfo

- (instancetype)initWithDescription:(xpc_object_t)description spawnError:(int)spawnError {
    self = [super init];
    if (self) {
        xpc_object_t plist = xpc_dictionary_get_dictionary(description, "definition");
        xpc_object_t arguments = plist ? xpc_dictionary_get_array(plist, "ProgramArguments") : nil;
        const char *program = plist ? xpc_dictionary_get_string(plist, "Program") : nullptr;
        if (!program && arguments && xpc_array_get_count(arguments)) {
            program = xpc_array_get_string(arguments, 0);
        }
        _program = program ? @(program) : nil;
        _pid = (pid_t)xpc_dictionary_get_int64(description, "pid");
        if (_pid) {
            _state = JOB_RUNNING;
        } else if (spawnError) {
            _state = JOB_SPAWN_FAILED;
            _lastSpawnError = spawnError;
        } else if (xpc_dictionary_get_value(description, "status")) {
            _state = JOB_EXITED;
        } else {
            _state = JOB_NEVER_RAN;
        }
        if (_state != JOB_SPAWN_FAILED && xpc_dictionary_get_value(description, "status")) {
            _lastExitStatus = [[SwiptermLaunchdJobExitStatus alloc]
                initWithWait4Status:(int)xpc_dictionary_get_int64(description, "status")];
        }
    }
    return self;
}

- (NSString *)description {
    switch (_state) {
    case JOB_RUNNING:
        return [NSString stringWithFormat:@"running, pid=%d", _pid];
    case JOB_SPAWN_FAILED:
        return
            [NSString stringWithFormat:@"spawn failed, error=%d: %s", _lastSpawnError, xpc_strerror(_lastSpawnError)];
    case JOB_EXITED:
        return [NSString stringWithFormat:@"exited, %@", _lastExitStatus];
    default:
        return @"never ran";
    }
}

@end

typedef void (^monitor_handler)(SwiptermLaunchdJobInfo *info, int error);

static xpc_object_t create_request(const char *verb, SwiptermLaunchdDomain *domain) {
    xpc_object_t request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "launchd", verb);
    xpc_dictionary_set_int64(request, "domain", domain.owner);
    return request;
}

static BOOL fail(int code, NSError **error) {
    if (error) {
        *error = [NSError errorWithDomain:@"OSLaunchdErrorDomain"
                                     code:code
                                 userInfo:@{
                                     NSLocalizedDescriptionKey : @(xpc_strerror(code))
                                 }];
    }
    return NO;
}

@interface SwiptermLaunchdJob : NSObject
- (instancetype)initWithPlist:(xpc_object_t)plist domain:(SwiptermLaunchdDomain *)domain;
@end

@implementation SwiptermLaunchdJob {
    xpc_object_t _plist;
    SwiptermLaunchdDomain *_domain;
    BOOL _submitted;
    int _spawnError;
    monitor_handler _handler;
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    dispatch_source_t _exit;
    NSString *_reported;
}

- (instancetype)initWithPlist:(xpc_object_t)plist {
    return [self initWithPlist:plist domain:[SwiptermLaunchdDomain currentDomain]];
}

- (instancetype)initWithPlist:(xpc_object_t)plist domain:(SwiptermLaunchdDomain *)domain {
    if (!domain || !plist || xpc_get_type(plist) != XPC_TYPE_DICTIONARY) {
        return nil;
    }
    self = [super init];
    if (self) {
        _plist = xpc_copy(plist);
        _domain = domain;
    }
    return self;
}

+ (instancetype)copyJobWithLabel:(NSString *)label domain:(SwiptermLaunchdDomain *)domain {
    if (label.length == 0 || !domain) {
        return nil;
    }
    xpc_object_t request = create_request("job", domain);
    xpc_dictionary_set_string(request, "label", label.UTF8String);
    xpc_object_t reply = swipterm_launchd_request(request);
    SwiptermLaunchdJob *job =
        reply ? [[self alloc] initWithPlist:xpc_dictionary_get_dictionary(reply, "definition") domain:domain] : nil;
    if (job) {
        job->_submitted = YES;
    }
    return job;
}

+ (NSArray *)copyJobsManagedBy:(NSString *)manager error:(NSError **)error {
    NSMutableArray *jobs = [NSMutableArray array];
    SwiptermLaunchdDomain *system = [SwiptermLaunchdDomain systemDomain];
    for (SwiptermLaunchdDomain *domain in geteuid() ? @[ system, [SwiptermLaunchdDomain currentDomain] ]
                                                    : @[ system ]) {
        xpc_object_t reply = swipterm_launchd_request(create_request("jobs", domain));
        if (!reply) {
            fail(errno, error);
            return nil;
        }
        xpc_array_apply(xpc_dictionary_get_array(reply, "jobs"), ^bool(size_t index, xpc_object_t description) {
            (void)index;
            SwiptermLaunchdJob *job = [self copyJobWithLabel:@(xpc_dictionary_get_string(description, "label"))
                                                      domain:domain];
            const char *owner = job ? xpc_dictionary_get_string(job->_plist, "_ManagedBy") : nullptr;
            if (owner && [manager isEqualToString:@(owner)]) {
                [jobs addObject:job];
            }
            return true;
        });
    }
    return jobs;
}

- (xpc_object_t)requestWithVerb:(const char *)verb {
    xpc_object_t request = create_request(verb, _domain);
    const char *label = xpc_dictionary_get_string(_plist, "Label");
    if (label) {
        xpc_dictionary_set_string(request, "label", label);
    }
    return request;
}

- (BOOL)submit:(NSError **)error {
    xpc_object_t request = create_request("bootstrap", _domain);
    xpc_dictionary_set_value(request, "definition", _plist);
    if (!swipterm_launchd_request(request)) {
        return fail(errno, error);
    }
    _submitted = YES;
    [self monitor];
    return YES;
}

- (SwiptermLaunchdJobInfo *)start:(NSError **)error {
    if (!swipterm_launchd_request([self requestWithVerb:"kickstart"])) {
        // The job exists; its program did not start.
        if (errno != EIO) {
            fail(errno, error);
            return nil;
        }
        _spawnError = errno;
    } else {
        _spawnError = 0;
    }
    SwiptermLaunchdJobInfo *info = [self getCurrentJobInfo];
    if (!info) {
        fail(ERROR_NOT_FOUND, error);
    }
    return info;
}

- (SwiptermLaunchdJobInfo *)submitAndStart:(NSError **)error {
    return [self submit:error] ? [self start:error] : nil;
}

- (BOOL)remove:(NSError **)error {
    if (!_submitted) {
        return fail(ESRCH, error);
    }
    return swipterm_launchd_request([self requestWithVerb:"bootout"]) ? YES : fail(errno, error);
}

- (SwiptermLaunchdJobInfo *)getCurrentJobInfo {
    xpc_object_t reply = swipterm_launchd_request([self requestWithVerb:"job"]);
    return reply ? [[SwiptermLaunchdJobInfo alloc] initWithDescription:reply spawnError:_spawnError] : nil;
}

- (void)monitorOnQueue:(dispatch_queue_t)queue withHandler:(monitor_handler)handler {
    _queue = queue;
    _handler = handler;
    [self monitor];
}

// launchd has no notifications for clients: its answers are compared, right away when the process ends.
- (void)monitor {
    if (!_handler || !_submitted || _timer) {
        return;
    }
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(_timer, ^{ [self update]; });
    dispatch_activate(_timer);
}

- (void)update {
    if (!_timer || dispatch_source_testcancel(_timer)) {
        return;
    }
    SwiptermLaunchdJobInfo *info = [self getCurrentJobInfo];
    monitor_handler handler = _handler;
    if (!info) {
        [self cancelMonitor];
        handler(nil, ERROR_NOT_FOUND);
        return;
    }
    if (info.pid && (!_exit || dispatch_source_get_handle(_exit) != (uintptr_t)info.pid)) {
        if (_exit) {
            dispatch_source_cancel(_exit);
        }
        _exit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)info.pid, DISPATCH_PROC_EXIT, _queue);
        dispatch_source_set_event_handler(_exit, ^{ [self update]; });
        dispatch_activate(_exit);
    }
    if (![info.description isEqualToString:_reported]) {
        _reported = info.description;
        handler(info, 0);
    }
}

- (void)cancelMonitor {
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    if (_exit) {
        dispatch_source_cancel(_exit);
        _exit = nil;
    }
    _handler = nil;
}

@end
