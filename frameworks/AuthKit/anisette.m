#import "anisette.h"

#import <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>

static NSString *const default_server = @"https://ani.iloader.app";
// Apple's GSA rejects outdated OS versions, `<macOS;...>` descriptions, and User-Agent values without `Darwin/...`,
// and binds provisioned registrations to the client profile used during provisioning.
static NSString *const client_info =
    @"<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>";
static NSString *const user_agent = @"akd/1.0 CFNetwork/3860.100.1 Darwin/25.0.0";

static NSError *failure(NSString *message) {
    return [NSError errorWithDomain:@"io.swipt.anisette" code:1 userInfo:@{NSLocalizedDescriptionKey : message}];
}

static NSString *text(NSDictionary *message, NSString *key) {
    NSString *value = [message isKindOfClass:NSDictionary.class] ? message[key] : nil;
    if (![value isKindOfClass:NSString.class] ||
        [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
        return nil;
    }
    return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ? value : nil;
}

// MARK: - State

static NSString *const server_key = @"Server";
// 16 random bytes, which the names of the Mac derive from.
static NSString *const identifier_key = @"Identifier";
// What the software of macOS stored when Apple registered the Mac.
static NSString *const registration_key = @"Registration";
static NSString *const registered_server_key = @"RegisteredServer";
static NSString *const registered_profile_key = @"RegisteredProfile";
static NSString *const client_key = @"Client";
static NSString *const agent_key = @"UserAgent";

static NSString *serial_number(NSData *identifier) {
    static const char alphabet[] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    uint8_t input[3 + 16] = {'s', 'r', 'l'};
    memcpy(input + 3, identifier.bytes, 16);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(input, sizeof(input), digest);

    char digits[64];
    size_t length = 0;
    size_t start = 0;
    while (start < sizeof(digest) && digest[start] == 0) {
        ++start;
    }
    while (start < sizeof(digest)) {
        unsigned remainder = 0;
        for (size_t i = start; i < sizeof(digest); ++i) {
            unsigned value = (remainder << 8) | digest[i];
            digest[i] = (uint8_t)(value / 36);
            remainder = value % 36;
        }
        digits[length++] = alphabet[remainder];
        while (start < sizeof(digest) && digest[start] == 0) {
            ++start;
        }
    }
    char serial[12];
    for (size_t i = 0; i < sizeof(serial); ++i) {
        serial[i] = i < length ? digits[length - 1 - i] : '0';
    }
    if (length == 0) {
        serial[0] = '1';
    }
    return [[NSString alloc] initWithBytes:serial length:sizeof(serial) encoding:NSASCIIStringEncoding];
}

static NSArray *registration_profile(NSData *identifier) {
    return @[ identifier, client_info, user_agent, serial_number(identifier) ];
}

static NSURL *state_directory(void) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask][0];
    return [support URLByAppendingPathComponent:@"io.swipt.anisette" isDirectory:YES];
}

static NSURL *state_url(void) {
    return [state_directory() URLByAppendingPathComponent:@"machine.plist"];
}

static NSDictionary *read_state(NSError **error) {
    NSError *cause = nil;
    NSData *data = [NSData dataWithContentsOfURL:state_url() options:0 error:&cause];
    if (!data) {
        if (([cause.domain isEqual:NSCocoaErrorDomain] &&
             (cause.code == NSFileReadNoSuchFileError || cause.code == NSFileNoSuchFileError)) ||
            ([cause.domain isEqual:NSPOSIXErrorDomain] && cause.code == ENOENT)) {
            return @{};
        }
        if (error) {
            *error = cause;
        }
        return nil;
    }
    NSDictionary *state = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    if (![state isKindOfClass:NSDictionary.class] || (state[server_key] && !text(state, server_key))) {
        if (error) {
            *error = failure(@"Invalid anisette state");
        }
        return nil;
    }
    return state;
}

static bool write_state(NSDictionary *state, NSError **error) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:state
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:error];
    return data && [data writeToURL:state_url() options:NSDataWritingAtomic error:error];
}

static bool with_locked_state(bool (^operation)(NSMutableDictionary *state, NSError **error), NSError **error) {
    NSURL *directory = state_directory();
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory
                                withIntermediateDirectories:YES
                                                 attributes:@{
                                                     NSFilePosixPermissions : @0700
                                                 }
                                                      error:error]) {
        return false;
    }
    int lock = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_CLOEXEC);
    if (lock < 0) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        return false;
    }
    NSMutableDictionary *state = [read_state(error) mutableCopy];
    bool updated = state && operation(state, error);
    close(lock);
    return updated;
}

