#import "timestamp.h"
#import <Security/Security.h>

#include <openssl/cms.h>
#include <openssl/ts.h>

extern OSStatus SecCMSVerify(CFDataRef, CFDataRef, CFTypeRef, SecTrustRef *, CFDataRef *);
extern CFArrayRef SecTrustGetAppleAnchors(void);

static NSDate *timestamp_date(NSData *content, ASN1_OCTET_STRING *signature) {
    const unsigned char *bytes = content.bytes;
    TS_TST_INFO *info = d2i_TS_TST_INFO(nullptr, &bytes, content.length);
    if (!info) {
        return nil;
    }
    TS_MSG_IMPRINT *imprint = TS_TST_INFO_get_msg_imprint(info);
    const ASN1_OBJECT *algorithm;
    X509_ALGOR_get0(&algorithm, nullptr, nullptr, TS_MSG_IMPRINT_get_algo(imprint));
    // Apple Security's verifyTSTInfo accepts only SHA-1 and SHA-256 message imprints.
    const EVP_MD *digest = nullptr;
    switch (OBJ_obj2nid(algorithm)) {
    case NID_sha1:
        digest = EVP_sha1();
        break;
    case NID_sha256:
        digest = EVP_sha256();
        break;
    }
    ASN1_OCTET_STRING *expected = TS_MSG_IMPRINT_get_msg(imprint);
    uint8_t hash[EVP_MAX_MD_SIZE];
    unsigned length;
    struct tm time;
    NSDate *date = nil;
    if (bytes == (const uint8_t *)content.bytes + content.length && TS_TST_INFO_get_version(info) == 1 && digest &&
        EVP_Digest(ASN1_STRING_get0_data(signature), ASN1_STRING_length(signature), hash, &length, digest, nullptr) &&
        length == (unsigned)ASN1_STRING_length(expected) && !memcmp(hash, ASN1_STRING_get0_data(expected), length) &&
        ASN1_TIME_to_tm(TS_TST_INFO_get_time(info), &time)) {
        date = [NSDate dateWithTimeIntervalSince1970:timegm(&time)];
    }
    TS_TST_INFO_free(info);
    return date;
}

static OSStatus check_authority(SecTrustRef signer, SecPolicyRef policy, NSDate *date, NSArray *certificates) {
    CFDateRef moment = (__bridge CFDateRef)date;
    OSStatus status = SecTrustSetNetworkFetchAllowed(signer, false);
    if (!status) {
        status = SecTrustSetVerifyDate(signer, moment);
    }
    if (status) {
        return status;
    }
    NSArray *chain = CFBridgingRelease(SecTrustCopyCertificateChain(signer));
    if (!chain.count) {
        return errSecTimestampNotTrusted;
    }

    // StaticCode.cpp requires an Apple timestamp authority for Apple-anchored signatures.
    NSArray *apple = (__bridge NSArray *)SecTrustGetAppleAnchors();
    bool appleTSA = [apple containsObject:chain.lastObject];
    if (!appleTSA && [apple containsObject:certificates.lastObject]) {
        return errSecTimestampNotTrusted;
    }

    // SecCMSVerify creates a host trust object. Rebuild the chain under the container's trust settings.
    SecTrustRef trust;
    status = SecTrustCreateWithCertificates((__bridge CFArrayRef)chain, policy, &trust);
    if (status) {
        return status;
    }
    if (appleTSA) {
        status = SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef) @[ chain.lastObject ]);
    }
    if (!status) {
        status = SecTrustSetNetworkFetchAllowed(trust, false);
    }
    if (!status) {
        status = SecTrustSetVerifyDate(trust, moment);
    }
    if (!status && !SecTrustEvaluateWithError(trust, nullptr)) {
        status = errSecTimestampNotTrusted;
    }
    CFRelease(trust);
    return status;
}

static OSStatus verify_token(CMS_SignerInfo *signer, NSArray *certificates, NSDate **timestamp) {
    ASN1_OBJECT *oid = OBJ_nid2obj(NID_id_smime_aa_timeStampToken);
    if (CMS_unsigned_get_attr_by_OBJ(signer, oid, -1) < 0) {
        return 0;
    }
    ASN1_STRING *encoded = CMS_unsigned_get0_data_by_OBJ(signer, oid, -3, V_ASN1_SEQUENCE);
    if (!encoded) {
        return errSecTimestampInvalid;
    }
    NSData *token = [NSData dataWithBytes:ASN1_STRING_get0_data(encoded) length:ASN1_STRING_length(encoded)];
    const unsigned char *bytes = token.bytes;
    CMS_ContentInfo *message = d2i_CMS_ContentInfo(nullptr, &bytes, token.length);
    if (!message) {
        return errSecTimestampInvalid;
    }
    const ASN1_OBJECT *type = CMS_get0_eContentType(message);
    bool valid = bytes == (const uint8_t *)token.bytes + token.length && type &&
                 OBJ_obj2nid(type) == NID_id_smime_ct_TSTInfo &&
                 sk_CMS_SignerInfo_num(CMS_get0_SignerInfos(message)) == 1;
    CMS_ContentInfo_free(message);
    if (!valid) {
        return errSecTimestampInvalid;
    }

    SecPolicyRef policy = SecPolicyCreateWithProperties(kSecPolicyAppleTimeStamping, nullptr);
    if (!policy) {
        return errSecInternalComponent;
    }
    SecTrustRef authority = nullptr;
    CFDataRef content = nullptr;
    OSStatus status = SecCMSVerify((__bridge CFDataRef)token, nullptr, policy, &authority, &content);
    NSData *payload = CFBridgingRelease(content);
    NSDate *date = nil;
    if (!status && authority && payload.length) {
        date = timestamp_date(payload, CMS_SignerInfo_get0_signature(signer));
    }
    status = date ? check_authority(authority, policy, date, certificates) : errSecTimestampInvalid;
    if (authority) {
        CFRelease(authority);
    }
    CFRelease(policy);
    if (!status) {
        *timestamp = date;
    }
    return status;
}

OSStatus signing_timestamp(NSData *cms, NSArray *certificates, NSDate **timestamp) {
    *timestamp = nil;
    if (!cms.length) {
        return 0;
    }
    const unsigned char *bytes = cms.bytes;
    CMS_ContentInfo *message = d2i_CMS_ContentInfo(nullptr, &bytes, cms.length);
    if (!message) {
        return errSecCSSignatureFailed;
    }
    CMS_SignerInfo *signer = sk_CMS_SignerInfo_value(CMS_get0_SignerInfos(message), 0);
    OSStatus status = signer ? verify_token(signer, certificates, timestamp) : errSecCSSignatureFailed;
    CMS_ContentInfo_free(message);
    return status;
}
