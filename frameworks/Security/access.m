#import "store.h"
#include <libproc.h>
#include <mach-o/dyld.h>

extern int proc_pidpath_audittoken(audit_token_t *, void *, uint32_t);

NSString *guestExecutable(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    uint32_t size = sizeof(path);
    if (pid == getpid() && !_NSGetExecutablePath(path, &size)) {
        return @(path);
    }
    return proc_pidpath(pid, path, sizeof(path)) > 0 ? @(path) : nil;
}

static OSStatus staticCode(NSString *path, SecStaticCodeRef *code) {
    if (!path) {
        return errSecCSNoSuchCode;
    }
    const char *name = path.fileSystemRepresentation;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)name, strlen(name), false);
    if (!url) {
        return errSecCSNoSuchCode;
    }
    OSStatus status = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, code);
    CFRelease(url);
    return status;
}

SEC OSStatus SecCodeCopyGuestWithAttributes(SecCodeRef host, CFDictionaryRef attributes, SecCSFlags flags,
                                            SecCodeRef *guest) {
    if (host) {
        return errSecCSNoSuchCode;
    }
    if (flags) {
        return errSecCSInvalidFlags;
    }
    NSDictionary *query = Obj(attributes);
    NSString *path;
    NSData *audit = query[@"audit"];
    if (audit) {
        audit_token_t token;
        if (audit.length != sizeof(token)) {
            return errSecCSInvalidAttributeValues;
        }
        [audit getBytes:&token length:sizeof(token)];
        char buffer[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath_audittoken(&token, buffer, sizeof(buffer)) > 0) {
            path = @(buffer);
        }
    } else if (query[@"pid"]) {
        path = guestExecutable([query[@"pid"] intValue]);
    } else if (!query.count) {
        path = guestExecutable(getpid());
    } else {
        return errSecCSInvalidAttributeValues;
    }
    SecStaticCodeRef code = NULL;
    OSStatus status = staticCode(path, &code);
    if (!status) {
        *guest = (SecCodeRef)code;
    }
    return status;
}

SEC CFTypeID SecTrustedApplicationGetTypeID(void) {
    return CFDictionaryGetTypeID();
}

SEC CFTypeID SecAccessGetTypeID(void) {
    return CFArrayGetTypeID();
}

SEC CFTypeID SecACLGetTypeID(void) {
    return CFDictionaryGetTypeID();
}

SEC OSStatus SecTrustedApplicationCreateFromPath(const char *path, SecTrustedApplicationRef *app) {
    NSString *name = path ? @(path) : guestExecutable(getpid());
    if (!name || access(name.fileSystemRepresentation, X_OK)) {
        return errSecCSNoSuchCode;
    }
    NSMutableDictionary *record = [@{@"path" : name} mutableCopy];
    SecStaticCodeRef code = NULL;
    if (!staticCode(name, &code)) {
        SecRequirementRef req = NULL;
        if (!SecCodeCopyDesignatedRequirement(code, 0, &req)) {
            CFDataRef data = NULL;
            if (!SecRequirementCopyData(req, 0, &data)) {
                record[@"requirement"] = CFBridgingRelease(data);
            }
            CFRelease(req);
        }
        CFRelease(code);
    }
    *app = CopyRef(SecTrustedApplicationRef, record);
    return 0;
}

SEC OSStatus SecTrustedApplicationCreateFromRequirement(const char *description, SecRequirementRef req,
                                                        SecTrustedApplicationRef *app) {
    CFDataRef data = NULL;
    OSStatus status = SecRequirementCopyData(req, 0, &data);
    if (status) {
        return status;
    }
    NSDictionary *record = @{@"path" : description ? @(description) : @"", @"requirement" : CFBridgingRelease(data)};
    *app = CopyRef(SecTrustedApplicationRef, record);
    return 0;
}

SEC OSStatus SecTrustedApplicationCreateApplicationGroup(const char *group, SecCertificateRef anchor,
                                                         SecTrustedApplicationRef *app) {
    if (!group || strpbrk(group, "\"\\")) {
        return errSecParam;
    }
    NSString *condition = anchor
                              ? [NSString stringWithFormat:@"anchor = H\"%@\"", digestString(certificateData(anchor))]
                              : @"anchor apple";
    NSString *source =
        [NSString stringWithFormat:@"%@ and entitlement[\"keychain-access-groups\"] = \"%s\"", condition, group];
    SecRequirementRef req = NULL;
    OSStatus status = SecRequirementCreateWithString(Ref(CFStringRef, source), 0, &req);
    if (status) {
        return status;
    }
    status = SecTrustedApplicationCreateFromRequirement(group, req, app);
    CFRelease(req);
    return status;
}

SEC OSStatus SecTrustedApplicationCopyRequirement(SecTrustedApplicationRef app, SecRequirementRef *req) {
    NSData *data = Obj(app)[@"requirement"];
    *req = NULL;
    return data ? SecRequirementCreateWithData(Ref(CFDataRef, data), 0, req) : 0;
}

SEC OSStatus SecTrustedApplicationCopyData(SecTrustedApplicationRef app, CFDataRef *out) {
    const char *name = [Obj(app)[@"path"] UTF8String];
    if (!name) {
        return errSecParam;
    }
    *out = CFDataCreate(NULL, (const UInt8 *)name, strlen(name) + 1);
    return 0;
}