static bool valid_identifier(id identifier) {
    return [identifier isKindOfClass:NSData.class] && ((NSData *)identifier).length == 16;
}

static bool registered(NSDictionary *state) {
    NSData *identifier = state[identifier_key];
    NSData *registration = state[registration_key];
    return valid_identifier(identifier) && [registration isKindOfClass:NSData.class] && registration.length > 0 &&
           [text(state, registered_server_key) isEqual:state[server_key] ?: default_server] &&
           [text(state, client_key) isEqual:client_info] && [text(state, agent_key) isEqual:user_agent] &&
           [state[registered_profile_key] isEqual:registration_profile(identifier)];
}

static void clear_registration(NSMutableDictionary *state) {
    [state removeObjectsForKeys:@[
        registration_key, registered_server_key, registered_profile_key, client_key, agent_key
    ]];
}

static bool valid_server(NSString *address, NSError **error) {
    NSURLComponents *url = [NSURLComponents componentsWithString:address];
    if (![@[ @"http", @"https" ] containsObject:url.scheme] || !url.host.length || !url.URL || url.user ||
        url.password || url.query || url.fragment) {
        *error = failure(@"Invalid anisette server address");
        return false;
    }
    return true;
}

NSDictionary *anisette_status(NSError **error) {
    NSDictionary *state = read_state(error);
    NSString *server = state[server_key] ?: default_server;
    if (!state || !valid_server(server, error)) {
        return nil;
    }
    return @{@"Server" : server, @"Registered" : @(registered(state))};
}

bool anisette_set_server(NSString *server, NSError **error) {
    NSString *address = [server containsString:@"://"] ? server : [@"https://" stringByAppendingString:server];
    if ([address hasSuffix:@"/"]) {
        address = [address substringToIndex:address.length - 1];
    }
    if (!valid_server(address, error)) {
        return false;
    }
    return with_locked_state(
        ^bool(NSMutableDictionary *state, NSError **cause) {
            if ([address isEqual:state[server_key] ?: default_server]) {
                return true;
            }
            clear_registration(state);
            state[server_key] = address;
            return write_state(state, cause);
        },
        error);
}

// MARK: - Requests

@interface SwiptermAnisetteSession : NSObject <NSURLSessionTaskDelegate>
@end

@implementation SwiptermAnisetteSession

- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}

@end

static id wait_for(void (^start)(void (^finish)(id value, NSError *error)), NSError **error) {
    __block id result;
    __block NSError *cause;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    start(^(id value, NSError *reason) {
        result = value;
        cause = reason;
        dispatch_semaphore_signal(finished);
    });
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    if (cause) {
        *error = cause;
        return nil;
    }
    return result;
}

static NSURLSession *make_session(void) {
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = 60;
    return [NSURLSession sessionWithConfiguration:configuration
                                         delegate:[SwiptermAnisetteSession new]
                                    delegateQueue:nil];
}

static NSTimeInterval retry_after(NSString *value) {
    if (!value.length) {
        return -1;
    }
    NSScanner *scanner = [NSScanner scannerWithString:value];
    long long seconds;
    if ([scanner scanLongLong:&seconds] && scanner.isAtEnd && seconds >= 0) {
        return seconds;
    }
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
    NSDate *date = [formatter dateFromString:value];
    return date ? MAX(0, date.timeIntervalSinceNow) : -1;
}

static NSError *request_failure(NSString *stage, NSURLResponse *reply, NSString *reason) {
    NSMutableString *description = [stage mutableCopy];
    if ([reply isKindOfClass:NSHTTPURLResponse.class]) {
        NSHTTPURLResponse *response = (NSHTTPURLResponse *)reply;
        [description appendFormat:@" (HTTP %ld", (long)response.statusCode];
        if ([response valueForHTTPHeaderField:@"Content-Type"] && response.MIMEType) {
            [description appendFormat:@", Content-Type: %@", response.MIMEType];
            if (response.textEncodingName) {
                [description appendFormat:@"; charset=%@", response.textEncodingName];
            }
        }
        NSString *retry = [response valueForHTTPHeaderField:@"Retry-After"];
        if (retry) {
            [description appendFormat:@", Retry-After: %@", retry_after(retry) >= 0 ? retry : @"invalid"];
        }
        [description appendString:@")"];
    }
    if (reason) {
        [description appendFormat:@": %@", reason];
    }
    return failure(description);
}

