#import "store.h"
#include <libproc.h>
#include <mach-o/dyld.h>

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

SEC CFTypeID SecTrustedApplicationGetTypeID(void) {
    return CFDictionaryGetTypeID();
}

SEC CFTypeID SecAccessGetTypeID(void) {
    return CFArrayGetTypeID();
}

SEC CFTypeID SecACLGetTypeID(void) {
    return CFDictionaryGetTypeID();
}

static bool isAdhocSigned(SecStaticCodeRef code) {
    CFDictionaryRef info = NULL;
    if (SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &info)) {
        return false;
    }
    uint32_t flags = [Obj(info)[Obj(kSecCodeInfoFlags)] unsignedIntValue];
    CFRelease(info);
    return (flags & kSecCodeSignatureAdhoc) != 0;
}

SEC OSStatus SecTrustedApplicationCreateFromPath(const char *path, SecTrustedApplicationRef *app) {
    if (!app) {
        return errSecParam;
    }
    NSString *name = path ? @(path) : guestExecutable(getpid());
    if (name && !name.isAbsolutePath) {
        name = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:name]
                   .stringByStandardizingPath;
    }
    if (!name || access(name.fileSystemRepresentation, X_OK)) {
        return errSecCSNoSuchCode;
    }
    NSMutableDictionary *record = [@{@"path" : name} mutableCopy];
    SecStaticCodeRef code = NULL;
    if (!staticCode(name, &code)) {
        if (!isAdhocSigned(code)) {
            SecRequirementRef req = NULL;
            if (!SecCodeCopyDesignatedRequirement(code, 0, &req)) {
                CFDataRef data = NULL;
                if (!SecRequirementCopyData(req, 0, &data)) {
                    record[@"requirement"] = CFBridgingRelease(data);
                }
                CFRelease(req);
            }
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
        NSString *expected = Obj(app)[@"path"];
        if (!name || !expected) {
            return errSecCSReqFailed;
        }
        NSString *resolved = name.stringByResolvingSymlinksInPath;
        if ([resolved isEqual:expected.stringByResolvingSymlinksInPath]) {
            return 0;
        }
        NSString *bundleExecutable = [NSBundle bundleWithPath:expected].executablePath.stringByResolvingSymlinksInPath;
        return bundleExecutable && [resolved isEqual:bundleExecutable] ? 0 : errSecCSReqFailed;
    }
    SecStaticCodeRef code = NULL;
    status = staticCode(name, &code);
    if (!status) {
        status = SecStaticCodeCheckValidity(code, kSecCSBasicValidateOnly, req);
        CFRelease(code);
    }
    CFRelease(req);
    return status;
}

static NSString *hexLower(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

static NSData *dataFromHex(NSString *hex) {
    if (![hex isKindOfClass:NSString.class] || (hex.length & 1)) {
        return nil;
    }
    const char *utf8 = hex.UTF8String;
    if (!utf8) {
        return nil;
    }
    size_t len = strlen(utf8);
    if (len & 1) {
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithLength:len / 2];
    uint8_t *dst = out.mutableBytes;
    for (size_t i = 0; i < len; i += 2) {
        char pair[3] = {utf8[i], utf8[i + 1], '\0'};
        char *end = NULL;
        unsigned long byte = strtoul(pair, &end, 16);
        if (end != pair + 2) {
            return nil;
        }
        dst[i / 2] = (uint8_t)byte;
    }
    return out;
}

static NSString *encodePartitionList(NSArray<NSString *> *partitions) {
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:@{@"Partitions" : partitions ?: @[]}
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:NULL];
    return xml ? hexLower(xml) : @"";
}