SEC OSStatus SecTrustedApplicationValidateWithPath(SecTrustedApplicationRef app, const char *path) {
    NSString *name = path ? @(path) : guestExecutable(getpid());
    SecRequirementRef req = NULL;
    OSStatus status = SecTrustedApplicationCopyRequirement(app, &req);
    if (status) {
        return status;
    }
    if (!req) {
        return [name isEqual:Obj(app)[@"path"]] ? 0 : errSecCSReqFailed;
    }
    SecStaticCodeRef code = NULL;
    status = staticCode(name, &code);
    if (!status) {
        status = SecStaticCodeCheckValidity(code, 0, req);
        CFRelease(code);
    }
    CFRelease(req);
    return status;
}

id itemAccess(NSString *label, NSArray *apps) {
    NSMutableDictionary *acl = [@{
        @"label" : label ?: @"",
        @"flags" : @0,
        @"tags" : @[
            @(CSSM_ACL_AUTHORIZATION_DECRYPT), @(CSSM_ACL_AUTHORIZATION_SIGN), @(CSSM_ACL_AUTHORIZATION_EXPORT_CLEAR)
        ]
    } mutableCopy];
    if (apps) {
        acl[@"apps"] = apps;
    }
    return @[ acl ];
}

bool itemAuthorized(NSDictionary *record) {
    if (!record[@"access"]) {
        return true;
    }
    for (NSDictionary *acl in record[@"access"]) {
        if ([acl[@"flags"] unsignedIntValue] & kSecKeychainPromptRequirePassphase) {
            continue;
        }
        if (!acl[@"apps"]) {
            return true;
        }
        for (id app in acl[@"apps"]) {
            if (!SecTrustedApplicationValidateWithPath(Ref(SecTrustedApplicationRef, app), NULL)) {
                return true;
            }
        }
    }
    return false;
}

SEC OSStatus SecAccessCreate(CFStringRef description, CFArrayRef apps, SecAccessRef *result) {
    NSArray *list = Obj(apps);
    if (!list) {
        SecTrustedApplicationRef app = NULL;
        OSStatus status = SecTrustedApplicationCreateFromPath(NULL, &app);
        if (status) {
            return status;
        }
        list = @[ CFBridgingRelease(app) ];
    }
    *result = CopyRef(SecAccessRef, itemAccess(Obj(description), list));
    return 0;
}

SEC OSStatus SecAccessCopyACLList(SecAccessRef access, CFArrayRef *result) {
    *result = (CFArrayRef)CFRetain(access);
    return 0;
}

SEC OSStatus SecAccessCopySelectedACLList(SecAccessRef access, CSSM_ACL_AUTHORIZATION_TAG action, CFArrayRef *result) {
    NSMutableArray *matches = [NSMutableArray array];
    for (NSDictionary *acl in Obj(access)) {
        if ([acl[@"tags"] containsObject:@(action)] || [acl[@"tags"] containsObject:@(CSSM_ACL_AUTHORIZATION_ANY)]) {
            [matches addObject:acl];
        }
    }
    *result = CopyRef(CFArrayRef, matches);
    return 0;
}

SEC OSStatus SecACLCopyContents(SecACLRef acl, CFArrayRef *apps, CFStringRef *label, SecKeychainPromptSelector *flags) {
    *apps = CopyRef(CFArrayRef, Obj(acl)[@"apps"]);
    *label = CopyRef(CFStringRef, Obj(acl)[@"label"]);
    *flags = (SecKeychainPromptSelector)[Obj(acl)[@"flags"] unsignedIntValue];
    return 0;
}

SEC OSStatus SecACLSetContents(SecACLRef acl, CFArrayRef apps, CFStringRef label, SecKeychainPromptSelector flags) {
    NSMutableDictionary *values = Obj(acl);
    values[@"apps"] = Obj(apps);
    values[@"label"] = Obj(label);
    values[@"flags"] = @(flags);
    return 0;
}

SEC OSStatus SecACLCopySimpleContents(SecACLRef acl, CFArrayRef *apps, CFStringRef *label,
                                      CSSM_ACL_KEYCHAIN_PROMPT_SELECTOR *prompt) {
    SecKeychainPromptSelector flags;
    OSStatus status = SecACLCopyContents(acl, apps, label, &flags);
    prompt->version = CSSM_ACL_KEYCHAIN_PROMPT_CURRENT_VERSION;
    prompt->flags = flags;
    return status;
}

SEC OSStatus SecACLSetSimpleContents(SecACLRef acl, CFArrayRef apps, CFStringRef label,
                                     const CSSM_ACL_KEYCHAIN_PROMPT_SELECTOR *prompt) {
    return SecACLSetContents(acl, apps, label, prompt->flags);
}

SEC OSStatus SecACLGetAuthorizations(SecACLRef acl, CSSM_ACL_AUTHORIZATION_TAG *tags, uint32 *count) {
    NSArray *values = Obj(acl)[@"tags"];
    uint32 max = *count;
    *count = (uint32)values.count;
    if (max < *count) {
        return errSecBufferTooSmall;
    }
    for (unsigned i = 0; i < *count; i++) {
        tags[i] = [values[i] unsignedIntValue];
    }
    return 0;
}

SEC OSStatus SecACLRemove(SecACLRef acl) {
    [Obj(acl) setObject:@[] forKey:@"tags"];
    [Obj(acl) setObject:@[] forKey:@"apps"];
    return 0;
}

SEC OSStatus SecKeychainItemCopyAccess(SecKeychainItemRef item, SecAccessRef *out) {
    return itemRead(Obj(item), false, ^OSStatus(NSMutableDictionary *record) {
        *out = CopyRef(SecAccessRef, record[@"access"] ?: itemAccess(@"", nil));
        return 0;
    });
}

SEC OSStatus SecKeychainItemSetAccess(SecKeychainItemRef item, SecAccessRef access) {
    return itemRead(Obj(item), true, ^OSStatus(NSMutableDictionary *record) {
        record[@"access"] = Obj(access);
        return 0;
    });
}
