#pragma once

#include <Security/Security.h>
#include <Security/SecTrustSettings.h>
#include <libDER/DERItem.h>

#define ASN1_GENERALIZED_TIME SEC_ASN1_GENERALIZED_TIME
#define CODESIGN_EVAL_REQINT_START(...)
#define CODESIGN_EVAL_REQINT_END(...)
#define CODESIGN_EVAL_REQINT_OP(...)
#define CODESIGN_EVAL_REQINT_UNKNOWN_FALSE(...)
#define CODESIGN_EVAL_REQINT_UNKNOWN_SKIPPED(...)
#define CODESIGN_EVAL_REQINT_FRAGMENT_LOAD_ENABLED() false
#define CODESIGN_EVAL_REQINT_FRAGMENT_LOAD(...)
#define CODESIGN_EVAL_REQINT_FRAGMENT_HIT(...)

extern "C" {
CFArrayRef SecTrustGetAppleAnchors(void);
const UInt8 *SecCertificateGetBytePtr(SecCertificateRef);
CFIndex SecCertificateGetLength(SecCertificateRef);
CFStringRef SecCertificateCopySubjectAttributeValue(SecCertificateRef, DERItem *);
CFDataRef SecCertificateCopyExtensionValue(SecCertificateRef, CFTypeRef, bool *);
bool SecPolicyCheckCertCertificatePolicy(SecCertificateRef, CFTypeRef);
SecTrustSettingsResult requirementTrustSetting(SecCertificateRef, bool);
}

#define SUBJECT_OID(name, ...)                                                                                         \
    static DERByte name##Bytes[] = {__VA_ARGS__};                                                                      \
    static const DERItem name = {name##Bytes, sizeof(name##Bytes)}
SUBJECT_OID(oidCollectiveOrganizationName, 0x55, 4, 10, 1);
SUBJECT_OID(oidCollectiveOrganizationalUnitName, 0x55, 4, 11, 1);
SUBJECT_OID(oidCollectiveStateOrProvinceName, 0x55, 4, 8, 1);
SUBJECT_OID(oidStreetAddress, 0x55, 4, 9);
SUBJECT_OID(oidCollectiveStreetAddress, 0x55, 4, 9, 1);
SUBJECT_OID(oidUserId, 9, 0x92, 0x26, 0x89, 0x93, 0xf2, 0x2c, 100, 1, 1);
#undef SUBJECT_OID