static NSString *transport_error(NSError *error) {
    return [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
}

static NSData *send(NSURLRequest *request, NSString *stage, NSHTTPURLResponse **response, NSError **error) {
    // GrandSlam rejects requests on a connection that it has already answered on.
    NSURLSession *session = make_session();
    __block NSHTTPURLResponse *http;
    NSError *transport = nil;
    NSData *body = wait_for(
        ^(void (^finish)(id, NSError *)) {
            [[session dataTaskWithRequest:request
                        completionHandler:^(NSData *data, NSURLResponse *reply, NSError *cause) {
                            http = [reply isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)reply : nil;
                            finish(data, cause);
                        }] resume];
        },
        &transport);
    [session finishTasksAndInvalidate];
    if (transport || !http) {
        *error = request_failure(stage, http, transport ? transport_error(transport) : @"Missing HTTP response");
        return nil;
    }
    *response = http;
    return body ?: NSData.data;
}

// MARK: - Apple

static NSString *const lookup_url = @"https://gsa.apple.com/grandslam/GsService2/lookup";

static NSDictionary<NSString *, NSString *> *identity_headers(NSDictionary *state) {
    NSData *identifier = state[identifier_key];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(identifier.bytes, (CC_LONG)identifier.length, digest);
    NSMutableString *user = [NSMutableString string];
    for (size_t i = 0; i < sizeof(digest); ++i) {
        [user appendFormat:@"%02X", digest[i]];
    }
    return @{
        @"X-Mme-Device-Id" : [[NSUUID alloc] initWithUUIDBytes:identifier.bytes].UUIDString,
        @"X-Apple-I-MD-LU" : user,
        @"X-Apple-I-SRL-NO" : serial_number(identifier),
        @"X-MMe-Client-Info" : client_info,
        @"User-Agent" : user_agent,
    };
}

typedef enum { Lookup, StartProvisioning, FinishProvisioning } apple_operation;

static NSDictionary *ask_apple(apple_operation operation, NSString *url, NSDictionary *body, NSDictionary *headers,
                               NSError **error) {
    NSString *stage = @[ @"lookup", @"startMachineProvisioning", @"finishMachineProvisioning" ][operation];
    NSURL *endpoint = [NSURL URLWithString:url];
    if (![endpoint.scheme.lowercaseString isEqual:@"https"] || !endpoint.host.length || endpoint.user ||
        endpoint.password) {
        *error = request_failure(stage, nil, @"Invalid endpoint");
        return nil;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint];
    request.allHTTPHeaderFields = headers;
    [request setValue:@"close" forHTTPHeaderField:@"Connection"];
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSPropertyListSerialization dataWithPropertyList:@{
            @"Header" : @{},
            @"Request" : body
        }
                                                                      format:NSPropertyListXMLFormat_v1_0
                                                                     options:0
                                                                       error:nil];
        if (!request.HTTPBody) {
            *error = request_failure(stage, nil, @"Cannot encode property list");
            return nil;
        }
        [request setValue:@"text/x-xml-plist" forHTTPHeaderField:@"Content-Type"];
    }
    for (unsigned attempt = 0;; ++attempt) {
        NSHTTPURLResponse *response = nil;
        NSData *data = send(request, stage, &response, error);
        if (!data) {
            return nil;
        }
        NSDictionary *message = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
        NSString *key = operation == Lookup ? @"urls" : @"Response";
        NSDictionary *result = [message isKindOfClass:NSDictionary.class] ? message[key] : nil;
        NSInteger status = response.statusCode;
        if (status / 100 != 2) {
            if (attempt < 2 && (status == 502 || status == 503 || status == 504) &&
                (operation == Lookup || (operation == StartProvisioning && !text(result, @"spim")))) {
                NSTimeInterval delay = retry_after([response valueForHTTPHeaderField:@"Retry-After"]);
                if (delay <= 60) {
                    NSTimeInterval backoff = (attempt == 0 ? 1.5 : 4.0) + arc4random_uniform(501) / 1000.0;
                    [NSThread sleepForTimeInterval:MAX(delay, backoff)];
                    continue;
                }
            }
            *error = request_failure(stage, response, nil);
            return nil;
        }
        if (![result isKindOfClass:NSDictionary.class]) {
            *error = request_failure(stage, response, @"Invalid property list response");
            return nil;
        }
        NSArray *fields = operation == Lookup              ? @[ @"midStartProvisioning", @"midFinishProvisioning" ]
                          : operation == StartProvisioning ? @[ @"spim" ]
                                                           : @[ @"ptm", @"tk" ];
        for (NSString *field in fields) {
            if (!text(result, field)) {
                *error = request_failure(stage, response, [@"Missing or invalid " stringByAppendingString:field]);
                return nil;
            }
        }
        return result;
    }
}

