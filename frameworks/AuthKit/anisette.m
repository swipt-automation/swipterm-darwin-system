#import "anisette.h"

#import <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>

static NSString *const default_server = @"https://ani.iloader.app";

static NSError *failure(NSString *message) {
    return [NSError errorWithDomain:@"io.swipt.anisette" code:1 userInfo:@{NSLocalizedDescriptionKey : message}];
}

// MARK: - State

static NSString *const server_key = @"Server";
// 16 random bytes, which the names of the Mac derive from.
static NSString *const identifier_key = @"Identifier";
// What the software of macOS stored when Apple registered the Mac.
static NSString *const registration_key = @"Registration";
// How the server that ran it describes its Mac.
static NSString *const client_key = @"Client";

static NSURL *state_directory(void) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask][0];
    return [support URLByAppendingPathComponent:@"io.swipt.anisette" isDirectory:YES];
}

static NSURL *state_url(void) {
    return [state_directory() URLByAppendingPathComponent:@"machine.plist"];
}

static NSDictionary *read_state(void) {
    return [NSDictionary dictionaryWithContentsOfURL:state_url() error:nil];
}

// Changes the state while no other process does.
static bool update_state(bool (^update)(NSMutableDictionary *state, NSError **error), NSError **error) {
    NSURL *directory = state_directory();
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory
                                withIntermediateDirectories:YES
                                                 attributes:@{
                                                     NSFilePosixPermissions : @0700
                                                 }
                                                      error:error]) {
        return false;
    }
    int lock = open(directory.fileSystemRepresentation, O_RDONLY | O_EXLOCK | O_CLOEXEC);
    if (lock < 0) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        return false;
    }
    NSDictionary *current = read_state() ?: @{};
    NSMutableDictionary *state = [current mutableCopy];
    bool updated = update(state, error) && ([state isEqualToDictionary:current] || [state writeToURL:state_url()
                                                                                               error:error]);
    close(lock);
    return updated;
}

NSString *anisette_server(void) {
    return read_state()[server_key] ?: default_server;
}

bool anisette_set_server(NSString *server, NSError **error) {
    NSString *address = [server containsString:@"://"] ? server : [@"https://" stringByAppendingString:server];
    if ([address hasSuffix:@"/"]) {
        address = [address substringToIndex:address.length - 1];
    }
    NSURLComponents *url = [NSURLComponents componentsWithString:address];
    if (![@[ @"http", @"https" ] containsObject:url.scheme] || url.host.length == 0) {
        *error = failure([server stringByAppendingString:@" is not the address of a server"]);
        return false;
    }
    return update_state(
        ^bool(NSMutableDictionary *state, NSError **) {
            state[server_key] = address;
            return true;
        },
        error);
}

// MARK: - Requests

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
    return [NSURLSession sessionWithConfiguration:configuration];
}

static NSData *send(NSURLRequest *request, NSError **error) {
    // GrandSlam rejects requests on a connection that it has already answered on.
    NSURLSession *session = make_session();
    NSData *body = wait_for(
        ^(void (^finish)(id, NSError *)) {
            [[session dataTaskWithRequest:request
                        completionHandler:^(NSData *data, NSURLResponse *response, NSError *cause) {
                            NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
                            if (!cause && status / 100 != 2) {
                                cause = failure([NSString
                                    stringWithFormat:@"%@ responded with HTTP %ld", request.URL.host, (long)status]);
                            }
                            finish(data, cause);
                        }] resume];
        },
        error);
    [session finishTasksAndInvalidate];
    return body;
}

static NSString *text(NSDictionary *message, NSString *key) {
    id value = [message isKindOfClass:NSDictionary.class] ? message[key] : nil;
    return [value isKindOfClass:NSString.class] ? value : nil;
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
        @"X-MMe-Client-Info" : state[client_key],
    };
}

