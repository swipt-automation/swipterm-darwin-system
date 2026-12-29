#import "store.h"
#import <Security/oidsalg.h>
#import <Security/SecPolicySearch.h>

extern SInt32 *SecTrustCopyStatusCodes(SecTrustRef, CFIndex, CFIndex *);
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
    (void)action;
    CSSM_APPLE_TP_ACTION_DATA value = {0};
    if (data) {
        CFDataGetBytes(data, CFRangeMake(0, MIN(CFDataGetLength(data), (CFIndex)sizeof(value))), (UInt8 *)&value);
    }
    return SecTrustSetOptions(trust, value.ActionFlags);
}

static unsigned severity(CSSM_RETURN code) {
    switch (code) {
    case CSSMERR_TP_CERT_REVOKED:
    case CSSMERR_APPLETP_TRUST_SETTING_DENY:
        return 1;
    case CSSMERR_APPLETP_NO_BASIC_CONSTRAINTS:
    case CSSMERR_APPLETP_UNKNOWN_QUAL_CERT_STATEMENT:
    case CSSMERR_APPLETP_INVALID_EMPTY_SUBJECT:
    case CSSMERR_APPLETP_INVALID_AUTHORITY_ID:
    case CSSMERR_TP_INVALID_CERTIFICATE:
    case CSSMERR_APPLETP_UNKNOWN_CRITICAL_EXTEN:
        return 2;
    case CSSMERR_TP_CERT_EXPIRED:
        return 3;
    case CSSMERR_TP_NOT_TRUSTED:
    case CSSMERR_APPLETP_CS_BAD_CERT_CHAIN_LENGTH:
        return 4;
    default:
        return 5;
    }
}

SEC OSStatus SecTrustGetCssmResultCode(SecTrustRef trust, OSStatus *result) {
    if (!trust || !result) {
        return errSecParam;
    }
    *result = 0;
    SecTrustResultType trusted = kSecTrustResultInvalid;
    SecTrustGetTrustResult(trust, &trusted);
    if (trusted == kSecTrustResultProceed || trusted == kSecTrustResultUnspecified) {
        return 0;
    }
    unsigned best = UINT_MAX;
    for (CFIndex i = 0, count = SecTrustGetCertificateCount(trust); i < count; i++) {
        CFIndex length;
        SInt32 *codes = SecTrustCopyStatusCodes(trust, i, &length);
        for (CFIndex j = 0; codes && j < length; j++) {
            unsigned priority = severity(codes[j]);
            if (priority < best) {
                best = priority;
                *result = codes[j];
            }
        }
        free(codes);
    }
    return 0;
}
