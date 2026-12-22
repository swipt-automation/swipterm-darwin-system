#pragma once

#include <Security/Security.h>
#include <AssertMacros.h>
#include <CommonCrypto/CommonRandom.h>
#include <utilities/SecCFRelease.h>

#undef APPLE_OID
#define CCRandomCopyBytes(r, bytes, n) CCRandomGenerateBytes(bytes, n)
#define require_quiet __Require_Quiet
#define require_noerr __Require_noErr
#define require_action __Require_Action
#define require_noerr_action __Require_noErr_Action
#define require __Require
#define require_action_quiet __Require_Action_Quiet
#define require_noerr_quiet __Require_noErr_Quiet
#define errSecInternal errSecInternalComponent

extern CFAbsoluteTime SecAbsoluteTimeFromDateContentWithError(uintptr_t, const uint8_t *, size_t, CFErrorRef *);
extern OSStatus SecCertificateFindByEmail(CFTypeRef, const char *, SecCertificateRef *);
extern OSStatus SecCertificateFindByIssuerAndSN(CFTypeRef, const CSSM_DATA *, const CSSM_DATA *, SecCertificateRef *);
extern OSStatus SecCertificateFindBySubjectKeyID(CFTypeRef, const CSSM_DATA *, SecCertificateRef *);
extern CFDataRef SecCertificateCopyIssuerSequence(SecCertificateRef);
extern CFDataRef SecCertificateGetSubjectKeyID(SecCertificateRef);
extern OSStatus SecCertificateIsSelfSigned(SecCertificateRef, Boolean *);
extern bool SecCertificateIsValid(SecCertificateRef, CFAbsoluteTime);
extern CFArrayRef SecCertificateCopyRFC822Names(SecCertificateRef);
extern CFAbsoluteTime SecCertificateNotValidBefore(SecCertificateRef);
extern CFAbsoluteTime SecCertificateNotValidAfter(SecCertificateRef);
extern OSStatus SecCertificateGetEmailAddress(SecCertificateRef, CFStringRef *);
extern SecPolicyRef SecPolicyCreateOCSPSigner(void);
extern CFArrayRef SecPolicyCreateAppleTimeStampingAndRevocationPolicies(CFTypeRef);
extern const SecKeyAlgorithm kSecKeyAlgorithmRSASignatureDigestPKCS1v15MD5;
extern const SecKeyAlgorithm kSecKeyAlgorithmRSASignatureMessagePKCS1v15MD5;
extern OSStatus SecKeyGetAlgorithmID(SecKeyRef, const CSSM_X509_ALGORITHM_IDENTIFIER **);
extern OSStatus SecKeyEncrypt(SecKeyRef, SecPadding, const uint8_t *, size_t, uint8_t *, size_t *);
extern OSStatus SecKeyDecrypt(SecKeyRef, SecPadding, const uint8_t *, size_t, uint8_t *, size_t *);

enum { kSecKeyEncryptedDataSize = 2 };

extern size_t SecKeyGetSize(SecKeyRef, int);

static inline Boolean isNumber(CFTypeRef value) {
    return value && CFGetTypeID(value) == CFNumberGetTypeID();
}

static inline Boolean isData(CFTypeRef value) {
    return value && CFGetTypeID(value) == CFDataGetTypeID();
}

static inline void applyPair(const void *key, const void *value, void *context) {
    ((void (^)(const void *, const void *))context)(key, value);
}

static inline void CFDictionaryForEach(CFDictionaryRef dict, void (^body)(const void *, const void *)) {
    CFDictionaryApplyFunction(dict, applyPair, (void *)body);
}

#pragma GCC visibility push(default)
#include <Security/SecCmsBase.h>
#include <Security/SecCmsContentInfo.h>
#include <Security/SecCmsDecoder.h>
#include <Security/SecCmsDigestContext.h>
#include <Security/SecCmsDigestedData.h>
#include <Security/SecCmsEncoder.h>
#include <Security/SecCmsEncryptedData.h>
#include <Security/SecCmsEnvelopedData.h>
#include <Security/SecCmsMessage.h>
#include <Security/SecCmsRecipientInfo.h>
#include <Security/SecCmsSignedData.h>
#include <Security/SecCmsSignerInfo.h>
#include <Security/SecSMIME.h>
#include <Security/tsaSupport.h>
#pragma GCC visibility pop
