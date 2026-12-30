#import "errors.h"
#include <unistd.h>
#import "swipterm.h"

extern xpc_object_t _CFXPCCreateXPCObjectFromCFObject(CFTypeRef object) XPC_RETURNS_RETAINED;

SWIPTERM_EXPORT NSString *const SMAppServiceErrorDomain = @"SMAppServiceErrorDomain";

typedef NS_ENUM(NSInteger, ServiceStatus) {
    STATUS_NOT_REGISTERED,
    STATUS_ENABLED,
    STATUS_REQUIRES_APPROVAL,
    STATUS_NOT_FOUND,
};

static xpc_object_t create_request(const char *verb, bool system, NSString *label) {
    xpc_object_t request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "launchd", verb);
    xpc_dictionary_set_int64(request, "domain", system ? -1 : (int64_t)geteuid());
    if (label) {
        xpc_dictionary_set_string(request, "label", label.UTF8String);
    }
    return request;
}

static NSBundle *login_item(NSString *identifier) {
    NSURL *directory = [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Contents/Library/LoginItems"];
    for (NSURL *url in [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
                                                   includingPropertiesForKeys:nil
                                                                      options:0
                                                                        error:NULL]) {
        NSBundle *bundle = [NSBundle bundleWithURL:url];
        if ([bundle.bundleIdentifier isEqual:identifier]) {
            return bundle;
        }
    }
    return nil;
}

@interface SwiptermAppService : NSObject
@end

@implementation SwiptermAppService {
    // Of an agent or a daemon.
    NSString *_path;
    bool _system;
    // Of a login item.
    NSString *_identifier;
    bool _main;
}

+ (instancetype)serviceInDirectory:(NSString *)directory plistName:(NSString *)name system:(bool)system {
    SwiptermAppService *service = [self new];
    service->_path = [NSString
        pathWithComponents:@[ NSBundle.mainBundle.bundlePath, @"Contents/Library", directory, name ]];
    service->_system = system;
    return service;
}

+ (instancetype)agentServiceWithPlistName:(NSString *)name {
    return [self serviceInDirectory:@"LaunchAgents" plistName:name system:false];
}

+ (instancetype)daemonServiceWithPlistName:(NSString *)name {
    return [self serviceInDirectory:@"LaunchDaemons" plistName:name system:true];
}

+ (instancetype)loginItemServiceWithIdentifier:(NSString *)identifier {
    SwiptermAppService *service = [self new];
    service->_identifier = [identifier copy];
    return service;
}

+ (instancetype)mainAppService {
    SwiptermAppService *service = [self new];
    service->_main = true;
    return service;
}

- (NSDictionary *)definition {
    if (_path) {
        return [NSDictionary dictionaryWithContentsOfFile:_path];
    }
    NSBundle *bundle = _main ? NSBundle.mainBundle : login_item(_identifier);
    if (!bundle.bundleIdentifier || !bundle.executablePath) {
        return nil;
    }
    NSMutableDictionary *definition = [@{
        @"Label" : bundle.bundleIdentifier,
        @"ProgramArguments" : @[ bundle.executablePath ],
        @"RunAtLoad" : @YES,
    } mutableCopy];
    if (!_main) {
        definition[@"KeepAlive"] = @{@"SuccessfulExit" : @NO};
    }
    return definition;
}

- (BOOL)registerAndReturnError:(NSError **)error {
    NSDictionary *definition = self.definition;
    if (!definition) {
        if (error) {
            *error = [NSError errorWithDomain:SMAppServiceErrorDomain code:kSMErrorJobPlistNotFound userInfo:nil];
        }
        return NO;
    }
    xpc_object_t request = create_request("bootstrap", _system, nil);
    xpc_dictionary_set_value(request, "definition",
                             _CFXPCCreateXPCObjectFromCFObject((__bridge CFTypeRef)definition));
    const char *bundle = NSBundle.mainBundle.bundlePath.fileSystemRepresentation;
    if (bundle) {
        xpc_dictionary_set_string(request, "bundle", bundle);
    }
    if (_path) {
        xpc_dictionary_set_string(request, "path", _path.fileSystemRepresentation);
    }
    // The application runs already. launchd starts it with the next login.
    xpc_dictionary_set_bool(request, "deferred", _main);
    if (swipterm_launchd_request(request)) {
        return YES;
    }
    if (error) {
        *error = service_error(SMAppServiceErrorDomain, errno);
    }
    return NO;
}

- (BOOL)unregisterAndWait:(bool)wait error:(NSError **)error {
    NSDictionary *definition = self.definition;
    if (!definition) {
        if (error) {
            *error = [NSError errorWithDomain:SMAppServiceErrorDomain code:kSMErrorJobPlistNotFound userInfo:nil];
        }
        return NO;
    }
    NSString *label = definition[@"Label"];
    int number = EINVAL;
    if ([label isKindOfClass:NSString.class]) {
        xpc_object_t request = create_request("bootout", _system, label);
        xpc_dictionary_set_bool(request, "unregister", true);
        xpc_dictionary_set_bool(request, "wait", wait && !_main);
        xpc_dictionary_set_bool(request, "deferred", _main);
        if (swipterm_launchd_request(request)) {
            return YES;
        }
        number = errno;
    }
    if (error) {
        *error = service_error(SMAppServiceErrorDomain, number);
    }
    return NO;
}

- (BOOL)unregisterAndReturnError:(NSError **)error {
    return [self unregisterAndWait:false error:error];
}

- (void)unregisterWithCompletionHandler:(void (^)(NSError *error))handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *error = nil;
        [self unregisterAndWait:true error:&error];
        handler(error);
    });
}

