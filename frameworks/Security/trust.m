#import "store.h"
#include <sys/stat.h>

extern OSStatus SecTrustAddToInputCertificates(SecTrustRef, CFTypeRef);
extern OSStatus SecTrustSetKeychainsAllowed(SecTrustRef, Boolean);
extern void SecPolicySetOptionsValue(SecPolicyRef, CFStringRef, CFTypeRef);
extern OSStatus SecCertificateIsSelfSigned(SecCertificateRef, Boolean *);
extern OSStatus SecTrustedApplicationValidateWithPath(SecTrustedApplicationRef, const char *);

static const unsigned char anchors[] = {
#include "anchors.inc"
};

NSData *certificateData(SecCertificateRef cert) {
    return CFBridgingRelease(SecCertificateCopyData(cert));
}

SecCertificateRef certificateFromData(NSData *data) {
    return data ? SecCertificateCreateWithData(NULL, Ref(CFDataRef, data)) : NULL;
}

static NSDictionary *trustRecord(SecCertificateRef cert, NSArray *settings, NSDate *date) {
    NSData *issuer = CFBridgingRelease(SecCertificateCopyNormalizedIssuerSequence(cert));
    NSData *serial = CFBridgingRelease(SecCertificateCopySerialNumberData(cert, NULL));
    if (!issuer || !serial) {
        return nil;
    }
    return @{
        @"issuerName" : issuer,
        @"serialNumber" : serial,
        @"modDate" : date,
        @"certificate" : certificateData(cert),
        @"trustSettings" : settings
    };
}

static NSDictionary *systemTrust(void) {
    static NSDictionary *roots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *pem = [[NSString alloc] initWithBytes:anchors length:sizeof(anchors) encoding:NSUTF8StringEncoding];
        NSMutableDictionary *entries = [NSMutableDictionary dictionary];
        for (NSString *part in [pem componentsSeparatedByString:@"-----BEGIN CERTIFICATE-----"]) {
            NSRange end = [part rangeOfString:@"-----END CERTIFICATE-----"];
            if (end.location == NSNotFound) {
                continue;
            }
            NSData *der = [[NSData alloc] initWithBase64EncodedString:[part substringToIndex:end.location]
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
            SecCertificateRef cert = certificateFromData(der);
            if (!cert) {
                return;
            }
            NSDictionary *record = trustRecord(cert, @[], [NSDate dateWithTimeIntervalSinceReferenceDate:0]);
            CFRelease(cert);
            if (!record) {
                return;
            }
            entries[digestString(der)] = record;
        }
        if (entries.count) {
            roots = [entries copy];
        }
    });
    return roots;
}

static NSString *trustPath(SecTrustSettingsDomain domain) {
    if (domain > kSecTrustSettingsDomainAdmin) {
        return nil;
    }
    return
        [storeDirectory(domain == kSecTrustSettingsDomainAdmin) stringByAppendingPathComponent:@"TrustSettings.plist"];
}

static NSDictionary *trustList(SecTrustSettingsDomain domain) {
    if (domain == kSecTrustSettingsDomainSystem) {
        return systemTrust();
    }
    return decodeStore(storeRead(trustPath(domain)))[@"trustList"];
}

static NSData *representation(NSDictionary *entries) {
    return [NSPropertyListSerialization dataWithPropertyList:@{
        @"trustVersion" : @1,
        @"trustList" : entries
    }
                                                      format:NSPropertyListXMLFormat_v1_0
                                                     options:0
                                                       error:NULL];
}

static OSStatus updateTrust(SecTrustSettingsDomain domain, OSStatus (^body)(NSMutableDictionary *entries)) {
    if (domain > kSecTrustSettingsDomainSystem) {
        return errSecParam;
    }
    if (domain == kSecTrustSettingsDomainSystem) {
        return errSecReadOnly;
    }
    if (domain == kSecTrustSettingsDomainAdmin && geteuid()) {
        return errSecAuthFailed;
    }
    NSString *path = trustPath(domain);
    return storeLocked(path, ^OSStatus {
        NSMutableDictionary *entries = [trustList(domain) mutableCopy] ?: [NSMutableDictionary dictionary];
        OSStatus status = body(entries);
        if (status) {
            return status;
        }
        status = storeWrite(path, representation(entries));
        if (!status && domain == kSecTrustSettingsDomainAdmin && chmod(path.fileSystemRepresentation, 0644)) {
            return errSecIO;
        }
        return status;
    });
}