static NSArray<NSString *> *decodePartitionList(NSString *label, bool *valid) {
    *valid = false;
    NSData *xml = dataFromHex(label);
    if (!xml.length) {
        return nil;
    }
    id plist = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:NULL];
    if (![plist isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    id partitions = plist[@"Partitions"];
    if (![partitions isKindOfClass:NSArray.class]) {
        return nil;
    }
    for (id item in partitions) {
        if (![item isKindOfClass:NSString.class]) {
            return nil;
        }
    }
    *valid = true;
    return partitions;
}

static NSString *callerPartitionID(void) {
    NSString *path = guestExecutable(getpid());
    SecStaticCodeRef code = NULL;
    if (!path || staticCode(path, &code)) {
        return @"unsigned:";
    }
    CFDictionaryRef rawInfo = NULL;
    OSStatus infoStatus = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &rawInfo);
    NSDictionary *info = CFBridgingRelease(rawInfo);
    if (infoStatus || !info) {
        CFRelease(code);
        return @"unsigned:";
    }
    uint32_t flags = [info[Obj(kSecCodeInfoFlags)] unsignedIntValue];
    NSString *identifier = info[Obj(kSecCodeInfoIdentifier)];

    SecRequirementRef appleReq = NULL;
    bool appleSigned = false;
    if (!SecRequirementCreateWithString(CFSTR("anchor apple"), 0, &appleReq)) {
        appleSigned = !SecStaticCodeCheckValidity(code, kSecCSBasicValidateOnly, appleReq);
        CFRelease(appleReq);
    }
    CFRelease(code);

    if (appleSigned) {
        return [identifier isEqual:@"com.apple.security"] ? @"apple-tool:" : @"apple:";
    }
    if (flags & kSecCodeSignatureAdhoc) {
        NSString *resolved = path.stringByResolvingSymlinksInPath;
        if ([resolved isEqual:@"/usr/bin/security"]) {
            return @"apple-tool:";
        }
        for (NSString *prefix in @[ @"/usr/bin/", @"/usr/sbin/", @"/bin/", @"/sbin/", @"/usr/libexec/", @"/System/" ]) {
            if ([resolved hasPrefix:prefix]) {
                return @"apple:";
            }
        }
    }
    NSString *team = info[Obj(kSecCodeInfoTeamIdentifier)];
    if ([team isKindOfClass:NSString.class] && team.length) {
        return [@"teamid:" stringByAppendingString:team];
    }
    NSData *cdhash = info[Obj(kSecCodeInfoUnique)];
    if ([cdhash isKindOfClass:NSData.class] && cdhash.length) {
        return [@"cdhash:" stringByAppendingString:hexLower(cdhash)];
    }
    return @"unsigned:";
}

static NSMutableDictionary *aclEntry(NSString *label, NSArray *tags, NSArray *apps) {
    NSMutableDictionary *acl = [@{@"label" : label ?: @"", @"flags" : @0, @"tags" : [tags copy]} mutableCopy];
    if (apps) {
        acl[@"apps"] = [apps mutableCopy];
    }
    return acl;
}

static NSMutableDictionary *partitionACLEntry(NSArray<NSString *> *partitions) {
    return aclEntry(encodePartitionList(partitions), @[ @(CSSM_ACL_AUTHORIZATION_PARTITION_ID) ], @[]);
}

static bool hasPartitionACL(NSArray *access) {
    for (NSDictionary *acl in access) {
        if ([acl[@"tags"] containsObject:@(CSSM_ACL_AUTHORIZATION_PARTITION_ID)]) {
            return true;
        }
    }
    return false;
}

id itemAccess(NSString *label, NSArray *apps) {
    NSArray *limited = @[
        @(CSSM_ACL_AUTHORIZATION_DECRYPT), @(CSSM_ACL_AUTHORIZATION_DERIVE), @(CSSM_ACL_AUTHORIZATION_EXPORT_CLEAR),
        @(CSSM_ACL_AUTHORIZATION_EXPORT_WRAPPED), @(CSSM_ACL_AUTHORIZATION_MAC), @(CSSM_ACL_AUTHORIZATION_SIGN)
    ];
    return [@[
        aclEntry(label, limited, apps),
        aclEntry(label, @[ @(CSSM_ACL_AUTHORIZATION_ENCRYPT) ], nil),
        aclEntry(label, @[ @(CSSM_ACL_AUTHORIZATION_CHANGE_ACL) ], apps ? @[] : nil),
        partitionACLEntry(@[]),
    ] mutableCopy];
}

