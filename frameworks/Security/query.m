#import "store.h"
#import <Security/SecIdentitySearch.h>

SEC const CFStringRef kSecAttrAccess = CFSTR("acls");
SEC const CFStringRef kSecUseKeychain = CFSTR("u_Keychain");
SEC const CFStringRef kSecAttrKeyTypeAES = CFSTR("2147483649");
SEC const CFStringRef kSecMatchSubjectWholeString = CFSTR("m_SubjectWholeString");
SEC const CFStringRef kSecMatchSearchList = CFSTR("m_SearchList");
SEC const CFStringRef kSecIdentityDomainDefault = CFSTR("com.apple.systemdefault");
SEC const CFStringRef kSecIdentityDomainKerberosKDC = CFSTR("com.apple.kerberos.kdc");

static NSData *binary(id value, NSString *key) {
    if ([value isKindOfClass:NSData.class]) {
        return value;
    }
    if ([value isKindOfClass:NSString.class]) {
        NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
        if ([key isEqual:@"ptcl"] && data.length == 4) {
            uint32_t code;
            memcpy(&code, data.bytes, 4);
            code = ntohl(code);
            return [NSData dataWithBytes:&code length:4];
        }
        return data;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        uint32_t number = [value unsignedIntValue];
        return [NSData dataWithBytes:&number length:[key isEqual:@"port"] ? 2 : 4];
    }
    return nil;
}

static NSDictionary *attributes(NSDictionary *query) {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    for (NSString *key in query) {
        if (key.length != 4 || [key isEqual:@"acls"] || [key isEqual:@"pdmn"] || [key isEqual:@"sync"] ||
            [key isEqual:@"accc"] || [key isEqual:@"nleg"]) {
            continue;
        }
        attributes[key] = binary(query[key], key);
    }
    return attributes;
}

static NSDictionary *publicAttributes(NSDictionary *record) {
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    unsigned kind = [record[@"class"] unsignedIntValue];
    bool keyItem =
        kind == kSecPrivateKeyItemClass || kind == kSecPublicKeyItemClass || kind == kSecSymmetricKeyItemClass;
    for (NSString *key in record[@"attrs"]) {
        if (key.length != 4) {
            continue;
        }
        NSData *data = record[@"attrs"][key];
        if ([key isEqual:@"port"] || (!keyItem && [key isEqual:@"type"]) || [key isEqual:@"crtr"]) {
            uint32_t n = 0;
            [data getBytes:&n length:MIN(data.length, sizeof(n))];
            values[key] = @(n);
        } else if ([key isEqual:@"ptcl"] && data.length == 4) {
            uint32_t code;
            memcpy(&code, data.bytes, 4);
            code = htonl(code);
            values[key] = [[NSString alloc] initWithBytes:&code length:4 encoding:NSASCIIStringEncoding];
        } else if ([@[ @"gena", @"atag", @"klbl", @"issr", @"slnr", @"subj" ] containsObject:key]) {
            values[key] = data;
        } else {
            values[key] = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: data;
        }
    }
    values[@"cdat"] = record[@"created"];
    values[@"mdat"] = record[@"modified"];
    return values;
}

static SecItemClass itemClass(id name) {
    if ([name isEqual:Obj(kSecClassGenericPassword)]) {
        return kSecGenericPasswordItemClass;
    }
    if ([name isEqual:Obj(kSecClassInternetPassword)]) {
        return kSecInternetPasswordItemClass;
    }
    if ([name isEqual:Obj(kSecClassCertificate)] || [name isEqual:Obj(kSecClassIdentity)]) {
        return kSecCertificateItemClass;
    }
    return 0;
}

static CFTypeRef searchList(NSDictionary *query) {
    return Ref(CFTypeRef, query[Obj(kSecMatchSearchList)] ?: query[Obj(kSecUseKeychain)]);
}