static NSArray *serializeSettings(id value, bool encode) {
    if (!value) {
        return @[];
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        value = @[ value ];
    }
    if (![value isKindOfClass:NSArray.class]) {
        return nil;
    }
    NSMutableArray *settings = [NSMutableArray array];
    for (NSDictionary *constraint in value) {
        if (![constraint isKindOfClass:NSDictionary.class]) {
            return nil;
        }
        NSMutableDictionary *entry = [constraint mutableCopy];
        NSNumber *result = entry[Obj(kSecTrustSettingsResult)];
        if (result &&
            (![result isKindOfClass:NSNumber.class] || result.unsignedIntValue < kSecTrustSettingsResultTrustRoot ||
             result.unsignedIntValue > kSecTrustSettingsResultUnspecified)) {
            return nil;
        }
        id policy = entry[Obj(kSecTrustSettingsPolicy)];
        if (policy) {
            if (encode) {
                if (CFGetTypeID(Ref(CFTypeRef, policy)) != SecPolicyGetTypeID()) {
                    return nil;
                }
                policy = CFBridgingRelease(SecPolicyCopyProperties(Ref(SecPolicyRef, policy)));
            } else {
                if (![policy isKindOfClass:NSDictionary.class] || !policy[Obj(kSecPolicyOid)]) {
                    return nil;
                }
                policy = CFBridgingRelease(SecPolicyCreateWithProperties(Ref(CFTypeRef, policy[Obj(kSecPolicyOid)]),
                                                                         Ref(CFDictionaryRef, policy)));
            }
            if (!policy) {
                return nil;
            }
            entry[Obj(kSecTrustSettingsPolicy)] = policy;
        }
        [settings addObject:entry];
    }
    return settings;
}

