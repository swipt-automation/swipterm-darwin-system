#import "store.h"

#include <Security/SecTask.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <objc/runtime.h>

extern int csops_audittoken(pid_t, unsigned int, void *, size_t, audit_token_t *);

enum { CS_OPS_STATUS = 0, CS_OPS_ENTITLEMENTS_BLOB = 7, CS_OPS_IDENTITY = 11, CS_OPS_TEAMID = 14 };

#define HOST(name)                                                                                                     \
    ({                                                                                                                 \
        static typeof(&name) function;                                                                                 \
        static dispatch_once_t once;                                                                                   \
        dispatch_once(&once, ^{                                                                                        \
            function = (typeof(&name))dlsym(                                                                           \
                dlopen("@host/System/Library/Frameworks/Security.framework/Versions/A/Security", RTLD_LAZY), #name);   \
        });                                                                                                            \
        function;                                                                                                      \
    })

// The host's SecTask asks the kernel, which knows the runner instead of the program. It only carries the token here.
@interface TaskProgram : NSObject {
    audit_token_t _token;
    NSDictionary *_entitlements;
}
@end

@implementation TaskProgram

- (instancetype)initWithToken:(audit_token_t)token {
    if ((self = [super init])) {
        _token = token;
    }
    return self;
}

- (NSData *)token {
    return [NSData dataWithBytes:&_token length:sizeof(_token)];
}

- (int)query:(unsigned)operation buffer:(void *)buffer size:(size_t)size {
    return csops_audittoken((pid_t)_token.val[5], operation, buffer, size, &_token) == 0 ? 0 : errno;
}

// The contents of a blob after its header, or nil without an error when the program has none.
- (NSData *)blob:(unsigned)operation error:(int *)error {
    uint32_t header[2] = {};
    *error = [self query:operation buffer:header size:sizeof(header)];
    size_t length = ntohl(header[1]);
    if (*error != ERANGE || length <= sizeof(header)) {
        *error = *error == ENOENT ? 0 : *error;
        return nil;
    }
    NSMutableData *blob = [NSMutableData dataWithLength:length];
    *error = [self query:operation buffer:blob.mutableBytes size:length];
    return *error ? nil : [blob subdataWithRange:NSMakeRange(sizeof(header), length - sizeof(header))];
}

- (NSDictionary *)entitlementsWithError:(int *)error {
    @synchronized(self) {
        *error = 0;
        if (!_entitlements) {
            NSData *blob = [self blob:CS_OPS_ENTITLEMENTS_BLOB error:error];
            id values =
                blob ? [NSPropertyListSerialization propertyListWithData:blob options:0 format:NULL error:nil] : nil;
            if (!*error) {
                _entitlements = [values isKindOfClass:NSDictionary.class] ? values : @{};
            }
        }
        return _entitlements;
    }
}

- (NSString *)identifier:(unsigned)operation error:(int *)error {
    NSData *blob = [self blob:operation error:error];
    return blob ? @((const char *)blob.bytes) : nil;
}

@end

static char program_key;

static TaskProgram *program(SecTaskRef task) {
    return objc_getAssociatedObject(Obj(task), &program_key);
}

static void set_error(CFErrorRef *error, int code) {
    if (code && error) {
        *error = CFErrorCreate(NULL, kCFErrorDomainPOSIX, code, NULL);
    }
}

SEC SecTaskRef SecTaskCreateWithAuditToken(CFAllocatorRef allocator, audit_token_t token) {
    SecTaskRef task = HOST(SecTaskCreateWithAuditToken)(allocator, token);
    if (task) {
        objc_setAssociatedObject(Obj(task), &program_key, [[TaskProgram alloc] initWithToken:token],
                                 OBJC_ASSOCIATION_RETAIN);
    }
    return task;
}

SEC SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) {
    audit_token_t token;
    mach_msg_type_number_t size = TASK_AUDIT_TOKEN_COUNT;
    return task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&token, &size) == KERN_SUCCESS
               ? SecTaskCreateWithAuditToken(allocator, token)
               : NULL;
}

extern void xpc_dictionary_get_audit_token(xpc_object_t, audit_token_t *);

SEC SecTaskRef SecTaskCreateWithXPCMessage(xpc_object_t message) CF_RETURNS_RETAINED {
    if (!message || xpc_get_type(message) != XPC_TYPE_DICTIONARY) {
        return NULL;
    }
    audit_token_t token;
    xpc_dictionary_get_audit_token(message, &token);
    return SecTaskCreateWithAuditToken(NULL, token);
}

SEC CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef key, CFErrorRef *error) {
    int code = 0;
    id value = [program(task) entitlementsWithError:&code][Obj(key)];
    set_error(error, code);
    return CopyRef(CFTypeRef, value);
}

SEC CFDictionaryRef SecTaskCopyValuesForEntitlements(SecTaskRef task, CFArrayRef keys, CFErrorRef *error) {
    int code = 0;
    NSDictionary *all = [program(task) entitlementsWithError:&code];
    set_error(error, code);
    if (!all) {
        return NULL;
    }
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSString *key in Obj(keys)) {
        values[key] = all[key];
    }
    return CopyRef(CFDictionaryRef, values);
}

SEC CFStringRef SecTaskCopySigningIdentifier(SecTaskRef task, CFErrorRef *error) {
    int code = 0;
    NSString *identifier = [program(task) identifier:CS_OPS_IDENTITY error:&code];
    set_error(error, code);
    return CopyRef(CFStringRef, identifier);
}

SEC CFStringRef SecTaskCopyTeamIdentifier(SecTaskRef task, CFErrorRef *error) {
    int code = 0;
    NSString *identifier = [program(task) identifier:CS_OPS_TEAMID error:&code];
    set_error(error, code);
    return CopyRef(CFStringRef, identifier);
}

SEC uint32_t SecTaskGetCodeSignStatus(SecTaskRef task) {
    uint32_t status = 0;
    return [program(task) query:CS_OPS_STATUS buffer:&status size:sizeof(status)] ? 0 : status;
}

SEC OSStatus SecTaskValidateForRequirement(SecTaskRef task, CFStringRef requirement) {
    NSDictionary *attributes = @{Obj(kSecGuestAttributeAudit) : [program(task) token]};
    SecCodeRef code;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, Ref(CFDictionaryRef, attributes), kSecCSDefaultFlags, &code);
    if (status) {
        return status;
    }
    SecRequirementRef parsed;
    status = SecRequirementCreateWithString(requirement, kSecCSDefaultFlags, &parsed);
    if (!status) {
        status = SecCodeCheckValidity(code, kSecCSDefaultFlags, parsed);
        CFRelease(parsed);
    }
    CFRelease(code);
    return status;
}