static OSStatus queryItems(NSDictionary *query, NSMutableArray *refs) {
    id target = query[Obj(kSecValueRef)];
    if (target) {
        [refs addObject:target];
        return 0;
    }
    if (query[Obj(kSecMatchItemList)]) {
        NSArray *items = query[Obj(kSecMatchItemList)];
        if (![items isKindOfClass:NSArray.class]) {
            return errSecParam;
        }
        [refs addObjectsFromArray:items];
        return refs.count ? 0 : errSecItemNotFound;
    }
    if (query[Obj(kSecValuePersistentRef)]) {
        NSDictionary *ref = decodeStore(query[Obj(kSecValuePersistentRef)]);
        if (!ref[@"identifier"] || !ref[@"keychain"]) {
            return errSecItemNotFound;
        }
        [refs addObject:ref];
        return 0;
    }
    id name = query[Obj(kSecClass)];
    NSDictionary *attrs = attributes(query);
    NSMutableArray *found = [NSMutableArray array];
    SecItemClass type = itemClass(name);
    if (!type && ![name isEqual:Obj(kSecClassKey)]) {
        return errSecParam;
    }
    OSStatus status = itemSearch(searchList(query), type, attrs, found);
    if (status) {
        return status;
    }
    for (NSDictionary *ref in found) {
        __block id certificate;
        status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
            if ([name isEqual:Obj(kSecClassIdentity)]) {
                certificate = itemObject(record);
            }
            unsigned kind = [record[@"class"] unsignedIntValue];
            if (!type && kind != kSecPrivateKeyItemClass && kind != kSecPublicKeyItemClass &&
                kind != kSecSymmetricKeyItemClass) {
                return errSecItemNotFound;
            }
            NSString *whole = query[Obj(kSecMatchSubjectWholeString)], *part = query[Obj(kSecMatchSubjectContains)];
            if (whole || part) {
                NSString *label = publicAttributes(record)[@"labl"];
                if (!label || (whole && ![label isEqual:whole]) || (part && ![label containsString:part])) {
                    return errSecItemNotFound;
                }
            }
            return 0;
        });
        if (!status && [name isEqual:Obj(kSecClassIdentity)]) {
            SecIdentityRef identity = NULL;
            if (!certificate ||
                SecIdentityCreateWithCertificate(searchList(query), Ref(SecCertificateRef, certificate), &identity)) {
                continue;
            }
            CFRelease(identity);
        }
        if (!status) {
            [refs addObject:ref];
        }
    }
    return refs.count ? 0 : errSecItemNotFound;
}

extern const CFStringRef kSecAttrCanSignRecover;
extern const CFStringRef kSecAttrCanVerifyRecover;
extern CFDataRef SecCertificateCopyPublicKeySHA1Digest(SecCertificateRef);

static NSDictionary *keyOperations(void) {
    return @{
        Obj(kSecAttrCanSign) : @(CSSM_KEYUSE_SIGN),
        Obj(kSecAttrCanVerify) : @(CSSM_KEYUSE_VERIFY),
        Obj(kSecAttrCanDecrypt) : @(CSSM_KEYUSE_DECRYPT),
        Obj(kSecAttrCanEncrypt) : @(CSSM_KEYUSE_ENCRYPT),
        Obj(kSecAttrCanWrap) : @(CSSM_KEYUSE_WRAP),
        Obj(kSecAttrCanUnwrap) : @(CSSM_KEYUSE_UNWRAP),
        Obj(kSecAttrCanSignRecover) : @(CSSM_KEYUSE_SIGN_RECOVER),
        Obj(kSecAttrCanVerifyRecover) : @(CSSM_KEYUSE_VERIFY_RECOVER),
        Obj(kSecAttrCanDerive) : @(CSSM_KEYUSE_DERIVE)
    };
}