- (ServiceStatus)status {
    NSString *label = self.definition[@"Label"];
    if (![label isKindOfClass:NSString.class]) {
        return STATUS_NOT_FOUND;
    }
    xpc_object_t reply = swipterm_launchd_request(create_request("registration", _system, label));
    if (!reply || !xpc_dictionary_get_bool(reply, "registered")) {
        return STATUS_NOT_REGISTERED;
    }
    return xpc_dictionary_get_bool(reply, "disabled") ? STATUS_REQUIRES_APPROVAL : STATUS_ENABLED;
}

+ (ServiceStatus)statusForLegacyURL:(NSURL *)url {
    NSString *label = [NSDictionary dictionaryWithContentsOfURL:url error:NULL][@"Label"];
    if (![label isKindOfClass:NSString.class]) {
        return STATUS_NOT_FOUND;
    }
    bool system = [url.path hasPrefix:@"/Library/LaunchDaemons/"] ||
                  [url.path hasPrefix:@"/System/Library/LaunchDaemons/"] ||
                  [url.path hasPrefix:@"/Library/Apple/System/Library/LaunchDaemons/"];
    xpc_object_t registration = swipterm_launchd_request(create_request("registration", system, label));
    if (registration && xpc_dictionary_get_bool(registration, "disabled")) {
        return STATUS_REQUIRES_APPROVAL;
    }
    return swipterm_launchd_request(create_request("job", system, label)) ? STATUS_ENABLED : STATUS_NOT_REGISTERED;
}

// The container has no System Settings.
+ (void)openSystemSettingsLoginItems {
}

@end

SWIPTERM_EXPORT Boolean SMLoginItemSetEnabled(CFStringRef identifier, Boolean enabled) {
    SwiptermAppService *service =
        [SwiptermAppService loginItemServiceWithIdentifier:(__bridge NSString *)identifier];
    NSError *error = nil;
    if (enabled) {
        return [service registerAndReturnError:&error] || error.code == kSMErrorAlreadyRegistered;
    }
    return [service unregisterAndReturnError:&error] || error.code == kSMErrorJobNotFound;
}
