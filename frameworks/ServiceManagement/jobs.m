#import <Foundation/Foundation.h>
#include <errno.h>
#include <unistd.h>
#include "swipterm.h"

extern CFTypeRef _CFXPCCreateCFObjectFromXPCObject(xpc_object_t object) CF_RETURNS_RETAINED;
extern xpc_object_t _CFXPCCreateXPCObjectFromCFObject(CFTypeRef object) XPC_RETURNS_RETAINED;

SWIPTERM_EXPORT const CFStringRef kSMDomainSystemLaunchd = CFSTR("kSMDomainSystemLaunchd");
SWIPTERM_EXPORT const CFStringRef kSMDomainUserLaunchd = CFSTR("kSMDomainUserLaunchd");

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
        return true;
    }
    if (error) {
        *error = CFErrorCreate(nullptr, kCFErrorDomainPOSIX, errno, nullptr);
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

SWIPTERM_EXPORT Boolean SMJobSubmit(CFStringRef domain, CFDictionaryRef description, void *authorization,
                                    CFErrorRef *error) {
    (void)authorization;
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