static OSStatus queryResult(NSDictionary *query, id ref, id *result) {
    __block id value;
    __block NSDictionary *attrs;
    __block NSData *data;
    OSStatus status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
        if (!itemAuthorized(record)) {
            return errSecAuthFailed;
        }
        if ([query[Obj(kSecClass)] isEqual:Obj(kSecClassIdentity)] &&
            [record[@"class"] unsignedIntValue] != kSecCertificateItemClass) {
            return errSecItemNotFound;
        }
        value = itemObject(record) ?: ref;
        if (value == ref && [record[@"class"] unsignedIntValue] == kSecCertificateItemClass) {
            return errSecDecode;
        }
        attrs = publicAttributes(record);
        if ([query[Obj(kSecReturnAttributes)] boolValue] && CFGetTypeID(Ref(CFTypeRef, value)) == SecKeyGetTypeID()) {
            NSMutableDictionary *keyAttrs =
                [CFBridgingRelease(SecKeyCopyAttributes(Ref(SecKeyRef, value))) mutableCopy];
            [keyAttrs removeObjectForKey:Obj(kSecValueData)];
            if (record[@"attrs"][@"usage"]) {
                CSSM_KEYUSE usage;
                [record[@"attrs"][@"usage"] getBytes:&usage length:sizeof(usage)];
                NSDictionary *ops = keyOperations();
                for (id op in ops) {
                    if (!(usage & (CSSM_KEYUSE_ANY | [ops[op] unsignedIntValue]))) {
                        keyAttrs[op] = @NO;
                    }
                }
            }
            [keyAttrs addEntriesFromDictionary:attrs];
            attrs = keyAttrs;
        }
        data = record[@"data"];
        return 0;
    });
    if (status) {
        return status;
    }
    if ([query[Obj(kSecClass)] isEqual:Obj(kSecClassIdentity)]) {
        SecIdentityRef identity = NULL;
        status = SecIdentityCreateWithCertificate(searchList(query), Ref(SecCertificateRef, value), &identity);
        if (status) {
            return status;
        }
        value = CFBridgingRelease(identity);
    }
    bool returnRef = [query[Obj(kSecReturnRef)] boolValue];
    bool returnData = [query[Obj(kSecReturnData)] boolValue];
    bool returnAttrs = [query[Obj(kSecReturnAttributes)] boolValue];
    bool persistent = [query[Obj(kSecReturnPersistentRef)] boolValue];
    NSMutableDictionary *values = returnAttrs ? [attrs mutableCopy] : [NSMutableDictionary dictionary];
    if (returnRef) {
        values[Obj(kSecValueRef)] = value;
    }
    if (returnData) {
        values[Obj(kSecValueData)] = data;
    }
    if (persistent) {
        CFDataRef bytes = NULL;
        status = SecKeychainItemCreatePersistentReference(Ref(SecKeychainItemRef, ref), &bytes);
        if (status) {
            return status;
        }
        values[Obj(kSecValuePersistentRef)] = CFBridgingRelease(bytes);
    }
    *result = !returnAttrs && values.count == 1 ? values.allValues.firstObject : values;
    return 0;
}

SEC OSStatus SecItemCopyMatching(CFDictionaryRef input, CFTypeRef *out) {
    NSDictionary *query = Obj(input);
    NSMutableArray *refs = [NSMutableArray array];
    OSStatus status = queryItems(query, refs);
    if (status) {
        return status;
    }
    id limit = query[Obj(kSecMatchLimit)];
    bool all = [limit isEqual:Obj(kSecMatchLimitAll)] || [limit isKindOfClass:NSNumber.class];
    NSMutableArray *values = [NSMutableArray array];
    for (id ref in refs) {
        id value;
        status = queryResult(query, ref, &value);
        if (status == errSecItemNotFound) {
            continue;
        }
        if (status) {
            return status;
        }
        [values addObject:value];
        if (!all || ([limit isKindOfClass:NSNumber.class] && values.count >= [limit unsignedIntegerValue])) {
            break;
        }
    }
    if (!values.count) {
        return errSecItemNotFound;
    }
    if (out) {
        *out = CopyRef(CFTypeRef, all ? values : values.firstObject);
    }
    return 0;
}