static NSDictionary *ask_apple(NSString *url, NSDictionary *body, NSDictionary *headers, NSError **error) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.allHTTPHeaderFields = headers;
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSPropertyListSerialization dataWithPropertyList:@{
            @"Header" : @{},
            @"Request" : body
        }
                                                                      format:NSPropertyListXMLFormat_v1_0
                                                                     options:0
                                                                       error:error];
        [request setValue:@"text/x-xml-plist" forHTTPHeaderField:@"Content-Type"];
    }
    NSData *response = send(request, error);
    return response ? [NSPropertyListSerialization propertyListWithData:response options:0 format:nil error:error]
                    : nil;
}

// Returns a response that has `key`.
static NSDictionary *ask_registrar(NSString *url, NSDictionary *body, NSDictionary *headers, NSString *key,
                                   NSError **error) {
    NSDictionary *message = ask_apple(url, body, headers, error);
    NSDictionary *response = message[@"Response"];
    if (message && !text(response, key)) {
        NSString *reason = text(response[@"Status"], @"em") ?: @"unexpected response";
        *error = failure([@"Apple didn’t register the Mac: " stringByAppendingString:reason]);
        return nil;
    }
    return response;
}

// MARK: - Server

static NSError *server_failure(NSDictionary *message) {
    NSString *reason = text(message, @"message") ?: text(message, @"result") ?: @"unexpected response";
    return failure([@"The anisette server failed: " stringByAppendingString:reason]);
}

static NSDictionary *ask_server(NSString *server, NSString *path, NSDictionary *body, NSError **error) {
    NSURL *url = [NSURL URLWithString:[server stringByAppendingString:path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:error];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    NSData *response = send(request, error);
    return response ? [NSJSONSerialization JSONObjectWithData:response options:0 error:error] : nil;
}

static NSDictionary *ask_password(NSString *server, NSDictionary *state, NSError **error) {
    NSDictionary *machine = @{
        @"identifier" : [state[identifier_key] base64EncodedStringWithOptions:0],
        @"adi_pb" : [state[registration_key] base64EncodedStringWithOptions:0],
    };
    return ask_server(server, @"/v3/get_headers", machine, error);
}

static NSDictionary *receive(NSURLSessionWebSocketTask *socket, NSError **error) {
    NSURLSessionWebSocketMessage *message =
        wait_for(^(void (^finish)(id, NSError *)) { [socket receiveMessageWithCompletionHandler:finish]; }, error);
    NSData *data = message.data ?: [message.string dataUsingEncoding:NSUTF8StringEncoding];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:error] : nil;
}

static bool reply(NSURLSessionWebSocketTask *socket, NSDictionary *answer, NSError **error) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:answer options:0 error:error];
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return wait_for(
               ^(void (^finish)(id, NSError *)) {
                   [socket sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:string]
                       completionHandler:^(NSError *cause) { finish(@YES, cause); }];
               },
               error) != nil;
}

// Passes messages between Apple and the server until the server returns what it needs to create passwords.
static NSData *exchange(NSURLSessionWebSocketTask *socket, NSData *identifier, NSString *start, NSString *finish_url,
                        NSDictionary *headers, NSError **error) {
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
        } else if ([step isEqual:@"GiveEndProvisioningData"] && text(message, @"cpim")) {
            NSDictionary *response = ask_registrar(finish_url, @{@"cpim" : message[@"cpim"]}, headers, @"ptm", error);
            if (!response) {
                return nil;
            }
            answer = [response dictionaryWithValuesForKeys:@[ @"ptm", @"tk" ]];
        } else {
            NSString *result = [step isEqual:@"ProvisioningSuccess"] ? text(message, @"adi_pb") : nil;
            NSData *registration = result ? [[NSData alloc] initWithBase64EncodedString:result options:0] : nil;
            if (!registration) {
                *error = server_failure(message);
            }
            return registration;
        }
        if (!reply(socket, answer, error)) {
            return nil;
        }
    }
}

