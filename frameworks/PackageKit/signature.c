#include "signature.h"

#include <Security/Security.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern CFArrayRef SecTrustGetAppleAnchors(void);
extern SecPolicyRef SecPolicyCreateAppleSWUpdateSigning(void);
extern OSStatus SecCMSVerify(CFDataRef message, CFDataRef content, CFTypeRef policy, SecTrustRef *trust,
                             CFDataRef *attached);
extern bool SecCertificateHasMarkerExtension(SecCertificateRef certificate, CFTypeRef oid);

static xar_signature_t find_signature(xar_t archive, const char *type) {
    xar_signature_t signature = xar_signature_first(archive);
    while (signature && strcmp(xar_signature_type(signature), type) != 0) {
        signature = xar_signature_next(signature);
    }
    return signature;
}

static CFArrayRef copy_certificates(xar_signature_t signature) {
    CFMutableArrayRef certificates = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (int index = 0; index < xar_signature_get_x509certificate_count(signature); ++index) {
        const uint8_t *bytes;
        uint32_t length;
        if (xar_signature_get_x509certificate_data(signature, index, &bytes, &length) != 0) {
            continue;
        }
        CFDataRef data = CFDataCreate(nullptr, bytes, length);
        SecCertificateRef certificate = SecCertificateCreateWithData(nullptr, data);
        CFRelease(data);
        if (certificate) {
            CFArrayAppendValue(certificates, certificate);
            CFRelease(certificate);
        }
    }
    return certificates;
}

static SecKeyAlgorithm signature_algorithm(xar_t archive) {
    switch (xar_get_toc_checksum_type(archive)) {
    case XAR_CKSUM_SHA1:
        return kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA1;
    case XAR_CKSUM_SHA256:
        return kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256;
    case XAR_CKSUM_SHA512:
        return kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA512;
    default:
        return nullptr;
    }
}

static CFDataRef copy_signature(xar_signature_t signature) {
    uint8_t *bytes = nullptr;
    uint32_t size = 0;
    if (xar_signature_copy_signed_data(signature, nullptr, nullptr, &bytes, &size, nullptr) != 0) {
        free(bytes);
        return nullptr;
    }
    return CFDataCreateWithBytesNoCopy(nullptr, bytes, size, kCFAllocatorMalloc);
}

static CFArrayRef verify_rsa(xar_t archive, xar_signature_t signature, CFDataRef digest, CFDataRef value) {
    CFArrayRef certificates = copy_certificates(signature);
    SecKeyRef key = CFArrayGetCount(certificates) > 0
                        ? SecCertificateCopyKey((SecCertificateRef)CFArrayGetValueAtIndex(certificates, 0))
                        : nullptr;
    SecKeyAlgorithm algorithm = signature_algorithm(archive);
    bool verified = key && algorithm && SecKeyVerifySignature(key, algorithm, digest, value, nullptr);
    if (key) {
        CFRelease(key);
    }
    if (!verified) {
        CFRelease(certificates);
        return nullptr;
    }
    return certificates;
}

static CFArrayRef verify_cms(CFDataRef digest, CFDataRef message) {
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = nullptr;
    OSStatus status = SecCMSVerify(message, digest, policy, &trust, nullptr);
    CFArrayRef certificates = status == errSecSuccess && trust ? SecTrustCopyCertificateChain(trust) : nullptr;
    CFRelease(policy);
    if (trust) {
        CFRelease(trust);
    }
    return certificates;
}

// Returns the certificates of the signer, the own one first, if the signature is valid.
static CFArrayRef verify_signature(xar_t archive) {
    size_t digest_size;
    void *bytes = xar_get_toc_checksum(archive, &digest_size);
    if (!bytes) {
        return nullptr;
    }
    CFDataRef digest = CFDataCreateWithBytesNoCopy(nullptr, bytes, (CFIndex)digest_size, kCFAllocatorMalloc);
    CFArrayRef certificates = nullptr;
    // Archives have either signature or both.
    xar_signature_t rsa = find_signature(archive, "RSA");
    xar_signature_t signature = rsa ?: find_signature(archive, "CMS");
    CFDataRef value = signature ? copy_signature(signature) : nullptr;
    if (value) {
        certificates = rsa ? verify_rsa(archive, rsa, digest, value) : verify_cms(digest, value);
        CFRelease(value);
    }
    CFRelease(digest);
    return certificates;
}

static OSStatus evaluate(SecTrustRef trust, SecPolicyRef policy) {
    OSStatus status = SecTrustSetPolicies(trust, policy);
    CFRelease(policy);
    CFErrorRef error = nullptr;
    if (status == errSecSuccess && !SecTrustEvaluateWithError(trust, &error)) {
        status = (OSStatus)CFErrorGetCode(error);
        CFRelease(error);
    }
    return status;
}