SEC OSStatus SecItemAdd(CFDictionaryRef input, CFTypeRef *out) {
    NSDictionary *query = Obj(input);
    if (query[Obj(kSecAttrAccessControl)]) {
        return errSecParam;
    }
    if (query[Obj(kSecValueData)] && ![query[Obj(kSecValueData)] isKindOfClass:NSData.class]) {
        return errSecParam;
    }
    NSString *path = keychainPath(Ref(SecKeychainRef, query[Obj(kSecUseKeychain)]));
    NSDictionary *ref;
    OSStatus status;
    id acl = query[Obj(kSecAttrAccess)];
    if (query[Obj(kSecValueRef)]) {
        status = addSecurityObject(path, query[Obj(kSecValueRef)], acl, &ref);
    } else {
        SecItemClass type = itemClass(query[Obj(kSecClass)]);
        if (!type && [query[Obj(kSecClass)] isEqual:Obj(kSecClassKey)]) {
            type = kSecSymmetricKeyItemClass;
        }
        if (!type) {
            return errSecParam;
        }
        NSData *data = query[Obj(kSecValueData)] ?: NSData.data;
        if (type == kSecCertificateItemClass) {
            id cert = CFBridgingRelease(certificateFromData(data));
            if (!cert || [query[Obj(kSecClass)] isEqual:Obj(kSecClassIdentity)]) {
                return errSecParam;
            }
            status = addSecurityObject(path, cert, acl, &ref);
        } else {
            status = itemAdd(path, type, attributes(query), data, acl, &ref);
        }
    }
    if (status || !out) {
        return status;
    }
    if (!query[Obj(kSecReturnRef)] && !query[Obj(kSecReturnData)] && !query[Obj(kSecReturnAttributes)] &&
        !query[Obj(kSecReturnPersistentRef)]) {
        *out = NULL;
        return 0;
    }
    id value;
    status = queryResult(query, ref, &value);
    if (!status) {
        *out = CopyRef(CFTypeRef, value);
    }
    return status;
}

SEC OSStatus SecItemUpdate(CFDictionaryRef input, CFDictionaryRef updates) {
    NSMutableArray *refs = [NSMutableArray array];
    OSStatus status = queryItems(Obj(input), refs);
    if (status) {
        return status;
    }
    NSDictionary *changes = Obj(updates);
    if (changes[Obj(kSecAttrAccessControl)] ||
        (changes[Obj(kSecValueData)] && ![changes[Obj(kSecValueData)] isKindOfClass:NSData.class])) {
        return errSecParam;
    }
    for (id ref in refs) {
        status = itemRead(ref, true, ^OSStatus(NSMutableDictionary *record) {
            [record[@"attrs"] addEntriesFromDictionary:attributes(changes)];
            if (changes[Obj(kSecValueData)]) {
                record[@"data"] = changes[Obj(kSecValueData)];
            }
            if (changes[Obj(kSecAttrAccess)]) {
                record[@"access"] = changes[Obj(kSecAttrAccess)];
            }
            return 0;
        });
        if (status) {
            break;
        }
    }
    return status;
}

SEC OSStatus SecItemDelete(CFDictionaryRef input) {
    NSMutableArray *refs = [NSMutableArray array];
    OSStatus status = queryItems(Obj(input), refs);
    if (status) {
        return status;
    }
    for (id ref in refs) {
        status = SecKeychainItemDelete(Ref(SecKeychainItemRef, ref));
        if (status) {
            break;
        }
    }
    return status;
}