// Items created before the entries of makeStandard have a single one, whose programs with ad hoc signatures are pinned
// to their hash.
void upgradeAccess(NSMutableDictionary *record) {
    NSArray *access = record[@"access"];
    if (![access isKindOfClass:NSArray.class]) {
        return;
    }
    if (access.count == 1) {
        NSDictionary *acl = access.firstObject;
        for (NSMutableDictionary *app in acl[@"apps"]) {
            SecRequirementRef req = NULL;
            if (SecTrustedApplicationCopyRequirement(Ref(SecTrustedApplicationRef, app), &req) || !req) {
                continue;
            }
            CFStringRef text = NULL;
            SecRequirementCopyString(req, 0, &text);
            CFRelease(req);
            if ([CFBridgingRelease(text) hasPrefix:@"cdhash "]) {
                [app removeObjectForKey:@"requirement"];
            }
        }
        NSMutableArray *upgraded = itemAccess(acl[@"label"], acl[@"apps"]);
        upgraded.firstObject[@"flags"] = acl[@"flags"];
        record[@"access"] = upgraded;
        return;
    }
    if (access.count > 0 && !hasPartitionACL(access)) {
        NSMutableArray *upgraded = [access mutableCopy];
        [upgraded addObject:partitionACLEntry(@[])];
        record[@"access"] = upgraded;
    }
}

static NSMutableDictionary *copyACLEntry(NSDictionary *acl) {
    NSMutableDictionary *copy = [@{
        @"label" : [acl[@"label"] copy] ?: @"",
        @"flags" : acl[@"flags"] ?: @0,
        @"tags" : [acl[@"tags"] copy] ?: @[],
    } mutableCopy];
    if (acl[@"apps"]) {
        NSMutableArray *apps = [NSMutableArray arrayWithCapacity:[acl[@"apps"] count]];
        for (NSDictionary *app in acl[@"apps"]) {
            [apps addObject:[app mutableCopy]];
        }
        copy[@"apps"] = apps;
    }
    return copy;
}

id updatedAccess(NSArray *existing, id replacement, bool allowPartitionChange) {
    NSMutableArray *result = [NSMutableArray array];
    NSDictionary *existingPartition = nil;
    for (NSDictionary *acl in existing) {
        if ([acl[@"tags"] containsObject:@(CSSM_ACL_AUTHORIZATION_PARTITION_ID)]) {
            existingPartition = acl;
            break;
        }
    }
    for (NSDictionary *acl in replacement) {
        bool isPartition = [acl[@"tags"] containsObject:@(CSSM_ACL_AUTHORIZATION_PARTITION_ID)];
        if (isPartition && !allowPartitionChange) {
            continue;
        }
        [result addObject:copyACLEntry(acl)];
    }
    if (!allowPartitionChange && existingPartition) {
        [result addObject:copyACLEntry(existingPartition)];
    } else if (!hasPartitionACL(result)) {
        [result addObject:partitionACLEntry(@[])];
    }
    return result;
}

static bool requiresPartitionCheck(CSSM_ACL_AUTHORIZATION_TAG action) {
    switch (action) {
    case CSSM_ACL_AUTHORIZATION_CHANGE_ACL:
    case CSSM_ACL_AUTHORIZATION_DECRYPT:
    case CSSM_ACL_AUTHORIZATION_DERIVE:
    case CSSM_ACL_AUTHORIZATION_EXPORT_CLEAR:
    case CSSM_ACL_AUTHORIZATION_EXPORT_WRAPPED:
    case CSSM_ACL_AUTHORIZATION_GENKEY:
    case CSSM_ACL_AUTHORIZATION_IMPORT_CLEAR:
    case CSSM_ACL_AUTHORIZATION_IMPORT_WRAPPED:
    case CSSM_ACL_AUTHORIZATION_MAC:
    case CSSM_ACL_AUTHORIZATION_SIGN:
        return true;
    default:
        return false;
    }
}

static bool partitionAuthorized(NSArray *access, CSSM_ACL_AUTHORIZATION_TAG action) {
    if (!requiresPartitionCheck(action)) {
        return true;
    }
    for (NSDictionary *acl in access) {
        if (![acl[@"tags"] containsObject:@(CSSM_ACL_AUTHORIZATION_PARTITION_ID)]) {
            continue;
        }
        bool valid = false;
        NSArray<NSString *> *partitions = decodePartitionList(acl[@"label"], &valid);
        if (!valid) {
            return false;
        }
        if (partitions.count > 0 && ![partitions containsObject:callerPartitionID()]) {
            return false;
        }
    }
    return true;
}