SEC OSStatus SecTrustSettingsCopyCertificates(SecTrustSettingsDomain domain, CFArrayRef *out) {
    if (domain > kSecTrustSettingsDomainSystem) {
        return errSecParam;
    }
    NSDictionary *list = trustList(domain);
    if (!list.count) {
        return domain == kSecTrustSettingsDomainSystem ? errSecDecode : errSecNoTrustSettings;
    }
    NSMutableArray *certificates = [NSMutableArray arrayWithCapacity:list.count];
    for (NSString *hash in [list.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id cert = CFBridgingRelease(certificateFromData(list[hash][@"certificate"]));
        if (!cert) {
            return errSecDecode;
        }
        [certificates addObject:cert];
    }
    if (out) {
        *out = CopyRef(CFArrayRef, certificates);
    }
    return 0;
}

SEC OSStatus SecTrustCopyAnchorCertificates(CFArrayRef *out) {
    return SecTrustSettingsCopyCertificates(kSecTrustSettingsDomainSystem, out);
}

SEC OSStatus SecTrustSettingsCopyTrustSettings(SecCertificateRef cert, SecTrustSettingsDomain domain, CFArrayRef *out) {
    NSDictionary *record = trustList(domain)[digestString(certificateData(cert))];
    if (!record) {
        return errSecItemNotFound;
    }
    NSArray *settings = serializeSettings(record[@"trustSettings"], false);
    if (!settings) {
        return errSecDecode;
    }
    *out = CopyRef(CFArrayRef, settings);
    return 0;
}

SEC OSStatus SecTrustSettingsCopyModificationDate(SecCertificateRef cert, SecTrustSettingsDomain domain,
                                                  CFDateRef *out) {
    NSDate *date = trustList(domain)[digestString(certificateData(cert))][@"modDate"];
    if (!date) {
        return errSecItemNotFound;
    }
    *out = CopyRef(CFDateRef, date);
    return 0;
}

static OSStatus setRecord(NSMutableDictionary *entries, SecCertificateRef cert, CFTypeRef settings) {
    NSArray *values = serializeSettings(Obj(settings), true);
    if (!values || ![NSPropertyListSerialization propertyList:values isValidForFormat:NSPropertyListXMLFormat_v1_0]) {
        return errSecParam;
    }
    Boolean root = false;
    OSStatus status = SecCertificateIsSelfSigned(cert, &root);
    if (status) {
        return status;
    }
    if (!values.count && !root) {
        return errSecParam;
    }
    for (NSDictionary *entry in values) {
        unsigned result = [entry[Obj(kSecTrustSettingsResult)] unsignedIntValue] ?: kSecTrustSettingsResultTrustRoot;
        if ((!root && result == kSecTrustSettingsResultTrustRoot) ||
            (root && result == kSecTrustSettingsResultTrustAsRoot)) {
            return errSecParam;
        }
    }
    NSDictionary *record = trustRecord(cert, values, NSDate.date);
    if (!record) {
        return errSecDecode;
    }
    entries[digestString(record[@"certificate"])] = record;
    return 0;
}

SEC OSStatus SecTrustSettingsSetTrustSettings(SecCertificateRef cert, SecTrustSettingsDomain domain,
                                              CFTypeRef settings) {
    return updateTrust(domain, ^OSStatus(NSMutableDictionary *entries) { return setRecord(entries, cert, settings); });
}

SEC OSStatus SecTrustSettingsRemoveTrustSettings(SecCertificateRef cert, SecTrustSettingsDomain domain) {
    return updateTrust(domain, ^OSStatus(NSMutableDictionary *entries) {
        NSString *key = digestString(certificateData(cert));
        if (!entries[key]) {
            return errSecItemNotFound;
        }
        [entries removeObjectForKey:key];
        return 0;
    });
}

SEC OSStatus SecTrustSettingsCreateExternalRepresentation(SecTrustSettingsDomain domain, CFDataRef *out) {
    if (domain > kSecTrustSettingsDomainSystem) {
        return errSecParam;
    }
    NSDictionary *entries = trustList(domain);
    if (!entries.count) {
        return domain == kSecTrustSettingsDomainSystem ? errSecDecode : errSecNoTrustSettings;
    }
    NSData *data = representation(entries);
    if (!data) {
        return errSecDecode;
    }
    *out = CopyRef(CFDataRef, data);
    return 0;
}

SEC OSStatus SecTrustSettingsSetTrustSettingsExternal(CFDataRef input, SecCertificateRef cert, CFTypeRef settings,
                                                      CFDataRef *out) {
    NSMutableDictionary *entries = input ? decodeStore(Obj(input))[@"trustList"] : [NSMutableDictionary dictionary];
    if (![entries isKindOfClass:NSMutableDictionary.class]) {
        return errSecDecode;
    }
    OSStatus status = cert ? setRecord(entries, cert, settings) : 0;
    if (!status) {
        *out = CopyRef(CFDataRef, representation(entries));
    }
    return status;
}

SEC OSStatus SecTrustSettingsImportExternalRepresentation(SecTrustSettingsDomain domain, CFDataRef input) {
    NSDictionary *document = decodeStore(Obj(input));
    NSDictionary *entries = document[@"trustList"];
    if (![document[@"trustVersion"] isEqual:@1] || ![entries isKindOfClass:NSDictionary.class]) {
        return errSecDecode;
    }
    for (NSString *hash in entries) {
        NSDictionary *record = entries[hash];
        if (![record isKindOfClass:NSDictionary.class] || ![record[@"modDate"] isKindOfClass:NSDate.class] ||
            !serializeSettings(record[@"trustSettings"], false)) {
            return errSecDecode;
        }
        NSData *bytes = record[@"certificate"] ?: systemTrust()[hash][@"certificate"];
        if (![bytes isKindOfClass:NSData.class] || ![digestString(bytes) isEqual:hash]) {
            return errSecDecode;
        }
        SecCertificateRef cert = certificateFromData(bytes);
        if (!cert) {
            return errSecDecode;
        }
        Boolean root = false;
        OSStatus status = SecCertificateIsSelfSigned(cert, &root);
        CFRelease(cert);
        if (status) {
            return status;
        }
        if (!root && ![record[@"trustSettings"] count]) {
            return errSecParam;
        }
        for (NSDictionary *constraint in record[@"trustSettings"]) {
            unsigned result =
                [constraint[Obj(kSecTrustSettingsResult)] unsignedIntValue] ?: kSecTrustSettingsResultTrustRoot;
            if ((!root && result == kSecTrustSettingsResultTrustRoot) ||
                (root && result == kSecTrustSettingsResultTrustAsRoot)) {
                return errSecParam;
            }
        }
        [entries[hash] setObject:bytes forKey:@"certificate"];
    }
    return updateTrust(domain, ^OSStatus(NSMutableDictionary *list) {
        [list setDictionary:entries];
        return 0;
    });
}

extern const CFStringRef kSecPolicyCheckKeyUsage;
extern const CFStringRef kSecPolicyAppleOCSPSigner;

static unsigned policyUsage(id usage) {
    if (!usage) {
        return 0;
    }
    unsigned result = 0;
    for (NSNumber *item in [usage isKindOfClass:NSArray.class] ? usage : @[ usage ]) {
        unsigned bits = item.unsignedIntValue;
        if (bits == kSecKeyUsageAll) {
            return kSecTrustSettingsKeyUseAny;
        }
        if (bits & kSecKeyUsageDigitalSignature) {
            result |= kSecTrustSettingsKeyUseSignature;
        }
        if (bits & kSecKeyUsageDataEncipherment) {
            result |= kSecTrustSettingsKeyUseEnDecryptData;
        }
        if (bits & kSecKeyUsageKeyEncipherment) {
            result |= kSecTrustSettingsKeyUseEnDecryptKey;
        }
        if (bits & kSecKeyUsageKeyAgreement) {
            result |= kSecTrustSettingsKeyUseKeyExchange;
        }
    }
    return result;
}

static bool matchesPolicy(NSDictionary *constraint, NSArray *policies, bool leaf) {
    id app = constraint[Obj(kSecTrustSettingsApplication)];
    if (app && SecTrustedApplicationValidateWithPath(Ref(SecTrustedApplicationRef, app), NULL)) {
        return false;
    }
    NSDictionary *policy = constraint[Obj(kSecTrustSettingsPolicy)];
    NSString *name = constraint[Obj(kSecTrustSettingsPolicyString)];
    NSNumber *usage = constraint[Obj(kSecTrustSettingsKeyUsage)];
    unsigned required = leaf ? 0 : kSecTrustSettingsKeyUseSignCert;
    bool matched = false;
    for (NSDictionary *properties in policies) {
        id oid = properties[Obj(kSecPolicyOid)];
        if ([oid isEqual:Obj(kSecPolicyAppleOCSPSigner)]) {
            required |= kSecTrustSettingsKeyUseSignRevocation;
        }
        if (policy && (![oid isEqual:policy[Obj(kSecPolicyOid)]] ||
                       [properties[Obj(kSecPolicyClient)] boolValue] != [policy[Obj(kSecPolicyClient)] boolValue])) {
            continue;
        }
        id target = properties[Obj(kSecPolicyName)];
        if (name && !([target isKindOfClass:NSString.class] && ![target caseInsensitiveCompare:name]) &&
            !([target isKindOfClass:NSArray.class] && [target containsObject:name])) {
            continue;
        }
        required |= [properties[Obj(kSecPolicyCheckKeyUsage)] unsignedIntValue];
        matched = true;
    }
    return matched &&
           (!usage || usage.unsignedIntValue == kSecTrustSettingsKeyUseAny || usage.unsignedIntValue == required);
}

extern CFDataRef SecTrustSerialize(SecTrustRef, CFErrorRef *);
extern SecTrustRef SecTrustDeserialize(CFDataRef, CFErrorRef *) CF_RETURNS_RETAINED;
extern CFPropertyListRef CFPropertyListCreateWithDERData(CFAllocatorRef, CFDataRef, CFOptionFlags,
                                                         CFPropertyListFormat *, CFErrorRef *);
extern const CFStringRef kSecTrustResultDetails;
extern const CFStringRef kSecPolicyCheckUsageConstraints;

// Keep the evaluated chain alive for borrowed certificates without changing the caller's trust.
@interface SwiptermTrustEvaluation : NSObject
@property(nonatomic, strong) NSData *input;
@property(nonatomic, strong) NSArray *settings;
@property(nonatomic) SecTrustOptionFlags options;
@property(nonatomic, strong) id trust;
@property(nonatomic, strong) NSArray *chain;
@property(nonatomic, strong) NSDictionary *report;
@property(nonatomic) SecTrustResultType result;
@property(nonatomic) NSUInteger deniedIndex;
@end

@implementation SwiptermTrustEvaluation
@end

static SecTrustSettingsResult matchingSetting(NSDictionary *record, NSArray *policies, bool leaf) {
    NSArray *constraints = record[@"trustSettings"];
    if (!constraints.count) {
        return kSecTrustSettingsResultTrustRoot;
    }
    for (NSDictionary *constraint in constraints) {
        if (!matchesPolicy(constraint, policies, leaf)) {
            continue;
        }
        return [constraint[Obj(kSecTrustSettingsResult)] unsignedIntValue] ?: kSecTrustSettingsResultTrustRoot;
    }
    return kSecTrustSettingsResultUnspecified;
}

static OSStatus mergeAnchors(SecTrustRef trust, NSDictionary *state, NSArray *domains, NSMutableDictionary *settings) {
    bool hasRecords = false;
    for (NSDictionary *list in domains) {
        if (list.count) {
            hasRecords = true;
            break;
        }
    }
    if (!hasRecords) {
        return errSecSuccess;
    }
    CFArrayRef policies = NULL;
    OSStatus status = SecTrustCopyPolicies(trust, &policies);
    if (status) {
        return status;
    }
    NSArray *serialized = state[@"policies"];
    NSMutableArray *properties = [NSMutableArray array];
    for (id entry in CFBridgingRelease(policies)) {
        NSMutableDictionary *policy =
            [CFBridgingRelease(SecPolicyCopyProperties(Ref(SecPolicyRef, entry))) mutableCopy];
        if (!policy || properties.count >= serialized.count) {
            return errSecDecode;
        }
        NSDictionary *options = serialized[properties.count][@"policyOptions"];
        policy[Obj(kSecPolicyCheckKeyUsage)] = @(policyUsage(options[Obj(kSecPolicyCheckKeyUsage)]));
        [properties addObject:policy];
    }
    NSMutableDictionary *certs = [NSMutableDictionary dictionary];
    NSData *leaf = [state[@"certificates"] firstObject];
    for (NSDictionary *list in domains) {
        for (NSDictionary *record in list.allValues) {
            NSData *der = record[@"certificate"];
            SecTrustSettingsResult result = matchingSetting(record, properties, [leaf isEqual:der]);
            if (result == kSecTrustSettingsResultUnspecified) {
                continue;
            }
            id cert = CFBridgingRelease(certificateFromData(der));
            if (!cert) {
                return errSecDecode;
            }
            // Like trustd, end the path at a denied certificate and reject only paths that use it.
            certs[der] = cert;
            settings[der] = @(result);
        }
    }
    CFArrayRef custom = NULL;
    status = SecTrustCopyCustomAnchorCertificates(trust, &custom);
    if (status) {
        return status;
    }
    NSMutableArray *anchors = [CFBridgingRelease(custom) mutableCopy] ?: [NSMutableArray array];
    for (id cert in anchors) {
        NSData *der = certificateData(Ref(SecCertificateRef, cert));
        [certs removeObjectForKey:der];
        [settings removeObjectForKey:der];
    }
    if (!certs.count) {
        return errSecSuccess;
    }
    [anchors addObjectsFromArray:certs.allValues];
    return SecTrustSetAnchorCertificates(trust, Ref(CFArrayRef, anchors));
}

static OSStatus addKeychainCertificates(SecTrustRef trust, CFTypeRef refs) {
    NSMutableArray *certificates = [NSMutableArray array];
    for (NSString *path in keychains(refs)) {
        if (![path isKindOfClass:NSString.class]) {
            return errSecInvalidKeychain;
        }
        OSStatus status = keychainBrowse(path, ^OSStatus(NSDictionary *items) {
            for (NSDictionary *record in items.allValues) {
                if ([record[@"class"] unsignedIntValue] != kSecCertificateItemClass) {
                    continue;
                }
                id cert = itemObject(nil, record);
                if (cert) {
                    [certificates addObject:cert];
                }
            }
            return 0;
        });
        if (refs && status) {
            return status;
        }
    }
    return certificates.count ? SecTrustAddToInputCertificates(trust, Ref(CFArrayRef, certificates)) : 0;
}

SEC OSStatus SecTrustSetKeychains(SecTrustRef trust, CFTypeRef refs) {
    OSStatus status = SecTrustSetKeychainsAllowed(trust, !refs);
    return status || !refs ? status : addKeychainCertificates(trust, refs);
}

static char trustOptionsKey;

SEC OSStatus SecTrustSetOptions(SecTrustRef trust, SecTrustOptionFlags options) {
    // macOS ignores the other options, and keeps the previous ones when none of these is set.
    options &= kSecTrustOptionAllowExpired | kSecTrustOptionImplicitAnchors;
    if (options) {
        objc_setAssociatedObject(Obj(trust), &trustOptionsKey, @(options), OBJC_ASSOCIATION_RETAIN);
    }
    return errSecSuccess;
}

static OSStatus allowExpired(SecTrustRef trust) {
    CFArrayRef copy = NULL;
    OSStatus status = SecTrustCopyPolicies(trust, &copy);
    if (status) {
        return status;
    }
    NSArray *policies = CFBridgingRelease(copy);
    for (id policy in policies) {
        SecPolicySetOptionsValue(Ref(SecPolicyRef, policy), CFSTR("TemporalValidity"), kCFBooleanFalse);
    }
    return SecTrustSetPolicies(trust, Ref(CFArrayRef, policies));
}

static OSStatus evaluateChain(SwiptermTrustEvaluation *evaluation) {
    CFDataRef input = Ref(CFDataRef, evaluation.input);
    // The serialized trust includes anchorsOnly, which has no public getter.
    NSDictionary *state = CFBridgingRelease(CFPropertyListCreateWithDERData(NULL, input, 0, NULL, NULL));
    if (!state[@"anchorsOnly"]) {
        return errSecDecode;
    }
    evaluation.trust = CFBridgingRelease(SecTrustDeserialize(input, NULL));
    SecTrustRef trust = Ref(SecTrustRef, evaluation.trust);
    if (!trust) {
        return errSecDecode;
    }
    OSStatus status = SecTrustSetKeychainsAllowed(trust, false);
    if (status) {
        return status;
    }
    if ([state[@"keychainsAllowed"] boolValue]) {
        status = addKeychainCertificates(trust, NULL);
        if (status) {
            return status;
        }
    }
    bool anchorsOnly = [state[@"anchorsOnly"] boolValue];
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    if (!anchorsOnly) {
        status = mergeAnchors(trust, state, evaluation.settings, settings);
        if (status) {
            return status;
        }
    }
    status = SecTrustSetAnchorCertificatesOnly(trust, anchorsOnly);
    if (!status && evaluation.options & kSecTrustOptionAllowExpired) {
        status = allowExpired(trust);
    }
    if (status) {
        return status;
    }
    typeof(&SecTrustEvaluate) evaluate = Host(SecTrustEvaluate);
    typeof(&SecTrustCopyCertificateChain) copyChain = Host(SecTrustCopyCertificateChain);
    if (!evaluate || !copyChain) {
        return errSecInternalComponent;
    }
    SecTrustResultType result = kSecTrustResultInvalid;
    status = evaluate(trust, &result);
    if (status) {
        return status;
    }
    evaluation.chain = CFBridgingRelease(copyChain(trust));
    if (!evaluation.chain.count) {
        return errSecInternalComponent;
    }
    Boolean root = false;
    if (evaluation.options & kSecTrustOptionImplicitAnchors && result != kSecTrustResultProceed &&
        result != kSecTrustResultUnspecified) {
        status = SecCertificateIsSelfSigned(Ref(SecCertificateRef, evaluation.chain.lastObject), &root);
    }
    if (!status && root) {
        CFArrayRef custom = NULL;
        status = SecTrustCopyCustomAnchorCertificates(trust, &custom);
        NSArray *anchors = CFBridgingRelease(custom) ?: @[];
        if (!status) {
            anchors = [anchors arrayByAddingObject:evaluation.chain.lastObject];
            status = SecTrustSetAnchorCertificates(trust, Ref(CFArrayRef, anchors));
        }
        if (!status) {
            status = SecTrustSetAnchorCertificatesOnly(trust, anchorsOnly);
        }
        if (!status) {
            status = evaluate(trust, &result);
        }
        evaluation.chain = CFBridgingRelease(copyChain(trust));
    }
    if (status) {
        return status;
    }
    evaluation.deniedIndex = NSNotFound;
    for (NSUInteger i = 0; settings.count && i < evaluation.chain.count; i++) {
        id cert = evaluation.chain[i];
        NSNumber *setting = settings[certificateData(Ref(SecCertificateRef, cert))];
        if (setting.unsignedIntValue == kSecTrustSettingsResultDeny) {
            evaluation.deniedIndex = i;
            result = kSecTrustResultDeny;
            break;
        }
        if (setting && result == kSecTrustResultUnspecified) {
            result = kSecTrustResultProceed;
        }
    }
    evaluation.result = result;
    return errSecSuccess;
}

bool userTrustSettingsEnabled(void) {
    id disabled = CFBridgingRelease(CFPreferencesCopyValue(
        CFSTR("DisableUserTrustSettings"), CFSTR("com.apple.security"), kCFPreferencesAnyUser, kCFPreferencesAnyHost));
    return ![disabled boolValue];
}

static OSStatus evaluateTrust(SecTrustRef trust, bool refresh, SwiptermTrustEvaluation **out) {
    if (!trust) {
        return errSecParam;
    }
    static char key;
    @synchronized(Obj(trust)) {
        NSData *input = CFBridgingRelease(SecTrustSerialize(trust, NULL));
        if (!input) {
            return errSecDecode;
        }
        NSDictionary *user = userTrustSettingsEnabled() ? trustList(kSecTrustSettingsDomainUser) : nil;
        NSArray *settings = @[ trustList(kSecTrustSettingsDomainAdmin) ?: @{}, user ?: @{} ];
        SecTrustOptionFlags options = [objc_getAssociatedObject(Obj(trust), &trustOptionsKey) unsignedIntValue];
        SwiptermTrustEvaluation *evaluation = objc_getAssociatedObject(Obj(trust), &key);
        if (refresh || ![evaluation.input isEqual:input] || ![evaluation.settings isEqual:settings] ||
            evaluation.options != options) {
            evaluation = [SwiptermTrustEvaluation new];
            evaluation.input = input;
            evaluation.settings = settings;
            evaluation.options = options;
            OSStatus status = evaluateChain(evaluation);
            if (status) {
                return status;
            }
            objc_setAssociatedObject(Obj(trust), &key, evaluation, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        *out = evaluation;
        return errSecSuccess;
    }
}

SEC OSStatus SecTrustEvaluate(SecTrustRef trust, SecTrustResultType *result) {
    SwiptermTrustEvaluation *evaluation;
    OSStatus status = evaluateTrust(trust, true, &evaluation);
    if (result) {
        *result = evaluation.result;
    }
    return status;
}

SEC bool SecTrustEvaluateWithError(SecTrustRef trust, CFErrorRef *error) {
    SwiptermTrustEvaluation *evaluation;
    OSStatus status = evaluateTrust(trust, true, &evaluation);
    if (!status && (evaluation.result == kSecTrustResultProceed || evaluation.result == kSecTrustResultUnspecified)) {
        if (error) {
            *error = NULL;
        }
        return true;
    }
    if (error) {
        if (!status && evaluation.result == kSecTrustResultDeny) {
            status = errSecTrustSettingDeny;
        }
        if (!status) {
            typeof(&SecTrustEvaluateWithError) evaluate = Host(SecTrustEvaluateWithError);
            if (evaluate && !evaluate(Ref(SecTrustRef, evaluation.trust), error) && *error) {
                return false;
            }
            status = errSecNotTrusted;
        }
        *error = CFErrorCreate(NULL, kCFErrorDomainOSStatus, status, NULL);
    }
    return false;
}

SEC OSStatus SecTrustEvaluateAsync(SecTrustRef trust, dispatch_queue_t queue, SecTrustCallback callback) {
    if (!trust || !queue || !callback) {
        return errSecParam;
    }
    id retained = Obj(trust);
    dispatch_async(queue, ^{
        SecTrustResultType result;
        OSStatus status = SecTrustEvaluate(Ref(SecTrustRef, retained), &result);
        callback(trust, status ? kSecTrustResultInvalid : result);
    });
    return errSecSuccess;
}

SEC OSStatus SecTrustEvaluateFastAsync(SecTrustRef trust, dispatch_queue_t queue, SecTrustCallback callback) {
    return SecTrustEvaluateAsync(trust, queue, callback);
}

SEC OSStatus SecTrustEvaluateAsyncWithError(SecTrustRef trust, dispatch_queue_t queue,
                                            SecTrustWithErrorCallback callback) {
    if (!trust || !queue || !callback) {
        return errSecParam;
    }
    id retained = Obj(trust);
    dispatch_async(queue, ^{
        CFErrorRef error = NULL;
        bool success = SecTrustEvaluateWithError(Ref(SecTrustRef, retained), &error);
        callback(trust, success, error);
        if (error) {
            CFRelease(error);
        }
    });
    return errSecSuccess;
}

SEC OSStatus SecTrustGetTrustResult(SecTrustRef trust, SecTrustResultType *result) {
    if (!result) {
        return errSecParam;
    }
    SwiptermTrustEvaluation *evaluation;
    OSStatus status = evaluateTrust(trust, false, &evaluation);
    *result = evaluation.result;
    return status;
}

SEC CFArrayRef SecTrustCopyCertificateChain(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    if (evaluateTrust(trust, false, &evaluation)) {
        return NULL;
    }
    return CopyRef(CFArrayRef, evaluation.chain);
}

SEC CFIndex SecTrustGetCertificateCount(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    return evaluateTrust(trust, false, &evaluation) ? 0 : (CFIndex)evaluation.chain.count;
}

SEC SecCertificateRef SecTrustGetCertificateAtIndex(SecTrustRef trust, CFIndex index) {
    if (index == 0) {
        typeof(&SecTrustGetCertificateAtIndex) atIndex = Host(SecTrustGetCertificateAtIndex);
        return atIndex ? atIndex(trust, index) : NULL;
    }
    SwiptermTrustEvaluation *evaluation;
    if (evaluateTrust(trust, false, &evaluation) || (NSUInteger)index >= evaluation.chain.count) {
        return NULL;
    }
    return Ref(SecCertificateRef, evaluation.chain[index]);
}

static NSDictionary *trustReport(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustCopyResult) copy = Host(SecTrustCopyResult);
    if (!copy || evaluateTrust(trust, false, &evaluation)) {
        return nil;
    }
    @synchronized(evaluation) {
        if (evaluation.report) {
            return evaluation.report;
        }
        NSMutableDictionary *result = [CFBridgingRelease(copy(Ref(SecTrustRef, evaluation.trust))) mutableCopy];
        result[Obj(kSecTrustResultValue)] = @(evaluation.result);
        if (evaluation.deniedIndex != NSNotFound) {
            NSMutableArray *details = [result[Obj(kSecTrustResultDetails)] mutableCopy];
            if (evaluation.deniedIndex < details.count) {
                NSMutableDictionary *entry = [details[evaluation.deniedIndex] mutableCopy];
                entry[Obj(kSecPolicyCheckUsageConstraints)] = @NO;
                details[evaluation.deniedIndex] = entry;
                result[Obj(kSecTrustResultDetails)] = details;
            }
        }
        evaluation.report = [result copy];
        return evaluation.report;
    }
}

SEC CFDictionaryRef SecTrustCopyResult(SecTrustRef trust) {
    return CopyRef(CFDictionaryRef, trustReport(trust));
}

SEC CFArrayRef SecTrustGetDetails(SecTrustRef trust) {
    return Ref(CFArrayRef, trustReport(trust)[Obj(kSecTrustResultDetails)]);
}

SEC CFArrayRef SecTrustCopyFilteredDetails(SecTrustRef trust) {
    return CopyRef(CFArrayRef, trustReport(trust)[Obj(kSecTrustResultDetails)]);
}

SEC CFStringRef SecTrustCopyFailureDescription(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustCopyFailureDescription) copy = Host(SecTrustCopyFailureDescription);
    if (!copy || evaluateTrust(trust, false, &evaluation)) {
        return NULL;
    }
    NSString *reason = CFBridgingRelease(copy(Ref(SecTrustRef, evaluation.trust)));
    if (evaluation.deniedIndex == NSNotFound) {
        return CopyRef(CFStringRef, reason);
    }
    NSString *where = evaluation.deniedIndex == 0 ? @"leaf" : @"root";
    return CopyRef(CFStringRef,
                   ([reason stringByAppendingFormat:@" [%@ %@]", where, Obj(kSecPolicyCheckUsageConstraints)]));
}

SEC Boolean SecTrustIsExpiredOnly(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustIsExpiredOnly) expired = Host(SecTrustIsExpiredOnly);
    return expired && !evaluateTrust(trust, false, &evaluation) && evaluation.deniedIndex == NSNotFound &&
           expired(Ref(SecTrustRef, evaluation.trust));
}

