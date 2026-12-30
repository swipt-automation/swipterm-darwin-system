#import "store.h"
#import <Security/SecIdentitySearch.h>

SEC const CFStringRef kSecAttrAccess = CFSTR("acls");
SEC const CFStringRef kSecUseKeychain = CFSTR("u_Keychain");
SEC const CFStringRef kSecUseItemList = CFSTR("u_ItemList");
SEC const CFStringRef kSecAttrKeyTypeAES = CFSTR("2147483649");
SEC const CFStringRef kSecMatchSubjectStartsWith = CFSTR("m_SubjectStartsWith");
SEC const CFStringRef kSecMatchSubjectEndsWith = CFSTR("m_SubjectEndsWith");
SEC const CFStringRef kSecMatchSubjectWholeString = CFSTR("m_SubjectWholeString");
SEC const CFStringRef kSecMatchDiacriticInsensitive = CFSTR("m_DiacriticInsensitive");
SEC const CFStringRef kSecMatchWidthInsensitive = CFSTR("m_WidthInsensitive");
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

// Each class has its own attributes. Apple ignores the others in a query.
static NSSet *attributeNames(SecItemClass type) {
    static NSDictionary<NSNumber *, NSSet *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *password = @[ @"desc", @"icmt", @"crtr", @"type", @"labl", @"invi", @"nega", @"acct", @"agrp" ];
        NSSet *key = [NSSet setWithArray:@[ @"kcls", @"labl", @"klbl", @"atag", @"type", @"bsiz", @"esiz" ]];
        names = @{
            @(kSecGenericPasswordItemClass) :
                [NSSet setWithArray:[password arrayByAddingObjectsFromArray:@[ @"svce", @"gena" ]]],
            @(kSecInternetPasswordItemClass) : [NSSet setWithArray:[password arrayByAddingObjectsFromArray:@[
                                                          @"srvr", @"sdmn", @"atyp", @"port", @"path", @"ptcl"
                                                      ]]],
            @(kSecCertificateItemClass) :
                [NSSet setWithArray:@[ @"labl", @"subj", @"issr", @"slnr", @"pkhh", @"skid", @"ctyp", @"cenc" ]],
            @(kSecPrivateKeyItemClass) : key,
            @(kSecPublicKeyItemClass) : key,
            @(kSecSymmetricKeyItemClass) : key
        };
    });
    return names[@(type)];
}

static NSDictionary *attributes(NSDictionary *query, SecItemClass type) {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    for (NSString *key in attributeNames(type)) {
        attributes[key] = binary(query[key], key);
    }
    return attributes;
}

static bool isKey(SecItemClass type) {
    return type == kSecPrivateKeyItemClass || type == kSecPublicKeyItemClass || type == kSecSymmetricKeyItemClass;
}

