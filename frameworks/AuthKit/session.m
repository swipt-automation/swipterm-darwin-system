#import "anisette.h"

#include <objc/runtime.h>

// Xcode gives an AKAppleIDSession to the network stack of the host, which asks it for the headers of each request. The
// host's gets them from akd, which serves only processes with an entitlement. Users with an identity of their own never
// get that far.

@interface NSMutableURLRequest (AuthKit)
+ (NSDictionary *)ak_clientTimeHeader;
+ (NSDictionary *)ak_localeHeader;
+ (NSDictionary *)ak_timeZoneHeader;
@end

static NSDictionary *session_headers(bool renew) {
    NSError *error = nil;
    NSMutableDictionary *headers = [anisette_headers(renew, &error) mutableCopy];
    if (!headers) {
        NSLog(@"Unable to authenticate to Apple: %@", error.localizedDescription);
        return nil;
    }
    headers[@"Connection"] = @"close";
    [headers addEntriesFromDictionary:[NSMutableURLRequest ak_clientTimeHeader]];
    [headers addEntriesFromDictionary:[NSMutableURLRequest ak_localeHeader]];
    [headers addEntriesFromDictionary:[NSMutableURLRequest ak_timeZoneHeader]];
    return headers;
}

// Apple responds with 433 to a Mac that it does not know and with 434 to a password that is out of step.
static bool requires_renewal(NSURLResponse *response) {
    NSInteger status =
        [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    return status == 433 || status == 434;
}

// Without a response, the task is about to send its request.
static void answer(NSURLSessionTask *task, NSURLResponse *response, void (^completion)(NSDictionary *headers)) {
    static const char renewed;
    if (response) {
        if (!requires_renewal(response) || objc_getAssociatedObject(task, &renewed)) {
            completion(nil);
            return;
        }
        objc_setAssociatedObject(task, &renewed, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                   ^{ completion(session_headers(response != nil)); });
}

// MARK: - AKAppleIDSession

typedef void (^headers_completion)(BOOL, NSDictionary *);
typedef void (^request_completion)(BOOL, NSDictionary *, NSURLRequest *);

static void (*original_task_headers)(id, SEL, NSURLSession *, NSURLSessionTask *, NSURLResponse *, headers_completion);
static void (*original_task_request)(id, SEL, NSURLSession *, NSURLSessionTask *, NSURLResponse *, request_completion);
static NSDictionary *(*original_headers)(id, SEL, NSURLRequest *);
static BOOL (*original_handle)(id, SEL, NSHTTPURLResponse *, NSURLRequest *, BOOL *);

static void task_headers(id self, SEL command, NSURLSession *session, NSURLSessionTask *task, NSURLResponse *response,
                         headers_completion completion) {
    if (!anisette_identity()) {
        original_task_headers(self, command, session, task, response, completion);
        return;
    }
    answer(task, response, ^(NSDictionary *headers) { completion(headers != nil, headers); });
}

static void task_request(id self, SEL command, NSURLSession *session, NSURLSessionTask *task, NSURLResponse *response,
                         request_completion completion) {
    if (!anisette_identity()) {
        original_task_request(self, command, session, task, response, completion);
        return;
    }
    answer(task, response, ^(NSDictionary *headers) { completion(headers != nil, headers, nil); });
}

static NSDictionary *headers_for_request(id self, SEL command, NSURLRequest *request) {
    return anisette_identity() ? session_headers(false) : original_headers(self, command, request);
}

static BOOL handle_response(id self, SEL command, NSHTTPURLResponse *response, NSURLRequest *request, BOOL *retry) {
    if (!anisette_identity()) {
        return original_handle(self, command, response, request, retry);
    }
    BOOL renewed = requires_renewal(response) && session_headers(true) != nil;
    if (retry) {
        *retry = renewed;
    }
    return renewed;
}

// MARK: - AKDevice

static NSString *(*original_identifier)(id, SEL);
static NSString *(*original_description)(id, SEL);
static NSString *(*original_serial)(id, SEL);

static NSString *device_identifier(id self, SEL command) {
    return anisette_identity()[@"X-Mme-Device-Id"] ?: original_identifier(self, command);
}

static NSString *device_description(id self, SEL command) {
    return anisette_identity()[@"X-MMe-Client-Info"] ?: original_description(self, command);
}

static NSString *device_serial(id self, SEL command) {
    return anisette_identity()[@"X-Apple-I-SRL-NO"] ?: original_serial(self, command);
}

// MARK: - AKAccountManager

@interface NSObject (AuthKit)
- (id)authKitAccountWithAltDSID:(NSString *)identifier;
@end

// iOS before 18 has the method without the error only.
static id account_with_identifier(id self, SEL, NSString *identifier, NSError **error) {
    enum { INVALID_PARAMETERS = -7025 };

    if (!identifier && error) {
        *error = [NSError errorWithDomain:@"AKAuthenticationError" code:INVALID_PARAMETERS userInfo:nil];
    }
    return identifier ? [self authKitAccountWithAltDSID:identifier] : nil;
}

__attribute__((constructor)) static void replace_methods(void) {
    class_addMethod(objc_getClass("AKAccountManager"), sel_registerName("authKitAccountWithAltDSID:error:"),
                    (IMP)account_with_identifier, "@32@0:8@16^@24");
    Class session = objc_getClass("AKAppleIDSession"), device = objc_getClass("AKDevice");
#define REPLACE(cls, name, function, original)                                                                         \
    original = (void *)method_setImplementation(class_getInstanceMethod(cls, sel_registerName(name)), (IMP)function)
    REPLACE(session, "URLSession:task:getAppleIDHeadersForResponse:completionHandler:", task_headers,
            original_task_headers);
    REPLACE(session, "URLSession:task:getAppleIDRequestOrHeadersForResponse:completionHandler:", task_request,
            original_task_request);
    REPLACE(session, "appleIDHeadersForRequest:", headers_for_request, original_headers);
    REPLACE(session, "handleResponse:forRequest:shouldRetry:", handle_response, original_handle);
    REPLACE(device, "uniqueDeviceIdentifier", device_identifier, original_identifier);
    REPLACE(device, "serverFriendlyDescription", device_description, original_description);
    REPLACE(device, "serialNumber", device_serial, original_serial);
#undef REPLACE
}
