#import "store.h"

extern CFArrayRef _SecIdentityCopyPossiblePaths(CFStringRef, CFStringRef);
extern CFStringRef SecIdentityCopyPerAppNameForName(CFStringRef, CFStringRef);

static CFStringRef applicationIdentifier(void) {
    return Ref(CFStringRef, NSBundle.mainBundle.bundleIdentifier);
}

static NSMutableDictionary *preferenceAttributes(NSString *service, CSSM_KEYUSE usage) {
    FourCharCode type = 'iprf';
    NSMutableDictionary *attrs = [@{
        @"svce" : [service dataUsingEncoding:NSUTF8StringEncoding],
        @"type" : [NSData dataWithBytes:&type length:sizeof(type)]
    } mutableCopy];
    if (usage) {
        attrs[@"scrp"] = [NSData dataWithBytes:&usage length:sizeof(usage)];
    }
    return attrs;
}

SEC OSStatus SecIdentityCopyPreference(CFStringRef name, CSSM_KEYUSE usage, CFArrayRef issuers __unused,
                                       SecIdentityRef *out) {
    if (!name || !out) {
        return errSecParam;
    }
    NSArray *names = CFBridgingRelease(_SecIdentityCopyPossiblePaths(name, applicationIdentifier()));
    for (NSString *service in names) {
        NSMutableArray *items = [NSMutableArray array];
        OSStatus status = itemSearch(NULL, kSecGenericPasswordItemClass, preferenceAttributes(service, usage), items);
        if (status == errSecItemNotFound) {
            continue;
        }
        if (status) {
            return status;
        }
        __block NSData *persistent;
        status = itemRead(items.firstObject, false, ^OSStatus(NSMutableDictionary *record) {
            persistent = record[@"attrs"][@"gena"];
            return persistent ? 0 : errSecItemNotFound;
        });
        if (status) {
            continue;
        }
        NSDictionary *query = @{
            Obj(kSecClass) : Obj(kSecClassIdentity),
            Obj(kSecValuePersistentRef) : persistent,
            Obj(kSecReturnRef) : @YES
        };
        CFTypeRef result = NULL;
        status = SecItemCopyMatching(Ref(CFDictionaryRef, query), &result);
        if (!status) {
            *out = (SecIdentityRef)result;
            return 0;
        }
    }
    return errSecItemNotFound;
}

SEC OSStatus SecIdentitySetPreference(SecIdentityRef identity, CFStringRef name, CSSM_KEYUSE usage) {
    if (!name || !CFStringGetLength(name)) {
        return errSecParam;
    }
    NSString *service = CFBridgingRelease(SecIdentityCopyPerAppNameForName(name, applicationIdentifier()));
    if (!service) {
        return errSecAllocate;
    }
    NSMutableDictionary *attrs = preferenceAttributes(service, usage);
    NSMutableArray *items = [NSMutableArray array];
    OSStatus status = itemSearch(NULL, kSecGenericPasswordItemClass, attrs, items);
    if (status && status != errSecItemNotFound) {
        return status;
    }
    if (!identity) {
        for (id ref in items) {
            status = SecKeychainItemDelete(Ref(SecKeychainItemRef, ref));
            if (status) {
                return status;
            }
        }
        return 0;
    }

    SecCertificateRef cert = NULL;
    status = SecIdentityCopyCertificate(identity, &cert);
    if (status) {
        return status;
    }
    NSString *label = CFBridgingRelease(SecCertificateCopySubjectSummary(cert));
    CFDataRef persistent = NULL;
    status = SecKeychainItemCreatePersistentReference((SecKeychainItemRef)cert, &persistent);
    CFRelease(cert);
    if (status) {
        return status;
    }
    attrs[@"gena"] = CFBridgingRelease(persistent);
    attrs[@"labl"] = attrs[@"svce"];
    attrs[@"scrp"] = [NSData dataWithBytes:&usage length:sizeof(usage)];
    if (!label) {
        return errSecDataTooLarge;
    }
    if (usage) {
        label = [label stringByAppendingFormat:@" [key usage 0x%X]", usage];
    }
    attrs[@"acct"] = [[label stringByAppendingString:@" "] dataUsingEncoding:NSUTF8StringEncoding];
    if (items.count) {
        return itemRead(items.firstObject, true, ^OSStatus(NSMutableDictionary *record) {
            [record[@"attrs"] addEntriesFromDictionary:attrs];
            return 0;
        });
    }
    return itemAdd(keychainPath(NULL), kSecGenericPasswordItemClass, attrs, NSData.data, nil, NULL);
}