static NSDictionary *publicAttributes(NSDictionary *record) {
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    bool key = isKey([record[@"class"] unsignedIntValue]);
    for (NSString *name in record[@"attrs"]) {
        if (name.length != 4) {
            continue;
        }
        NSData *data = record[@"attrs"][name];
        if ([@[ @"port", @"crtr", @"invi", @"nega", @"bsiz", @"esiz", @"ctyp", @"cenc" ] containsObject:name] ||
            (!key && [name isEqual:@"type"])) {
            uint32_t n = 0;
            [data getBytes:&n length:MIN(data.length, sizeof(n))];
            values[name] = @(n);
        } else if ([name isEqual:@"ptcl"] && data.length == 4) {
            uint32_t code;
            memcpy(&code, data.bytes, 4);
            code = htonl(code);
            values[name] = [[NSString alloc] initWithBytes:&code length:4 encoding:NSASCIIStringEncoding];
        } else if ([@[ @"gena", @"atag", @"klbl", @"issr", @"slnr", @"subj", @"pkhh", @"skid" ] containsObject:name]) {
            values[name] = data;
        } else {
            values[name] = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: data;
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

extern const CFStringRef kSecAttrCanSignRecover;
extern const CFStringRef kSecAttrCanVerifyRecover;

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

static CSSM_KEYUSE queryUsage(NSDictionary *query) {
    NSDictionary *operations = keyOperations();
    CSSM_KEYUSE usage = 0;
    for (id operation in operations) {
        usage |= [query[operation] boolValue] ? [operations[operation] unsignedIntValue] : 0;
    }
    return usage;
}

static NSDictionary *keyAttributes(NSDictionary *record, SecKeyRef key) {
    NSMutableDictionary *attributes = [CFBridgingRelease(SecKeyCopyAttributes(key)) mutableCopy];
    [attributes removeObjectForKey:Obj(kSecValueData)];
    if (record[@"attrs"][@"usage"]) {
        CSSM_KEYUSE usage;
        [record[@"attrs"][@"usage"] getBytes:&usage length:sizeof(usage)];
        NSDictionary *operations = keyOperations();
        for (id operation in operations) {
            if (!(usage & (CSSM_KEYUSE_ANY | [operations[operation] unsignedIntValue]))) {
                attributes[operation] = @NO;
            }
        }
    }
    if (record[@"attrs"][@"flags"]) {
        attributes[Obj(kSecAttrIsExtractable)] = @(keyExtractable(record));
    }
    [attributes addEntriesFromDictionary:publicAttributes(record)];
    return attributes;
}

static bool matchesUsage(NSDictionary *attributes, CSSM_KEYUSE usage) {
    if (usage & CSSM_KEYUSE_ANY) {
        return true;
    }
    NSDictionary *operations = keyOperations();
    for (id operation in operations) {
        if ((usage & [operations[operation] unsignedIntValue]) && ![attributes[operation] boolValue]) {
            return false;
        }
    }
    return true;
}

static bool matchesSubject(NSDictionary *query, SecCertificateRef certificate) {
    NSString *contained = query[Obj(kSecMatchSubjectContains)], *start = query[Obj(kSecMatchSubjectStartsWith)],
             *end = query[Obj(kSecMatchSubjectEndsWith)], *whole = query[Obj(kSecMatchSubjectWholeString)];
    if (!contained && !start && !end && !whole) {
        return true;
    }
    CFStringRef value = NULL;
    if (SecCertificateCopyCommonName(certificate, &value) || !value) {
        return false;
    }
    NSString *name = CFBridgingRelease(value);
    NSStringCompareOptions options =
        ([query[Obj(kSecMatchCaseInsensitive)] boolValue] ? NSCaseInsensitiveSearch : 0) |
        ([query[Obj(kSecMatchDiacriticInsensitive)] boolValue] ? NSDiacriticInsensitiveSearch : 0) |
        ([query[Obj(kSecMatchWidthInsensitive)] boolValue] ? NSWidthInsensitiveSearch : 0);
    return (!contained || [name rangeOfString:contained options:options].length) &&
           (!start || [name rangeOfString:start options:options | NSAnchoredSearch].length) &&
           (!end || [name rangeOfString:end options:options | NSAnchoredSearch | NSBackwardsSearch].length) &&
           (!whole || [name compare:whole options:options] == NSOrderedSame);
}

static bool succeeds(SecTrustResultType result) {
    return result == kSecTrustResultProceed || result == kSecTrustResultUnspecified;
}

extern OSStatus SecTrustEvaluateLeafOnly(SecTrustRef, SecTrustResultType *);

// Most policies only say what a certificate is for, which it tells without its chain.
static bool matchesPolicy(SecPolicyRef policy, NSDate *date, SecCertificateRef certificate) {
    SecTrustRef trust = NULL;
    if (SecTrustCreateWithCertificates(certificate, policy, &trust)) {
        return false;
    }
    id retained = CFBridgingRelease(trust);
    if (date) {
        SecTrustSetVerifyDate(trust, Ref(CFDateRef, date));
    }
    NSDictionary *properties = CFBridgingRelease(SecPolicyCopyProperties(policy));
    bool chain = [@[ Obj(kSecPolicyAppleX509Basic), Obj(kSecPolicyAppleRevocation) ]
        containsObject:properties[Obj(kSecPolicyOid)] ?: @""];
    SecTrustResultType result = kSecTrustResultInvalid;
    OSStatus status = chain ? SecTrustEvaluate(Ref(SecTrustRef, retained), &result)
                            : SecTrustEvaluateLeafOnly(Ref(SecTrustRef, retained), &result);
    return !status && succeeds(result);
}

extern CFAbsoluteTime SecCertificateNotValidBefore(SecCertificateRef);
extern CFAbsoluteTime SecCertificateNotValidAfter(SecCertificateRef);

static bool matchesCertificate(NSDictionary *query, SecCertificateRef certificate) {
    if (!matchesSubject(query, certificate)) {
        return false;
    }
    id policy = query[Obj(kSecMatchPolicy)], valid = query[Obj(kSecMatchValidOnDate)];
    NSDate *date = [valid isKindOfClass:NSDate.class] ? valid : nil;
    if (policy && !matchesPolicy(Ref(SecPolicyRef, policy), date, certificate)) {
        return false;
    }
    if (valid) {
        CFAbsoluteTime time = (date ?: NSDate.date).timeIntervalSinceReferenceDate;
        if (time < SecCertificateNotValidBefore(certificate) || time > SecCertificateNotValidAfter(certificate)) {
            return false;
        }
    }
    if ([query[Obj(kSecMatchTrustedOnly)] boolValue]) {
        id basic = CFBridgingRelease(SecPolicyCreateBasicX509());
        if (!matchesPolicy(Ref(SecPolicyRef, basic), nil, certificate)) {
            return false;
        }
    }
    NSString *email = query[Obj(kSecMatchEmailAddressIfPresent)];
    if (email) {
        CFArrayRef addresses = NULL;
        SecCertificateCopyEmailAddresses(certificate, &addresses);
        for (NSString *address in CFBridgingRelease(addresses)) {
            if ([address caseInsensitiveCompare:email] == NSOrderedSame) {
                return true;
            }
        }
        return false;
    }
    return true;
}

extern CFDataRef SecCertificateCopyPublicKeySHA1Digest(SecCertificateRef);

static NSData *publicKeyHash(id certificate) {
    return CFBridgingRelease(SecCertificateCopyPublicKeySHA1Digest(Ref(SecCertificateRef, certificate)));
}

static OSStatus findIdentity(CFTypeRef refs, SecCertificateRef certificate, CSSM_KEYUSE usage, SecIdentityRef *out) {
    NSData *hash = publicKeyHash(Obj(certificate));
    if (!hash.length) {
        return errSecItemNotFound;
    }
    NSMutableArray *keys = [NSMutableArray array];
    OSStatus status = itemSearch(refs, kSecPrivateKeyItemClass, @{@"klbl" : hash}, keys);
    if (status) {
        return status;
    }
    OSStatus failure = errSecItemNotFound;
    for (id ref in keys) {
        status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
            if (!record[@"data"]) {
                return errSecInteractionNotAllowed;
            }
            id key = itemObject(ref, record);
            if (!key) {
                return errSecDecode;
            }
            if (usage && !matchesUsage(keyAttributes(record, Ref(SecKeyRef, key)), usage)) {
                return errSecItemNotFound;
            }
            *out = SecIdentityCreate(NULL, certificate, Ref(SecKeyRef, key));
            return *out ? 0 : errSecItemNotFound;
        });
        if (!status) {
            return 0;
        }
        if (status == errSecInteractionNotAllowed) {
            failure = status;
        }
    }
    return failure;
}

static NSArray *listedItems(NSArray *list) {
    NSMutableArray *items = [NSMutableArray array];
    for (id item in list) {
        id value = item;
        if (CFGetTypeID(Ref(CFTypeRef, item)) == SecIdentityGetTypeID()) {
            SecCertificateRef certificate = NULL;
            SecIdentityCopyCertificate(Ref(SecIdentityRef, item), &certificate);
            value = CFBridgingRelease(certificate);
        }
        NSDictionary *ref = itemReference(value);
        if (ref) {
            [items addObject:ref];
        }
    }
    return items;
}

static OSStatus queryItems(NSDictionary *query, NSMutableArray *refs) {
    id target = query[Obj(kSecValueRef)] ?: query[Obj(kSecValuePersistentRef)];
    if (target) {
        target = itemReference(target);
        if (!target) {
            return errSecItemNotFound;
        }
        [refs addObject:target];
        return 0;
    }
    id name = query[Obj(kSecClass)];
    bool identity = [name isEqual:Obj(kSecClassIdentity)], key = [name isEqual:Obj(kSecClassKey)];
    SecItemClass type = itemClass(name);
    if (!type && !key) {
        return errSecParam;
    }
    NSArray *list = query[Obj(kSecMatchItemList)];
    if (list && ![list isKindOfClass:NSArray.class]) {
        return errSecParam;
    }
    NSArray *listed = list ? listedItems(list) : nil;
    CSSM_KEYUSE usage = queryUsage(query);
    NSMutableArray *candidates = [NSMutableArray array];
    OSStatus status =
        itemSearch(searchList(query), type, attributes(query, type ?: kSecPrivateKeyItemClass), candidates);
    if (status) {
        return status;
    }
    OSStatus failure = errSecItemNotFound;
    for (NSDictionary *ref in candidates) {
        if (listed && ![listed containsObject:ref]) {
            continue;
        }
        __block id object;
        __block bool matches = true;
        status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
            object = itemObject(ref, record);
            if (key) {
                matches = isKey([record[@"class"] unsignedIntValue]) &&
                          (!usage || (object && matchesUsage(keyAttributes(record, Ref(SecKeyRef, object)), usage)));
            }
            return 0;
        });
        if (status || !matches || (type == kSecCertificateItemClass && !object)) {
            continue;
        }
        if (identity) {
            SecIdentityRef found = NULL;
            status = findIdentity(searchList(query), Ref(SecCertificateRef, object), usage, &found);
            if (status) {
                failure = status == errSecInteractionNotAllowed ? status : failure;
                continue;
            }
            CFRelease(found);
        }
        if (type == kSecCertificateItemClass && !matchesCertificate(query, Ref(SecCertificateRef, object))) {
            continue;
        }
        [refs addObject:ref];
    }
    return refs.count ? 0 : failure;
}

