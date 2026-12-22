#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <sys/file.h>
#include <unistd.h>
#include "swipterm.h"

SWIPTERM_EXPORT const CFStringRef kSMDomainUserLaunchd = CFSTR("kSMDomainUserLaunchd");

// Each guest user has a separate job registry. An advisory lock covers both
// the on-disk record and the interval between launching and recording a pid.
static NSString *job_path(CFStringRef domain, CFStringRef label) {
    NSString *name = (__bridge NSString *)label;
    if (!domain || !CFEqual(domain, kSMDomainUserLaunchd) || !name.length || [name containsString:@"/"] ||
        [name isEqual:@"."] || [name isEqual:@".."]) {
        return nil;
    }
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/com.apple.launchd/jobs"];
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir
                                 withIntermediateDirectories:YES
                                                  attributes:@{
                                                      NSFilePosixPermissions : @0700
                                                  }
                                                       error:nil]) {
        return nil;
    }
    return [dir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"plist"]];
}

static int lock_job(NSString *path) {
    if (!path) {
        errno = EINVAL;
        return -1;
    }
    NSString *file = [path stringByAppendingString:@".lock"];
    return open(file.fileSystemRepresentation, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0600);
}

static Boolean fail(CFErrorRef *error, int code) {
    if (error) {
        *error = CFErrorCreate(nullptr, kCFErrorDomainPOSIX, code, nullptr);
    }
    return false;
}

static NSNumber *start_time(pid_t pid) {
    struct proc_bsdinfo info = {};
    if (pid <= 0 || proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) {
        return nil;
    }
    return @(info.pbi_start_tvsec * 1000000ULL + info.pbi_start_tvusec);
}

static BOOL running(NSDictionary *record) {
    return [start_time([record[@"PID"] intValue]) isEqual:record[@"StartTime"]];
}

SWIPTERM_EXPORT CFDictionaryRef SMJobCopyDictionary(CFStringRef domain, CFStringRef label) {
    NSString *path = job_path(domain, label);
    int fd = lock_job(path);
    if (fd < 0) {
        return nullptr;
    }
    NSMutableDictionary *job = [NSMutableDictionary dictionaryWithContentsOfFile:path];
    if (job && !running(job)) {
        [job removeObjectForKey:@"PID"];
    }
    [job removeObjectForKey:@"StartTime"];
    close(fd);
    return (__bridge_retained CFDictionaryRef)job;
}

SWIPTERM_EXPORT Boolean SMJobSubmit(CFStringRef domain, CFDictionaryRef description, void *authorization,
                                    CFErrorRef *error) {
    (void)authorization;
    NSMutableDictionary *job = [(__bridge NSDictionary *)description mutableCopy];
    NSString *path = job_path(domain, (__bridge CFStringRef)job[@"Label"]);
    NSArray *arguments = job[@"ProgramArguments"];
    NSString *program = job[@"Program"] ?: arguments.firstObject;
    if (!program.isAbsolutePath || !path) {
        return fail(error, EINVAL);
    }
    int fd = lock_job(path);
    if (fd < 0) {
        return fail(error, errno);
    }
    @try {
        NSDictionary *previous = [NSDictionary dictionaryWithContentsOfFile:path];
        if (running(previous)) {
            return fail(error, EEXIST);
        }
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:program];
        if (arguments.count > 1) {
            task.arguments = [arguments subarrayWithRange:NSMakeRange(1, arguments.count - 1)];
        }
        NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
        if (job[@"EnvironmentVariables"]) {
            [environment addEntriesFromDictionary:job[@"EnvironmentVariables"]];
        }
        task.environment = environment;
        if (job[@"WorkingDirectory"]) {
            task.currentDirectoryURL = [NSURL fileURLWithPath:job[@"WorkingDirectory"]];
        }
        for (NSString *key in @[ @"StandardOutPath", @"StandardErrorPath" ]) {
            NSString *output = job[key];
            if (!output) {
                continue;
            }
            int file = open(output.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
            if (file < 0) {
                return fail(error, errno);
            }
            NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:file closeOnDealloc:YES];
            if ([key isEqual:@"StandardOutPath"]) {
                task.standardOutput = handle;
            } else {
                task.standardError = handle;
            }
        }
        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            if (error) {
                *error = (__bridge_retained CFErrorRef)launchError;
            }
            return false;
        }
        job[@"PID"] = @(task.processIdentifier);
        job[@"StartTime"] = start_time(task.processIdentifier);
        if (![job writeToFile:path atomically:YES]) {
            if (task.running) {
                [task terminate];
            }
            return fail(error, EIO);
        }
        return true;
    } @finally {
        close(fd);
    }
}

SWIPTERM_EXPORT Boolean SMJobRemove(CFStringRef domain, CFStringRef label, void *authorization, Boolean wait,
                                    CFErrorRef *error) {
    (void)authorization;
    NSString *path = job_path(domain, label);
    int fd = lock_job(path);
    if (fd < 0) {
        return fail(error, errno);
    }
    @try {
        NSDictionary *job = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!job) {
            return fail(error, ESRCH);
        }
        if (running(job)) {
            if (kill([job[@"PID"] intValue], SIGTERM) && errno != ESRCH) {
                return fail(error, errno);
            }
            if (wait) {
                for (int i = 0; i < 500 && running(job); i++) {
                    usleep(10000);
                }
                if (running(job)) {
                    return fail(error, ETIMEDOUT);
                }
            }
        }
        return unlink(path.fileSystemRepresentation) == 0 || fail(error, errno);
    } @finally {
        close(fd);
    }
}
