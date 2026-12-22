#import "store.h"
#import <Security/oidsalg.h>
#import <Security/SecPolicySearch.h>

extern void SecPolicySetOptionsValue(SecPolicyRef, CFStringRef, CFTypeRef);

static const struct {
    const CSSM_OID *oid;
    unsigned code;
} policies[] = {{&CSSMOID_APPLE_X509_BASIC, 2},
                {&CSSMOID_APPLE_TP_SSL, 3},
                {&CSSMOID_APPLE_TP_SMIME, 8},
                {&CSSMOID_APPLE_TP_EAP, 9},
                {&CSSMOID_APPLE_TP_SW_UPDATE_SIGNING, 10},
                {&CSSMOID_APPLE_TP_IP_SEC, 11},
                {&CSSMOID_APPLE_TP_ICHAT, 12},
                {&CSSMOID_APPLE_TP_RESOURCE_SIGN, 13},
                {&CSSMOID_APPLE_TP_PKINIT_CLIENT, 14},
                {&CSSMOID_APPLE_TP_PKINIT_SERVER, 15},
                {&CSSMOID_APPLE_TP_CODE_SIGNING, 16},
                {&CSSMOID_APPLE_TP_PACKAGE_SIGNING, 17},
                {&CSSMOID_APPLE_TP_APPLEID_SHARING, 18},
                {&CSSMOID_APPLE_TP_MACAPPSTORE_RECEIPT, 19},
                {&CSSMOID_APPLE_TP_TIMESTAMPING, 20}};

static NSString *policyID(unsigned code) {
    return [NSString stringWithFormat:@"1.2.840.113635.100.1.%u", code];
}

static NSString *policyIdentifier(SecPolicyRef policy) {
    NSDictionary *properties = CFBridgingRelease(SecPolicyCopyProperties(policy));
    return properties[Obj(kSecPolicyOid)];
}

SEC OSStatus SecPolicyCopy(CSSM_CERT_TYPE type, const CSSM_OID *oid, SecPolicyRef *result) {
    if (type != CSSM_CERT_X_509v3 || !oid) {
        return errSecParam;
    }
    for (size_t i = 0; i < sizeof(policies) / sizeof(*policies); i++) {
        const CSSM_OID *value = policies[i].oid;
        if (value->Length == oid->Length && !memcmp(value->Data, oid->Data, value->Length)) {
            *result = SecPolicyCreateWithProperties(Ref(CFStringRef, policyID(policies[i].code)), NULL);
            return *result ? 0 : errSecUnknownFormat;
        }
    }
    return errSecItemNotFound;
}

SEC OSStatus SecPolicyGetOID(SecPolicyRef policy, CSSM_OID *oid) {
    NSString *identifier = policyIdentifier(policy);
    for (size_t i = 0; i < sizeof(policies) / sizeof(*policies); i++) {
        if ([identifier isEqual:policyID(policies[i].code)]) {
            *oid = *policies[i].oid;
            return 0;
        }
    }
    return errSecItemNotFound;
}

SEC OSStatus SecPolicySetValue(SecPolicyRef policy, const CSSM_DATA *value) {
    NSString *identifier = policyIdentifier(policy);
    if ([identifier isEqual:policyID(3)] && value->Length == sizeof(CSSM_APPLE_TP_SSL_OPTIONS)) {
        const CSSM_APPLE_TP_SSL_OPTIONS *ssl = (void *)value->Data;
        if (ssl->ServerName && ssl->ServerNameLen) {
            NSString *name = [[NSString alloc] initWithBytes:ssl->ServerName
                                                      length:ssl->ServerNameLen
                                                    encoding:NSUTF8StringEncoding];
            if (!name) {
                return errSecParam;
            }
            SecPolicySetOptionsValue(policy, CFSTR("SSLHostname"), Ref(CFStringRef, name));
        }
        if (ssl->Flags & CSSM_APPLE_TP_SSL_CLIENT) {
            SecPolicySetOptionsValue(policy, CFSTR("ExtendedKeyUsage"), Ref(CFArrayRef, @[ @"1.3.6.1.5.5.7.3.2" ]));
        }
    } else if ([identifier isEqual:policyID(8)] && value->Length == sizeof(CSSM_APPLE_TP_SMIME_OPTIONS)) {
        const CSSM_APPLE_TP_SMIME_OPTIONS *smime = (void *)value->Data;
        if (smime->SenderEmail && smime->SenderEmailLen) {
            NSString *email = [[NSString alloc] initWithBytes:smime->SenderEmail
                                                       length:smime->SenderEmailLen
                                                     encoding:NSUTF8StringEncoding];
            if (!email) {
                return errSecParam;
            }
            SecPolicySetOptionsValue(policy, CFSTR("email"), Ref(CFStringRef, email));
        }
    } else {
        return errSecParam;
    }
    return 0;
}

SEC OSStatus SecPolicySearchCreate(CSSM_CERT_TYPE type, const CSSM_OID *oid, const CSSM_DATA *value,
                                   SecPolicySearchRef *result) {
    SecPolicyRef policy = NULL;
    OSStatus status = SecPolicyCopy(type, oid, &policy);
    if (status) {
        return status;
    }
    if (value) {
        status = SecPolicySetValue(policy, value);
    }
    if (!status) {
        *result = CopyRef(SecPolicySearchRef, [@[ Obj(policy) ] objectEnumerator]);
    }
    CFRelease(policy);
    return status;
}

SEC OSStatus SecPolicySearchCopyNext(SecPolicySearchRef search, SecPolicyRef *out) {
    id policy = [Obj(search) nextObject];
    if (!policy) {
        return errSecItemNotFound;
    }
    *out = CopyRef(SecPolicyRef, policy);
    return 0;
}

SEC OSStatus SecTrustSetParameters(SecTrustRef trust, CSSM_TP_ACTION action, CFDataRef data) {
    if (action != CSSM_TP_ACTION_DEFAULT || CFDataGetLength(data) < (CFIndex)sizeof(CSSM_APPLE_TP_ACTION_DATA)) {
        return errSecParam;
    }
    CSSM_APPLE_TP_ACTION_DATA value;
    memcpy(&value, CFDataGetBytePtr(data), sizeof(value));
    return SecTrustSetNetworkFetchAllowed(trust, (value.ActionFlags & CSSM_TP_ACTION_FETCH_CERT_FROM_NET) != 0);
}

SEC OSStatus SecTrustGetCssmResultCode(SecTrustRef trust, OSStatus *result) {
    CFErrorRef error = NULL;
    *result = SecTrustEvaluateWithError(trust, &error) ? 0 : error ? (OSStatus)CFErrorGetCode(error) : errSecNotTrusted;
    if (error) {
        CFRelease(error);
    }
    return 0;
}