static OSStatus queryResult(NSDictionary *query, NSDictionary *ref, id *result) {
    bool attributed = [query[Obj(kSecReturnAttributes)] boolValue];
    bool withData = [query[Obj(kSecReturnData)] boolValue];
    bool persistent = [query[Obj(kSecReturnPersistentRef)] boolValue];
    bool referenced = [query[Obj(kSecReturnRef)] boolValue] || !(attributed || withData || persistent);
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    __block id object;
    __block bool certificate;
    __block NSDictionary *attrs;
    __block NSData *data;
    OSStatus status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
        SecItemClass type = [record[@"class"] unsignedIntValue];
        if (withData && type != kSecCertificateItemClass && type != kSecPublicKeyItemClass) {
            CSSM_ACL_AUTHORIZATION_TAG action =
                isKey(type) ? CSSM_ACL_AUTHORIZATION_EXPORT_CLEAR : CSSM_ACL_AUTHORIZATION_DECRYPT;
            if (!itemAuthorized(record, action)) {
                return errSecAuthFailed;
            }
            if (isKey(type) && !keyExtractable(record)) {
                return errSecDataNotAvailable;
            }
        }
        if (!record[@"data"] && (withData || (referenced && isKey(type)))) {
            return errSecInteractionNotAllowed;
        }
        object = itemObject(ref, record);
        certificate = type == kSecCertificateItemClass;
        if (certificate && !object) {
            return errSecDecode;
        }
        attrs = object && isKey(type) ? keyAttributes(record, Ref(SecKeyRef, object)) : publicAttributes(record);
        data = record[@"data"];
        return 0;
    });
    if (status) {
        return status;
    }
    if (referenced && certificate && [query[Obj(kSecClass)] isEqual:Obj(kSecClassIdentity)]) {
        SecIdentityRef identity = NULL;
        status = findIdentity(searchList(query), Ref(SecCertificateRef, object), queryUsage(query), &identity);
        if (status) {
            return status;
        }
        object = CFBridgingRelease(identity);
    }
    if (referenced) {
        values[Obj(kSecValueRef)] = object ?: ref;
    }
    if (withData) {
        values[Obj(kSecValueData)] = data;
    }
    if (persistent) {
        values[Obj(kSecValuePersistentRef)] = encodeStore(ref);
    }
    if (attributed) {
        [values addEntriesFromDictionary:attrs];
    }
    *result = !attributed && values.count == 1 ? values.allValues.firstObject : values;
    return 0;
}

