#import "store.h"

#include <Security/SecTask.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <objc/runtime.h>

extern int csops(pid_t, unsigned int, void *, size_t);

static void *host_task_api(const char *name) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        library = dlopen("@host/System/Library/Frameworks/Security.framework/Versions/A/Security", RTLD_LAZY);
    });
    return library ? dlsym(library, name) : NULL;
}

// Keep a real SecTask for all of Security's other queries. Its native entitlement accessor would inspect the runner.
static char self_task;

static void mark_self(SecTaskRef task) {
    if (task) {
        objc_setAssociatedObject(Obj(task), &self_task, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

SEC SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) {
    typeof(&SecTaskCreateFromSelf) create = host_task_api("SecTaskCreateFromSelf");
    SecTaskRef task = create(allocator);
    mark_self(task);
    return task;
}

SEC SecTaskRef SecTaskCreateWithAuditToken(CFAllocatorRef allocator, audit_token_t token) {
    typeof(&SecTaskCreateWithAuditToken) create = host_task_api("SecTaskCreateWithAuditToken");
    SecTaskRef task = create(allocator, token);
    audit_token_t current;
    mach_msg_type_number_t size = TASK_AUDIT_TOKEN_COUNT;
    if (task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&current, &size) == KERN_SUCCESS &&
        !memcmp(&current, &token, sizeof(token))) {
        mark_self(task);
    }
    return task;
}

static NSDictionary *self_values(void) {
    static dispatch_once_t once;
    static NSDictionary *values;
    dispatch_once(&once, ^{
        enum { entitlements_blob = 7 };
        uint32_t header[2] = {};
        if (csops(0, entitlements_blob, header, sizeof(header)) != -1 || errno != ERANGE) {
            return;
        }
        size_t length = ntohl(header[1]);
        if (length <= sizeof(header)) {
            return;
        }
        NSMutableData *buffer = [NSMutableData dataWithLength:length];
        if (csops(0, entitlements_blob, buffer.mutableBytes, length) == 0) {
            [buffer replaceBytesInRange:NSMakeRange(0, sizeof(header)) withBytes:NULL length:0];
            values = [NSPropertyListSerialization propertyListWithData:buffer options:0 format:NULL error:nil];
        }
    });
    return values;
}

SEC CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef key, CFErrorRef *error) {
    if (objc_getAssociatedObject(Obj(task), &self_task)) {
        return CopyRef(CFTypeRef, self_values()[Obj(key)]);
    }
    typeof(&SecTaskCopyValueForEntitlement) copy = host_task_api("SecTaskCopyValueForEntitlement");
    return copy(task, key, error);
}

SEC CFDictionaryRef SecTaskCopyValuesForEntitlements(SecTaskRef task, CFArrayRef keys, CFErrorRef *error) {
    if (objc_getAssociatedObject(Obj(task), &self_task)) {
        NSDictionary *all = self_values();
        NSMutableDictionary *values = [NSMutableDictionary dictionary];
        for (NSString *key in Obj(keys)) {
            if (all[key]) {
                values[key] = all[key];
            }
        }
        return CopyRef(CFDictionaryRef, values);
    }
    typeof(&SecTaskCopyValuesForEntitlements) copy = host_task_api("SecTaskCopyValuesForEntitlements");
    return copy(task, keys, error);
}

SEC OSStatus SecCodeCopySelf(SecCSFlags flags, SecCodeRef *self) {
    return SecCodeCopyGuestWithAttributes(NULL, NULL, flags, self);
}

extern void xpc_dictionary_get_audit_token(xpc_object_t, audit_token_t *);

SEC SecTaskRef SecTaskCreateWithXPCMessage(xpc_object_t message) CF_RETURNS_RETAINED {
    if (!message || xpc_get_type(message) != XPC_TYPE_DICTIONARY) {
        return NULL;
    }
    audit_token_t token;
    xpc_dictionary_get_audit_token(message, &token);
    if (token.val[5] == (unsigned)getpid()) {
        return SecTaskCreateFromSelf(NULL);
    }
    return SecTaskCreateWithAuditToken(NULL, token);
}
