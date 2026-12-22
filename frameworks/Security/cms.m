#import "store.h"
#include <Security/oidsalg.h>

extern CFDataRef SecCertificateCopyIssuerSequence(SecCertificateRef);
extern CFDataRef SecCertificateGetSubjectKeyID(SecCertificateRef);

static BOOL sameData(CFDataRef data, const CSSM_DATA *value) {
    return data && value && value->Data && value->Length == (size_t)CFDataGetLength(data) &&
           !memcmp(CFDataGetBytePtr(data), value->Data, value->Length);
}

static OSStatus findCertificate(CFTypeRef refs, SecCertificateRef *result, BOOL (^matches)(SecCertificateRef)) {
    if (!result) {
        return errSecParam;
    }
    SecKeychainSearchRef search = NULL;
    OSStatus status = SecKeychainSearchCreateFromAttributes(refs, kSecCertificateItemClass, NULL, &search);
    if (status) {
        return status;
    }
    SecCertificateRef cert = NULL;
    while (!(status = SecKeychainSearchCopyNext(search, (SecKeychainItemRef *)&cert))) {
        if (matches(cert)) {
            *result = cert;
            break;
        }
        CFRelease(cert);
    }
    CFRelease(search);
    return status;
}

SEC OSStatus SecCertificateFindBySubjectKeyID(CFTypeRef refs, const CSSM_DATA *keyID, SecCertificateRef *result) {
    if (!keyID) {
        return errSecParam;
    }
    return findCertificate(
        refs, result, ^BOOL(SecCertificateRef cert) { return sameData(SecCertificateGetSubjectKeyID(cert), keyID); });
}

SEC OSStatus SecCertificateFindByIssuerAndSN(CFTypeRef refs, const CSSM_DATA *issuer, const CSSM_DATA *serial,
                                             SecCertificateRef *result) {
    if (!issuer || !serial) {
        return errSecParam;
    }
    return findCertificate(refs, result, ^BOOL(SecCertificateRef cert) {
        CFDataRef sn = SecCertificateCopySerialNumberData(cert, NULL);
        BOOL match = sameData(sn, serial);
        if (sn) {
            CFRelease(sn);
        }
        if (!match) {
            return NO;
        }
        CFDataRef name = SecCertificateCopyIssuerSequence(cert);
        match = sameData(name, issuer);
        if (name) {
            CFRelease(name);
        }
        return match;
    });
}

SEC OSStatus SecCertificateGetEmailAddress(SecCertificateRef cert, CFStringRef *email) {
    if (!cert || !email) {
        return errSecParam;
    }
    CFArrayRef addresses = NULL;
    OSStatus status = SecCertificateCopyEmailAddresses(cert, &addresses);
    if (status) {
        return status;
    }
    *email = CopyRef(CFStringRef, [CFBridgingRelease(addresses) firstObject]);
    return *email ? 0 : errSecItemNotFound;
}

SEC OSStatus SecKeyGetAlgorithmID(SecKeyRef key, const CSSM_X509_ALGORITHM_IDENTIFIER **result) {
    if (!key || !result) {
        return errSecParam;
    }
    static CSSM_X509_ALGORITHM_IDENTIFIER rsa, ec, dsa;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rsa.algorithm = CSSMOID_RSA;
        ec.algorithm = CSSMOID_ecPublicKey;
        dsa.algorithm = CSSMOID_DSA;
    });
    NSDictionary *attrs = CFBridgingRelease(SecKeyCopyAttributes(key));
    id type = attrs[Obj(kSecAttrKeyType)];
    if ([type isEqual:Obj(kSecAttrKeyTypeRSA)]) {
        *result = &rsa;
    } else if ([type isEqual:Obj(kSecAttrKeyTypeECSECPrimeRandom)]) {
        *result = &ec;
    } else if ([type intValue] == CSSM_ALGID_DSA) {
        *result = &dsa;
    } else {
        return errSecInvalidAlgorithm;
    }
    return 0;
}

SEC OSStatus SecCertificateGetAlgorithmID(SecCertificateRef cert, const CSSM_X509_ALGORITHM_IDENTIFIER **result) {
    if (!cert || !result) {
        return errSecParam;
    }
    SecKeyRef key = SecCertificateCopyKey(cert);
    if (!key) {
        return errSecInvalidKeyFormat;
    }
    OSStatus status = SecKeyGetAlgorithmID(key, result);
    CFRelease(key);
    return status;
}