// MARK: - Server

static NSString *const headers_path = @"/v3/get_headers";
static NSString *const provisioning_path = @"/v3/provisioning_session";

static NSDictionary *ask_server(NSString *server, NSString *path, NSDictionary *body, NSHTTPURLResponse **response,
                                NSError **error) {
    NSURL *url = [NSURL URLWithString:[server stringByAppendingString:path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        if (!request.HTTPBody) {
            *error = request_failure(path, nil, @"Cannot encode JSON");
            return nil;
        }
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    NSData *data = send(request, path, response, error);
    if (!data) {
        return nil;
    }
    if ((*response).statusCode / 100 != 2) {
        *error = request_failure(path, *response, nil);
        return nil;
    }
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![message isKindOfClass:NSDictionary.class]) {
        *error = request_failure(path, *response, @"Invalid JSON response");
        return nil;
    }
    return message;
}

static NSDictionary *ask_password(NSDictionary *state, bool *unknown, NSError **error) {
    NSDictionary *machine = @{
        @"identifier" : [state[identifier_key] base64EncodedStringWithOptions:0],
        @"adi_pb" : [state[registration_key] base64EncodedStringWithOptions:0],
    };
    NSHTTPURLResponse *response = nil;
    NSDictionary *password = ask_server(state[registered_server_key], headers_path, machine, &response, error);
    if (!password) {
        return nil;
    }
    // The software of macOS fails with -45061 for a Mac that it does not know.
    if ([text(password, @"message") containsString:@"-45061"]) {
        if (unknown) {
            *unknown = true;
        } else {
            *error = request_failure(headers_path, response, @"Unknown registration (-45061)");
        }
        return nil;
    }
    NSMutableDictionary *headers = [identity_headers(state) mutableCopy];
    for (NSString *name in @[ @"X-Apple-I-MD", @"X-Apple-I-MD-M", @"X-Apple-I-MD-RINFO" ]) {
        NSString *value = text(password, name);
        if (!value) {
            *error = request_failure(headers_path, response, [@"Missing or invalid " stringByAppendingString:name]);
            return nil;
        }
        headers[name] = value;
    }
    return headers;
}

static NSDictionary *receive(NSURLSessionWebSocketTask *socket, NSError **error) {
    NSError *transport = nil;
    NSURLSessionWebSocketMessage *message =
        wait_for(^(void (^finish)(id, NSError *)) { [socket receiveMessageWithCompletionHandler:finish]; }, &transport);
    NSData *data = message.data ?: [message.string dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *result = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![result isKindOfClass:NSDictionary.class]) {
        *error = request_failure(provisioning_path, socket.response,
                                 transport ? transport_error(transport) : @"Invalid JSON response");
        return nil;
    }
    return result;
}

static bool reply(NSURLSessionWebSocketTask *socket, NSDictionary *answer, NSError **error) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
    if (!data) {
        *error = request_failure(provisioning_path, socket.response, @"Cannot encode JSON");
        return false;
    }
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSError *transport = nil;
    wait_for(
        ^(void (^finish)(id, NSError *)) {
            [socket sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:string]
                completionHandler:^(NSError *cause) { finish(@YES, cause); }];
        },
        &transport);
    if (transport) {
        *error = request_failure(provisioning_path, socket.response, transport_error(transport));
        return false;
    }
    return true;
}

// Passes messages between Apple and the server until the server returns what it needs to create passwords.
static NSData *exchange(NSURLSessionWebSocketTask *socket, NSData *identifier, NSString *start, NSString *finish_url,
                        NSDictionary *headers, NSError **error) {
    bool finished = false;
    while (true) {
        NSDictionary *message = receive(socket, error);
        if (!message) {
            return nil;
        }
        NSString *step = text(message, @"result");
        NSDictionary *answer;
        if ([step isEqual:@"GiveIdentifier"]) {
            answer = @{@"identifier" : [identifier base64EncodedStringWithOptions:0]};
        } else if ([step isEqual:@"GiveStartProvisioningData"]) {
            answer = @{@"spim" : start};
        } else if ([step isEqual:@"GiveEndProvisioningData"]) {
            if (finished || !text(message, @"cpim")) {
                *error = request_failure(provisioning_path, socket.response,
                                         finished ? @"Repeated finish request" : @"Missing or invalid cpim");
                return nil;
            }
            NSDictionary *response =
                ask_apple(FinishProvisioning, finish_url, @{@"cpim" : message[@"cpim"]}, headers, error);
            if (!response) {
                return nil;
            }
            finished = true;
            answer = [response dictionaryWithValuesForKeys:@[ @"ptm", @"tk" ]];
        } else if (finished && [step isEqual:@"ProvisioningSuccess"]) {
            NSString *result = text(message, @"adi_pb");
            NSData *registration = result ? [[NSData alloc] initWithBase64EncodedString:result options:0] : nil;
            if (!registration.length) {
                *error = request_failure(provisioning_path, socket.response, @"Missing or invalid registration");
                return nil;
            }
            return registration;
        } else {
            *error = request_failure(provisioning_path, socket.response, @"Unexpected provisioning response");
            return nil;
        }
        if (!reply(socket, answer, error)) {
            return nil;
        }
    }
}

