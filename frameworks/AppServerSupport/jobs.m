#import <Foundation/Foundation.h>
#import "swipterm.h"

@interface SwiptermLaunchdDomain : NSObject
+ (instancetype)systemDomain;
@end

@implementation SwiptermLaunchdDomain

+ (instancetype)systemDomain {
    return [self new];
}

- (NSString *)description {
    return @"<OSLaunchdDomain type 1, handle 0>";
}

@end

static xpc_object_t system_request(const char *verb, const char *label) {
    xpc_object_t request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "launchd", verb);
    xpc_dictionary_set_int64(request, "domain", -1);
    if (label) {
        xpc_dictionary_set_string(request, "label", label);
    }
    return request;
}

@interface SwiptermLaunchdJob : NSObject
- (instancetype)initWithPlist:(xpc_object_t)plist domain:(SwiptermLaunchdDomain *)domain;
+ (instancetype)copyJobWithLabel:(NSString *)label domain:(SwiptermLaunchdDomain *)domain;
- (BOOL)submit:(NSError **)error;
@end

@implementation SwiptermLaunchdJob {
    xpc_object_t _plist;
}

- (instancetype)initWithPlist:(xpc_object_t)plist domain:(SwiptermLaunchdDomain *)domain {
    if (!domain || !plist || xpc_get_type(plist) != XPC_TYPE_DICTIONARY) {
        return nil;
    }
    self = [super init];
    if (self) {
        _plist = xpc_copy(plist);
    }
    return self;
}

+ (instancetype)copyJobWithLabel:(NSString *)label domain:(SwiptermLaunchdDomain *)domain {
    if (label.length == 0 || domain == nil) {
        return nil;
    }
    xpc_object_t reply = swipterm_launchd_request(system_request("job", label.UTF8String));
    return reply ? [[self alloc] initWithPlist:xpc_dictionary_get_dictionary(reply, "definition") domain:domain] : nil;
}

- (BOOL)submit:(NSError **)error {
    xpc_object_t request = system_request("bootstrap", nil);
    xpc_dictionary_set_value(request, "definition", _plist);
    if (swipterm_launchd_request(request)) {
        return YES;
    }
    if (error) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    }
    return NO;
}

@end