SEC OSStatus SecKeychainItemSetAccessWithPassword(SecKeychainItemRef item, SecAccessRef access, UInt32 length,
                                                  const void *password) {
    SecKeychainRef chain = NULL;
    OSStatus status = SecKeychainItemCopyKeychain(item, &chain);
    if (status) {
        return status;
    }
    status = SecKeychainUnlock(chain, length, password, true);
    CFRelease(chain);
    return status ?: SecKeychainItemSetAccess(item, access);
}

SEC OSStatus SecKeychainItemSetExtendedAttribute(SecKeychainItemRef item, CFStringRef name, CFDataRef data) {
    return itemRead(Obj(item), true, ^OSStatus(NSMutableDictionary *record) {
        if (!record[@"extended"]) {
            record[@"extended"] = [NSMutableDictionary dictionary];
        }
        record[@"extended"][Obj(name)] = Obj(data);
        return 0;
    });
}

static NSData *publicKeyHash(id certificate) {
    return CFBridgingRelease(SecCertificateCopyPublicKeySHA1Digest(Ref(SecCertificateRef, certificate)));
}

SEC OSStatus SecIdentityCreateWithCertificate(CFTypeRef refs, SecCertificateRef cert, SecIdentityRef *out) {
    if (!cert || !out) {
        return errSecParam;
    }
    NSData *hash = publicKeyHash(Obj(cert));
    if (!hash.length) {
        return errSecItemNotFound;
    }
    NSMutableArray *keys = [NSMutableArray array];
    OSStatus status = itemSearch(refs, kSecPrivateKeyItemClass, @{@"klbl" : hash}, keys);
    if (status) {
        return status;
    }
    for (id ref in keys) {
        status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
            if (!itemAuthorized(record)) {
                return errSecAuthFailed;
            }
            id key = itemObject(record);
            if (!key) {
                return errSecDecode;
            }
            *out = SecIdentityCreate(NULL, cert, Ref(SecKeyRef, key));
            return *out ? 0 : errSecItemNotFound;
        });
        if (!status) {
            return 0;
        }
    }
    return errSecItemNotFound;
}

extern CFArrayRef copyPolicyIdentities(CFTypeRef, CFArrayRef, SecPolicyRef, CFStringRef, bool) CF_RETURNS_RETAINED;

static BOOL matchesUsage(NSDictionary *attrs, CSSM_KEYUSE usage) {
    NSDictionary *ops = keyOperations();
    for (id op in ops) {
        if ((usage & (CSSM_KEYUSE_ANY | [ops[op] unsignedIntValue])) && ![attrs[op] boolValue]) {
            return NO;
        }
    }
    return YES;
}

SEC OSStatus SecIdentitySearchCreateWithPolicy(SecPolicyRef policy, CFStringRef name, uint32 usage, CFTypeRef refs,
                                               Boolean valid, SecIdentitySearchRef *out) {
    if (!out) {
        return errSecParam;
    }
    NSMutableArray *certs = [NSMutableArray array], *keys = [NSMutableArray array];
    OSStatus status = itemSearch(refs, kSecCertificateItemClass, @{}, certs);
    if (status && status != errSecItemNotFound) {
        return status;
    }
    status = itemSearch(refs, kSecPrivateKeyItemClass, @{}, keys);
    if (status && status != errSecItemNotFound) {
        return status;
    }

    NSDictionary *returnRef = @{Obj(kSecReturnRef) : @YES};
    NSMutableDictionary *byHash = [NSMutableDictionary dictionary];
    for (id ref in certs) {
        id cert;
        if (queryResult(returnRef, ref, &cert)) {
            continue;
        }
        NSData *hash = publicKeyHash(cert);
        if (!hash) {
            continue;
        }
        if (!byHash[hash]) {
            byHash[hash] = [NSMutableArray array];
        }
        [byHash[hash] addObject:cert];
    }
    NSDictionary *system =
        decodeStore(storeRead([storeDirectory(true) stringByAppendingPathComponent:@"identities.plist"]));
    for (id domain in @[ Obj(kSecIdentityDomainDefault), Obj(kSecIdentityDomainKerberosKDC) ]) {
        if (!system[domain]) {
            continue;
        }
        id cert = CFBridgingRelease(certificateFromData(system[domain]));
        NSData *hash = cert ? publicKeyHash(cert) : nil;
        if (hash) {
            [byHash removeObjectForKey:hash];
        }
    }
    NSMutableArray *candidates = [NSMutableArray array];
    NSDictionary *returnKey = @{Obj(kSecReturnRef) : @YES, Obj(kSecReturnAttributes) : @YES};
    for (id ref in keys) {
        id attrs;
        if (queryResult(returnKey, ref, &attrs) || !matchesUsage(attrs, usage)) {
            continue;
        }
        for (id cert in byHash[attrs[Obj(kSecAttrApplicationLabel)]]) {
            id identity = CFBridgingRelease(
                SecIdentityCreate(NULL, Ref(SecCertificateRef, cert), Ref(SecKeyRef, attrs[Obj(kSecValueRef)])));
            if (identity) {
                [candidates addObject:identity];
            }
        }
    }
    NSArray *matches = CFBridgingRelease(copyPolicyIdentities(refs, Ref(CFArrayRef, candidates), policy, name, valid));
    if (!matches) {
        return errSecAllocate;
    }
    *out = CopyRef(SecIdentitySearchRef, matches.objectEnumerator);
    return 0;
}