SEC CFDictionaryRef SecTrustCopyInfo(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustCopyInfo) copy = Host(SecTrustCopyInfo);
    if (!copy || evaluateTrust(trust, false, &evaluation)) {
        return NULL;
    }
    return copy(Ref(SecTrustRef, evaluation.trust));
}

SEC CFArrayRef SecTrustCopySummaryPropertiesAtIndex(SecTrustRef trust, CFIndex index) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustCopySummaryPropertiesAtIndex) copy = Host(SecTrustCopySummaryPropertiesAtIndex);
    if (!copy || evaluateTrust(trust, false, &evaluation) || (NSUInteger)index >= evaluation.chain.count) {
        return NULL;
    }
    return copy(Ref(SecTrustRef, evaluation.trust), index);
}

SEC CFArrayRef SecTrustCopyDetailedPropertiesAtIndex(SecTrustRef trust, CFIndex index) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustCopyDetailedPropertiesAtIndex) copy = Host(SecTrustCopyDetailedPropertiesAtIndex);
    if (!copy || evaluateTrust(trust, false, &evaluation) || (NSUInteger)index >= evaluation.chain.count) {
        return NULL;
    }
    return copy(Ref(SecTrustRef, evaluation.trust), index);
}

SEC CFArrayRef SecTrustCopyProperties(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    if (evaluateTrust(trust, false, &evaluation)) {
        return NULL;
    }
    OSStatus status = errSecSuccess;
    if (evaluation.result == kSecTrustResultDeny) {
        status = errSecTrustSettingDeny;
    } else if (evaluation.result != kSecTrustResultProceed && evaluation.result != kSecTrustResultUnspecified) {
        status = errSecNotTrusted;
        typeof(&SecTrustEvaluateWithError) evaluate = Host(SecTrustEvaluateWithError);
        CFErrorRef error = NULL;
        if (evaluate && !evaluate(Ref(SecTrustRef, evaluation.trust), &error) && error) {
            status = (OSStatus)CFErrorGetCode(error);
        }
        if (error) {
            CFRelease(error);
        }
    }
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:evaluation.chain.count];
    for (NSUInteger i = 0; i < evaluation.chain.count; i++) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[Obj(kSecPropertyTypeTitle)] =
            CFBridgingRelease(SecCertificateCopySubjectSummary(Ref(SecCertificateRef, evaluation.chain[i])));
        if (i == 0) {
            entry[Obj(kSecPropertyTypeError)] = CFBridgingRelease(SecCopyErrorMessageString(status, NULL));
        } else if (i == evaluation.deniedIndex) {
            entry[Obj(kSecPropertyTypeError)] =
                CFBridgingRelease(SecCopyErrorMessageString(errSecTrustSettingDeny, NULL));
        }
        [entries addObject:entry];
    }
    return CopyRef(CFArrayRef, entries);
}

SEC CFDataRef SecTrustCopyExceptions(SecTrustRef trust) {
    SwiptermTrustEvaluation *evaluation;
    typeof(&SecTrustCopyExceptions) copy = Host(SecTrustCopyExceptions);
    if (!copy || evaluateTrust(trust, false, &evaluation)) {
        return NULL;
    }
    return copy(Ref(SecTrustRef, evaluation.trust));
}