// The level of a certificate that Apple issued to a developer or uses for the App Store.
static trust_level issued_level(CFArrayRef certificates) {
    static const struct {
        trust_level level;
        CFStringRef authority, certificate;
    } kinds[] = {
        {TRUST_APP_STORE, CFSTR("1.2.840.113635.100.6.2.1"), CFSTR("1.2.840.113635.100.6.1.10")},
        {TRUST_APP_STORE_DEVELOPMENT, CFSTR("1.2.840.113635.100.6.2.1"), CFSTR("1.2.840.113635.100.6.1.10.1")},
        {TRUST_DEVELOPER_ID, CFSTR("1.2.840.113635.100.6.2.6"), CFSTR("1.2.840.113635.100.6.1.14")},
        {TRUST_TESTFLIGHT, CFSTR("1.2.840.113635.100.6.2.1"), CFSTR("1.2.840.113635.100.6.1.25.1")},
        {TRUST_TESTFLIGHT_DEVELOPMENT, CFSTR("1.2.840.113635.100.6.2.1"), CFSTR("1.2.840.113635.100.6.1.25.2")},
        {TRUST_DEVELOPER, CFSTR("1.2.840.113635.100.6.2.1"), CFSTR("1.2.840.113635.100.6.1.8")},
    };
    if (CFArrayGetCount(certificates) != 3) {
        return TRUST_NOT_TRUSTED;
    }
    SecCertificateRef certificate = (SecCertificateRef)CFArrayGetValueAtIndex(certificates, 0);
    SecCertificateRef authority = (SecCertificateRef)CFArrayGetValueAtIndex(certificates, 1);
    for (size_t index = 0; index < sizeof(kinds) / sizeof(*kinds); ++index) {
        if (SecCertificateHasMarkerExtension(authority, kinds[index].authority) &&
            SecCertificateHasMarkerExtension(certificate, kinds[index].certificate)) {
            return kinds[index].level;
        }
    }
    return TRUST_NOT_TRUSTED;
}

static CFDateRef creation_date(xar_t archive) {
    const char *text;
    struct tm time = {};
    if (xar_prop_get((xar_file_t)archive, "creation-time", &text) != 0 || !strptime(text, "%FT%T", &time)) {
        return nullptr;
    }
    return CFDateCreate(nullptr, (CFAbsoluteTime)timegm(&time) - kCFAbsoluteTimeIntervalSince1970);
}

static trust_level evaluate_level(xar_t archive, SecTrustRef trust) {
    SecTrustSetAnchorCertificates(trust, SecTrustGetAppleAnchors());
    if (evaluate(trust, SecPolicyCreateAppleSWUpdateSigning()) == errSecSuccess) {
        return TRUST_APPLE_SOFTWARE;
    }
    if (evaluate(trust, SecPolicyCreateBasicX509()) == errSecSuccess) {
        CFArrayRef chain = SecTrustCopyCertificateChain(trust);
        trust_level level = issued_level(chain);
        CFRelease(chain);
        if (level != TRUST_NOT_TRUSTED) {
            return level;
        }
    }
    SecTrustSetAnchorCertificates(trust, nullptr);
    OSStatus status = evaluate(trust, SecPolicyCreateBasicX509());
    if (status == errSecSuccess) {
        return TRUST_SYSTEM;
    }
    CFDateRef created = creation_date(archive);
    if (created) {
        SecTrustSetVerifyDate(trust, created);
        CFRelease(created);
        if (evaluate(trust, SecPolicyCreateBasicX509()) == errSecSuccess) {
            return TRUST_EXPIRED_CERTIFICATE;
        }
    }
    return status == errSecCertificateRevoked ? TRUST_REVOKED : TRUST_NOT_TRUSTED;
}

trust_level archive_trust(xar_t archive, CFArrayRef *certificates) {
    if (certificates) {
        *certificates = nullptr;
    }
    if (!xar_signature_first(archive)) {
        return TRUST_NOT_SIGNED;
    }
    CFArrayRef chain = verify_signature(archive);
    if (!chain) {
        return TRUST_INVALID_SIGNATURE;
    }
    trust_level level = TRUST_NOT_TRUSTED;
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust;
    if (SecTrustCreateWithCertificates(chain, policy, &trust) == errSecSuccess) {
        level = evaluate_level(archive, trust);
        CFRelease(trust);
    }
    CFRelease(policy);
    if (certificates) {
        *certificates = chain;
    } else {
        CFRelease(chain);
    }
    return level;
}

bool archive_verify(xar_t archive) {
    xar_iter_t iterator = xar_iter_new();
    bool verified = true;
    for (xar_file_t file = xar_file_first(archive, iterator); file && verified; file = xar_file_next(iterator)) {
        verified = xar_verify(archive, file) == 0;
    }
    xar_iter_free(iterator);
    return verified;
}
