#import "errors.h"
#include <unistd.h>
#include "swipterm.h"

extern CFTypeRef _CFXPCCreateCFObjectFromXPCObject(xpc_object_t object) CF_RETURNS_RETAINED;
extern xpc_object_t _CFXPCCreateXPCObjectFromCFObject(CFTypeRef object) XPC_RETURNS_RETAINED;

SWIPTERM_EXPORT const CFStringRef kSMDomainSystemLaunchd = CFSTR("kSMDomainSystemLaunchd");
SWIPTERM_EXPORT const CFStringRef kSMDomainUserLaunchd = CFSTR("kSMDomainUserLaunchd");
SWIPTERM_EXPORT const CFStringRef kSMErrorDomainIPC = CFSTR("kSMErrorDomainIPC");
SWIPTERM_EXPORT const CFStringRef kSMErrorDomainFramework = CFSTR("kSMErrorDomainFramework");
SWIPTERM_EXPORT const CFStringRef kSMErrorDomainLaunchd = CFSTR("kSMErrorDomainLaunchd");

static xpc_object_t create_request(const char *verb, CFStringRef domain, CFStringRef label) {
    xpc_object_t request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "launchd", verb);
    bool system = domain && CFEqual(domain, kSMDomainSystemLaunchd);
    xpc_dictionary_set_int64(request, "domain", system ? -1 : (int64_t)geteuid());
    if (label) {
        xpc_dictionary_set_string(request, "label", ((__bridge NSString *)label).UTF8String);
    }
    return request;
}

static Boolean perform(xpc_object_t request, CFErrorRef *error) {
    if (swipterm_launchd_request(request)) {
        if (error) {
            *error = nullptr;
        }
        return true;
    }
    if (error) {
        *error = (__bridge_retained CFErrorRef)service_error((__bridge NSString *)kSMErrorDomainLaunchd, errno);
    }
    return false;
}

SWIPTERM_EXPORT CFDictionaryRef SMJobCopyDictionary(CFStringRef domain, CFStringRef label) {
    xpc_object_t reply = swipterm_launchd_request(create_request("job", domain, label));
    if (!reply) {
        return nullptr;
    }
    NSDictionary *plist =
        CFBridgingRelease(_CFXPCCreateCFObjectFromXPCObject(xpc_dictionary_get_dictionary(reply, "definition")));
    NSMutableDictionary *job = [plist mutableCopy];
    job[@"LastExitStatus"] = @(xpc_dictionary_get_int64(reply, "status"));
    int64_t pid = xpc_dictionary_get_int64(reply, "pid");
    if (pid) {
        job[@"PID"] = @(pid);
    }
    return (__bridge_retained CFDictionaryRef)job;
}

SWIPTERM_EXPORT CFArrayRef SMCopyAllJobDictionaries(CFStringRef domain) {
    xpc_object_t reply = swipterm_launchd_request(create_request("jobs", domain, nullptr));
    if (!reply) {
        return nullptr;
    }
    xpc_object_t jobs = xpc_dictionary_get_array(reply, "jobs");
    NSMutableArray *result = [NSMutableArray array];
    if (jobs) {
        size_t count = xpc_array_get_count(jobs);
        for (size_t index = 0; index < count; ++index) {
            const char *name = xpc_dictionary_get_string(xpc_array_get_dictionary(jobs, index), "label");
            if (!name) {
                continue;
            }
            NSString *label = @(name);
            NSDictionary *info = CFBridgingRelease(SMJobCopyDictionary(domain, (__bridge CFStringRef)label));
            if (info) {
                [result addObject:info];
            }
        }
    }
    return (__bridge_retained CFArrayRef)result;
}

SWIPTERM_EXPORT Boolean SMJobSubmit(CFStringRef domain, CFDictionaryRef description, void *authorization,
                                    CFErrorRef *error) {
    // launchd decides by the user of this process, whatever rights the program was granted.
    (void)authorization;
    if (!description) {
        if (error) {
            *error = (__bridge_retained CFErrorRef)service_error((__bridge NSString *)kSMErrorDomainLaunchd, EINVAL);
        }
        return false;
    }
    xpc_object_t request = create_request("bootstrap", domain, nullptr);
    xpc_dictionary_set_value(request, "definition", _CFXPCCreateXPCObjectFromCFObject(description));
    return perform(request, error);
}

SWIPTERM_EXPORT Boolean SMJobRemove(CFStringRef domain, CFStringRef label, void *authorization, Boolean wait,
                                    CFErrorRef *error) {
    (void)authorization;
    xpc_object_t request = create_request("bootout", domain, label);
    xpc_dictionary_set_bool(request, "wait", wait);
    return perform(request, error);
}

SWIPTERM_EXPORT Boolean SMJobBless(CFStringRef domain, CFStringRef executableLabel, void *authorization,
                                   CFErrorRef *error) {
    (void)domain;
    (void)authorization;
    if (error) {
        NSInteger code = !executableLabel ? kSMErrorInvalidPlist
                         : geteuid() != 0 ? kSMErrorAuthorizationFailure
                                          : kSMErrorServiceUnavailable;
        *error = (__bridge_retained CFErrorRef)[NSError errorWithDomain:(__bridge NSString *)kSMErrorDomainFramework
                                                                   code:code
                                                               userInfo:nil];
    }
    return false;
}