static bool register_machine(NSString *server, NSMutableDictionary *state, NSError **error) {
    NSDictionary *headers = identity_headers(state);
    NSDictionary *urls = ask_apple(Lookup, lookup_url, nil, headers, error);
    if (!urls) {
        return false;
    }
    // The server waits only seconds for each answer.
    NSDictionary *start = ask_apple(StartProvisioning, urls[@"midStartProvisioning"], @{}, headers, error);
    if (!start) {
        return false;
    }
    NSString *address = [server stringByAppendingString:provisioning_path];
    NSURLComponents *url = [NSURLComponents componentsWithString:address];
    url.scheme = [url.scheme isEqual:@"http"] ? @"ws" : @"wss";
    NSURLSession *session = make_session();
    NSURLSessionWebSocketTask *socket = [session webSocketTaskWithURL:url.URL];
    [socket resume];
    NSData *registration =
        exchange(socket, state[identifier_key], start[@"spim"], urls[@"midFinishProvisioning"], headers, error);
    [session invalidateAndCancel];
    if (!registration.length) {
        return false;
    }
    state[client_key] = client_info;
    state[agent_key] = user_agent;
    state[registration_key] = registration;
    state[registered_server_key] = server;
    state[registered_profile_key] = registration_profile(state[identifier_key]);
    return write_state(state, error);
}

// MARK: - Headers

static NSDictionary *create_headers(NSMutableDictionary *state, bool renew, NSError **error) {
    NSString *server = state[server_key] ?: default_server;
    if (!valid_server(server, error)) {
        return nil;
    }
    NSData *identifier = state[identifier_key];
    if (renew || !identifier) {
        NSMutableData *bytes = [NSMutableData dataWithLength:16];
        arc4random_buf(bytes.mutableBytes, bytes.length);
        state[identifier_key] = bytes;
    } else if (!valid_identifier(identifier)) {
        *error = failure(@"Invalid stored anisette identifier");
        return nil;
    }
    if (identifier && !renew && registered(state)) {
        bool unknown = false;
        NSDictionary *headers = ask_password(state, &unknown, error);
        if (!unknown) {
            return headers;
        }
    }
    clear_registration(state);
    if (!write_state(state, error) || !register_machine(server, state, error)) {
        return nil;
    }
    return ask_password(state, NULL, error);
}

NSDictionary<NSString *, NSString *> *anisette_identity(void) {
    NSDictionary *state = read_state(nil);
    return valid_identifier(state[identifier_key]) ? identity_headers(state) : nil;
}

static NSDictionary *state_version(void) {
    return [state_url() resourceValuesForKeys:@[ NSURLFileResourceIdentifierKey, NSURLContentModificationDateKey ]
                                        error:nil];
}

NSDictionary<NSString *, NSString *> *anisette_headers(bool renew, NSError **error) {
    static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    static NSDictionary *latest;
    static NSDate *expiration;
    static NSDictionary *version;
    pthread_mutex_lock(&mutex);
    if (renew || !latest || expiration.timeIntervalSinceNow <= 0 || ![version isEqual:state_version()]) {
        latest = nil;
        with_locked_state(
            ^bool(NSMutableDictionary *state, NSError **cause) {
                latest = create_headers(state, renew, cause);
                if (!latest) {
                    return false;
                }
                version = state_version();
                // Apple accepts a password for longer than this, and Xcode sends requests in bursts.
                expiration = [NSDate dateWithTimeIntervalSinceNow:60];
                return true;
            },
            error);
    }
    NSDictionary *headers = latest;
    pthread_mutex_unlock(&mutex);
    return headers;
}