static bool register_machine(NSString *server, NSMutableDictionary *state, NSError **error) {
    NSDictionary *client = ask_server(server, @"/v3/client_info", nil, error);
    if (!client) {
        return false;
    }
    if (!text(client, @"client_info") || !text(client, @"user_agent")) {
        *error = server_failure(client);
        return false;
    }
    // Apple rejects passwords from a Mac other than the one that the headers describe, and descriptions with the
    // current name of the system.
    state[client_key] = [client[@"client_info"] stringByReplacingOccurrencesOfString:@"<macOS;"
                                                                          withString:@"<Mac OS X;"];
    NSMutableDictionary *headers = [identity_headers(state) mutableCopy];
    headers[@"User-Agent"] = client[@"user_agent"];
    NSDictionary *urls = ask_apple(lookup_url, nil, headers, error)[@"urls"];
    if (!urls) {
        return false;
    }
    // The server waits only seconds for each answer.
    NSDictionary *start = ask_registrar(urls[@"midStartProvisioning"], @{}, headers, @"spim", error);
    if (!start) {
        return false;
    }
    NSString *address = [server stringByAppendingString:@"/v3/provisioning_session"];
    NSURLComponents *url = [NSURLComponents componentsWithString:address];
    url.scheme = [url.scheme isEqual:@"http"] ? @"ws" : @"wss";
    NSURLSession *session = make_session();
    NSURLSessionWebSocketTask *socket = [session webSocketTaskWithURL:url.URL];
    [socket resume];
    state[registration_key] =
        exchange(socket, state[identifier_key], start[@"spim"], urls[@"midFinishProvisioning"], headers, error);
    [session invalidateAndCancel];
    return state[registration_key] != nil;
}

// MARK: - Headers

static NSDictionary *create_headers(bool renew, NSError **error) {
    __block NSMutableDictionary *headers;
    bool created = update_state(
        ^bool(NSMutableDictionary *state, NSError **cause) {
            NSString *server = state[server_key] ?: default_server;
            if (!state[identifier_key]) {
                NSMutableData *identifier = [NSMutableData dataWithLength:16];
                arc4random_buf(identifier.mutableBytes, identifier.length);
                state[identifier_key] = identifier;
            }
            NSDictionary *password;
            if (!renew && state[registration_key]) {
                password = ask_password(server, state, cause);
                if (!password) {
                    return false;
                }
            }
            // The software of macOS fails with -45061 for a Mac that it does not know, such as one that another server
            // registered.
            if (!password || [text(password, @"message") containsString:@"-45061"]) {
                password = register_machine(server, state, cause) ? ask_password(server, state, cause) : nil;
                if (!password) {
                    return false;
                }
            }
            if (!text(password, @"X-Apple-I-MD") || !text(password, @"X-Apple-I-MD-M")) {
                *cause = server_failure(password);
                return false;
            }
            headers = [identity_headers(state) mutableCopy];
            for (NSString *name in @[ @"X-Apple-I-MD", @"X-Apple-I-MD-M", @"X-Apple-I-MD-RINFO" ]) {
                headers[name] = text(password, name);
            }
            return true;
        },
        error);
    return created ? headers : nil;
}

NSDictionary<NSString *, NSString *> *anisette_identity(void) {
    NSDictionary *state = read_state();
    return state[registration_key] ? identity_headers(state) : nil;
}

NSDictionary<NSString *, NSString *> *anisette_headers(bool renew, NSError **error) {
    static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    static NSDictionary *latest;
    static NSDate *expiration;
    pthread_mutex_lock(&mutex);
    if (renew || expiration.timeIntervalSinceNow <= 0) {
        latest = create_headers(renew, error);
        // Apple accepts a password for longer than this, and Xcode sends requests in bursts.
        expiration = [NSDate dateWithTimeIntervalSinceNow:latest ? 60 : 0];
    }
    NSDictionary *headers = latest;
    pthread_mutex_unlock(&mutex);
    return headers;
}