// An identity stands for its certificate, which the search finds with the key.
static NSDictionary *resolvedQuery(NSDictionary *query) {
    id value = query[Obj(kSecValueRef)];
    if (!value || CFGetTypeID(Ref(CFTypeRef, value)) != SecIdentityGetTypeID()) {
        return query;
    }
    SecCertificateRef certificate = NULL;
    SecIdentityCopyCertificate(Ref(SecIdentityRef, value), &certificate);
    NSMutableDictionary *result = [query mutableCopy];
    result[Obj(kSecValueRef)] = CFBridgingRelease(certificate);
    result[Obj(kSecClass)] = Obj(kSecClassIdentity);
    return result;
}

static NSUInteger matchLimit(NSDictionary *query) {
    id limit = query[Obj(kSecMatchLimit)];
    return [limit isKindOfClass:NSNumber.class]     ? [limit unsignedIntegerValue]
           : [limit isEqual:Obj(kSecMatchLimitAll)] ? NSUIntegerMax
                                                    : 1;
}

SEC OSStatus SecItemCopyMatching(CFDictionaryRef input, CFTypeRef *out) {
    NSDictionary *query = resolvedQuery(Obj(input));
    NSMutableArray *refs = [NSMutableArray array];
    OSStatus status = queryItems(query, refs);
    if (status) {
        return status;
    }
    NSUInteger limit = matchLimit(query);
    NSMutableArray *values = [NSMutableArray array];
    for (id ref in refs) {
        if (values.count >= limit) {
            break;
        }
        id value;
        status = queryResult(query, ref, &value);
        if (status) {
            return status;
        }
        [values addObject:value];
    }
    if (!values.count) {
        return errSecItemNotFound;
    }
    if (out) {
        *out = CopyRef(CFTypeRef, limit > 1 ? values : values.firstObject);
    }
    return 0;
}