SEC OSStatus SecIdentitySearchCreate(CFTypeRef refs, CSSM_KEYUSE usage, SecIdentitySearchRef *out) {
    if (!out) {
        return errSecParam;
    }
    return SecIdentitySearchCreateWithPolicy(NULL, NULL, usage, refs, false, out);
}

SEC OSStatus SecIdentitySearchCopyNext(SecIdentitySearchRef search, SecIdentityRef *out) {
    id identity = [Obj(search) nextObject];
    if (!identity) {
        return errSecItemNotFound;
    }
    *out = CopyRef(SecIdentityRef, identity);
    return 0;
}

SEC OSStatus SecIdentityCopySystemIdentity(CFStringRef domain, SecIdentityRef *identity, CFStringRef *actual) {
    NSDictionary *prefs =
        decodeStore(storeRead([storeDirectory(true) stringByAppendingPathComponent:@"identities.plist"]));
    NSString *key = prefs[Obj(domain)] ? Obj(domain) : Obj(kSecIdentityDomainDefault);
    if (!prefs[key]) {
        return errSecItemNotFound;
    }
    SecCertificateRef cert = certificateFromData(prefs[key]);
    if (!cert) {
        return errSecDecode;
    }
    CFArrayRef list = NULL;
    OSStatus status = SecKeychainCopyDomainSearchList(kSecPreferencesDomainSystem, &list);
    if (!status) {
        status = SecIdentityCreateWithCertificate(list, cert, identity);
    }
    if (!status && actual) {
        *actual = CopyRef(CFStringRef, key);
    }
    CFRelease(cert);
    if (list) {
        CFRelease(list);
    }
    return status;
}

SEC OSStatus SecIdentitySetSystemIdentity(CFStringRef domain, SecIdentityRef identity) {
    if (geteuid()) {
        return errSecAuthFailed;
    }
    NSString *path = [storeDirectory(true) stringByAppendingPathComponent:@"identities.plist"];
    return storeLocked(path, ^OSStatus {
        NSMutableDictionary *prefs = decodeStore(storeRead(path)) ?: [NSMutableDictionary dictionary];
        if (identity) {
            SecCertificateRef cert = NULL;
            OSStatus status = SecIdentityCopyCertificate(identity, &cert);
            if (status) {
                return status;
            }
            prefs[Obj(domain)] = certificateData(cert);
            CFRelease(cert);
        } else {
            [prefs removeObjectForKey:Obj(domain)];
        }
        return storeWrite(path, encodeStore(prefs));
    });
}