bool itemAuthorized(NSDictionary *record, CSSM_ACL_AUTHORIZATION_TAG action) {
    NSArray *access = record[@"access"];
    if (!access) {
        return true;
    }
    bool allowed = false;
    for (NSDictionary *acl in access) {
        NSArray *tags = acl[@"tags"];
        if (![tags containsObject:@(action)] && ![tags containsObject:@(CSSM_ACL_AUTHORIZATION_ANY)]) {
            continue;
        }
        if ([acl[@"flags"] unsignedIntValue] & kSecKeychainPromptRequirePassphase) {
            continue;
        }
        if (!acl[@"apps"]) {
            allowed = true;
            break;
        }
        for (id app in acl[@"apps"]) {
            if (!SecTrustedApplicationValidateWithPath(Ref(SecTrustedApplicationRef, app), NULL)) {
                allowed = true;
                break;
            }
        }
        if (allowed) {
            break;
        }
    }
    return allowed && partitionAuthorized(access, action);
}

SEC OSStatus SecAccessCreate(CFStringRef description, CFArrayRef apps, SecAccessRef *result) {
    if (!result) {
        return errSecParam;
    }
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
    if (apps) {
        *apps = CopyRef(CFArrayRef, Obj(acl)[@"apps"]);
    }
    if (label) {
        *label = CopyRef(CFStringRef, Obj(acl)[@"label"]);
    }
    if (flags) {
        *flags = (SecKeychainPromptSelector)[Obj(acl)[@"flags"] unsignedIntValue];
    }
    return 0;
}

SEC OSStatus SecACLSetContents(SecACLRef acl, CFArrayRef apps, CFStringRef label, SecKeychainPromptSelector flags) {
    NSMutableDictionary *values = Obj(acl);
    values[@"apps"] = apps ? [Obj(apps) mutableCopy] : nil;
    values[@"label"] = label ? [Obj(label) copy] : @"";
    values[@"flags"] = @(flags);
    return 0;
}

SEC OSStatus SecACLCopySimpleContents(SecACLRef acl, CFArrayRef *apps, CFStringRef *label,
                                      CSSM_ACL_KEYCHAIN_PROMPT_SELECTOR *prompt) {
    SecKeychainPromptSelector flags = 0;
    OSStatus status = SecACLCopyContents(acl, apps, label, &flags);
    if (prompt) {
        prompt->version = CSSM_ACL_KEYCHAIN_PROMPT_CURRENT_VERSION;
        prompt->flags = flags;
    }
    return status;
}

SEC OSStatus SecACLSetSimpleContents(SecACLRef acl, CFArrayRef apps, CFStringRef label,
                                     const CSSM_ACL_KEYCHAIN_PROMPT_SELECTOR *prompt) {
    return SecACLSetContents(acl, apps, label, prompt ? prompt->flags : 0);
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
    if (!item || !out) {
        return errSecParam;
    }
    return itemRead(Obj(item), false, ^OSStatus(NSMutableDictionary *record) {
        if ([record[@"class"] unsignedIntValue] == kSecCertificateItemClass) {
            return errSecNoAccessForItem;
        }
        upgradeAccess(record);
        *out = CopyRef(SecAccessRef, record[@"access"] ?: itemAccess(@"", nil));
        return 0;
    });
}

SEC OSStatus SecKeychainItemSetAccess(SecKeychainItemRef item, SecAccessRef access) {
    if (!item || !access) {
        return errSecParam;
    }
    return itemRead(Obj(item), true, ^OSStatus(NSMutableDictionary *record) {
        if ([record[@"class"] unsignedIntValue] == kSecCertificateItemClass) {
            return errSecNoAccessForItem;
        }
        if (!itemAuthorized(record, CSSM_ACL_AUTHORIZATION_CHANGE_ACL)) {
            return errSecAuthFailed;
        }
        record[@"access"] = updatedAccess(record[@"access"], Obj(access), false);
        return 0;
    });
}

SEC OSStatus SecKeychainItemSetAccessWithPassword(SecKeychainItemRef item, SecAccessRef access, UInt32 length,
                                                  const void *password) {
    if (!item || !access || (length && !password)) {
        return errSecParam;
    }
    SecKeychainRef chain = NULL;
    OSStatus status = SecKeychainItemCopyKeychain(item, &chain);
    if (status) {
        return status;
    }
    status = SecKeychainUnlock(chain, length, password, true);
    CFRelease(chain);
    if (status) {
        return status;
    }
    return itemRead(Obj(item), true, ^OSStatus(NSMutableDictionary *record) {
        if ([record[@"class"] unsignedIntValue] == kSecCertificateItemClass) {
            return errSecNoAccessForItem;
        }
        record[@"access"] = updatedAccess(record[@"access"], Obj(access), true);
        return 0;
    });
}