SEC OSStatus SecItemAdd(CFDictionaryRef input, CFTypeRef *out) {
    NSDictionary *query = Obj(input);
    if (query[Obj(kSecAttrAccessControl)]) {
        return errSecParam;
    }
    id data = query[Obj(kSecValueData)];
    if ([data isKindOfClass:NSString.class]) {
        data = [data dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (data && ![data isKindOfClass:NSData.class]) {
        return errSecParam;
    }
    NSString *path = keychainPath(Ref(SecKeychainRef, query[Obj(kSecUseKeychain)]));
    id acl = query[Obj(kSecAttrAccess)];
    NSArray *objects = query[Obj(kSecUseItemList)] ?: @[];
    if (query[Obj(kSecValueRef)]) {
        objects = [objects arrayByAddingObject:query[Obj(kSecValueRef)]];
    }
    CSSM_KEYUSE usage = queryUsage(query);
    uint32 keyFlags = 0;
    if (query[Obj(kSecAttrIsExtractable)] && ![query[Obj(kSecAttrIsExtractable)] boolValue]) {
        keyFlags = CSSM_KEYATTR_PERMANENT | CSSM_KEYATTR_SENSITIVE;
    }
    // Apple gives the added references in an array, however many there are.
    NSMutableArray *values = [NSMutableArray array];
    OSStatus status = 0;
    for (id object in objects) {
        NSDictionary *ref;
        id value;
        OSStatus added = addSecurityObject(path, object, acl, usage, keyFlags, &ref);
        if (!added && CFGetTypeID(Ref(CFTypeRef, object)) == SecKeyGetTypeID()) {
            NSDictionary *names = attributes(query, kSecPrivateKeyItemClass);
            itemRead(ref, true, ^OSStatus(NSMutableDictionary *record) {
                [record[@"attrs"] addEntriesFromDictionary:names];
                return 0;
            });
        }
        if (!added && out && !(added = queryResult(query, ref, &value))) {
            [values addObject:value];
        }
        status = added ?: status;
    }
    if (objects.count) {
        if (!status && out) {
            *out = CopyRef(CFTypeRef, values);
        }
        return status;
    }
    SecItemClass type = itemClass(query[Obj(kSecClass)]);
    if (!type && [query[Obj(kSecClass)] isEqual:Obj(kSecClassKey)]) {
        type = kSecSymmetricKeyItemClass;
    }
    if (!type) {
        return errSecParam;
    }
    NSDictionary *ref;
    if (type == kSecCertificateItemClass) {
        id cert = data ? CFBridgingRelease(certificateFromData(data)) : nil;
        if (!cert || [query[Obj(kSecClass)] isEqual:Obj(kSecClassIdentity)]) {
            return errSecParam;
        }
        status = addSecurityObject(path, cert, acl, 0, 0, &ref);
    } else {
        NSMutableDictionary *attrs = [attributes(query, type) mutableCopy];
        if (type == kSecSymmetricKeyItemClass) {
            if (usage) {
                attrs[@"usage"] = [NSData dataWithBytes:&usage length:sizeof(usage)];
            }
            if (keyFlags) {
                attrs[@"flags"] = [NSData dataWithBytes:&keyFlags length:sizeof(keyFlags)];
            }
        }
        status = itemAdd(path, type, attrs, data ?: NSData.data, acl, &ref);
    }
    id value;
    if (!status && out && !(status = queryResult(query, ref, &value))) {
        *out = CopyRef(CFTypeRef, value);
    }
    return status;
}

// Without a limit, keychain files change one item and the data protection keychain changes all.
static OSStatus changeItems(CFDictionaryRef input, OSStatus (^change)(NSDictionary *query, NSDictionary *ref)) {
    NSDictionary *query = resolvedQuery(Obj(input));
    NSMutableArray *refs = [NSMutableArray array];
    OSStatus status = queryItems(query, refs);
    if (status) {
        return status;
    }
    bool every = [query[Obj(kSecUseDataProtectionKeychain)] boolValue] && !query[Obj(kSecMatchLimit)];
    NSUInteger limit = every ? refs.count : MIN(refs.count, matchLimit(query));
    for (NSUInteger i = 0; i < limit; i++) {
        status = change(query, refs[i]) ?: status;
    }
    return status;
}

SEC OSStatus SecItemUpdate(CFDictionaryRef input, CFDictionaryRef updates) {
    NSDictionary *changes = Obj(updates);
    if (changes[Obj(kSecAttrAccessControl)] ||
        (changes[Obj(kSecValueData)] && ![changes[Obj(kSecValueData)] isKindOfClass:NSData.class])) {
        return errSecParam;
    }
    return changeItems(input, ^OSStatus([[maybe_unused]] NSDictionary *query, NSDictionary *ref) {
        return itemRead(ref, true, ^OSStatus(NSMutableDictionary *record) {
            if (changes[Obj(kSecAttrAccess)]) {
                if ([record[@"class"] unsignedIntValue] == kSecCertificateItemClass) {
                    return errSecNoAccessForItem;
                }
                if (!itemAuthorized(record, CSSM_ACL_AUTHORIZATION_CHANGE_ACL)) {
                    return errSecAuthFailed;
                }
            }
            if (changes[Obj(kSecValueData)]) {
                SecItemClass kind = [record[@"class"] unsignedIntValue];
                if (kind != kSecCertificateItemClass && kind != kSecPublicKeyItemClass &&
                    !itemAuthorized(record, CSSM_ACL_AUTHORIZATION_ENCRYPT)) {
                    return errSecAuthFailed;
                }
            }
            [record[@"attrs"] addEntriesFromDictionary:attributes(changes, [record[@"class"] unsignedIntValue])];
            if (changes[Obj(kSecValueData)]) {
                record[@"data"] = changes[Obj(kSecValueData)];
            }
            if (changes[Obj(kSecAttrAccess)]) {
                record[@"access"] = updatedAccess(record[@"access"], changes[Obj(kSecAttrAccess)], false);
            }
            return 0;
        });
    });
}

SEC OSStatus SecItemDelete(CFDictionaryRef input) {
    return changeItems(input, ^OSStatus(NSDictionary *query, NSDictionary *ref) {
        OSStatus status = 0;
        if ([query[Obj(kSecClass)] isEqual:Obj(kSecClassIdentity)]) {
            __block NSData *hash;
            itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
                hash = publicKeyHash(itemObject(ref, record));
                return 0;
            });
            NSMutableArray *keys = [NSMutableArray array];
            itemSearch(searchList(query), 0, @{@"klbl" : hash}, keys);
            for (id key in keys) {
                status = SecKeychainItemDelete(Ref(SecKeychainItemRef, key)) ?: status;
            }
        }
        return SecKeychainItemDelete(Ref(SecKeychainItemRef, ref)) ?: status;
    });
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

SEC OSStatus SecIdentityCreateWithCertificate(CFTypeRef refs, SecCertificateRef cert, SecIdentityRef *out) {
    if (!cert || !out) {
        return errSecParam;
    }
    return findIdentity(refs, cert, 0, out);
}

extern CFArrayRef copyPolicyIdentities(CFTypeRef, CFArrayRef, SecPolicyRef, CFStringRef, bool) CF_RETURNS_RETAINED;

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
        if (queryResult(returnKey, ref, &attrs) || (usage && !matchesUsage(attrs, usage))) {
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
