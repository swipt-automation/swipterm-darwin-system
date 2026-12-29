#pragma once

#include <Security/Security.h>
#include <Security/SecKeychainSearch.h>
#include <Security/SecTrustSettings.h>
#include <utilities/SecCFRelease.h>
#include <utilities/fileIo.h>

#define cssmPerror sec_perror
#define cssmErrorString sec_errstr
extern const char *sec_errstr(int);
extern void sec_perror(const char *, int);
extern OSStatus SecKeychainCopyLogin(SecKeychainRef *);
extern OSStatus SecKeychainCopySalt(SecKeychainRef, CFDataRef *);
extern OSStatus SecKeychainGetKeychainVersion(SecKeychainRef, UInt32 *);
extern OSStatus SecKeychainChangePassword(SecKeychainRef, UInt32, const void *, UInt32, const void *);
extern OSStatus SecTrustedApplicationCreateApplicationGroup(const char *, SecCertificateRef,
                                                            SecTrustedApplicationRef *);
extern OSStatus SecTrustedApplicationCopyRequirement(SecTrustedApplicationRef, SecRequirementRef *);
extern OSStatus SecTrustedApplicationValidateWithPath(SecTrustedApplicationRef, const char *);
extern OSStatus SecKeychainItemSetAccessWithPassword(SecKeychainItemRef, SecAccessRef, UInt32, const void *);
extern OSStatus SecKeychainItemSetExtendedAttribute(SecKeychainItemRef, CFStringRef, CFDataRef);
extern OSStatus SecTrustSettingsSetTrustSettingsExternal(CFDataRef, SecCertificateRef, CFTypeRef, CFDataRef *);
extern CFDataRef SecCertificateCopySHA256Digest(SecCertificateRef);
extern CFDataRef SecCertificateGetSHA1Digest(SecCertificateRef);
extern CFDataRef SecCertificateCopyPublicKeySHA1Digest(SecCertificateRef);
extern const UInt8 *SecCertificateGetBytePtr(SecCertificateRef);
extern CFIndex SecCertificateGetLength(SecCertificateRef);
extern OSStatus SecKeychainSearchCreateForCertificateByEmail(CFTypeRef, const char *, SecKeychainSearchRef *);
extern OSStatus SecCertificateFindByEmail(CFTypeRef, const char *, SecCertificateRef *);
#include <Security/SecIdentitySearch.h>
#include <CommonCrypto/CommonDigest.h>

enum { kSecRevocationOnlineCheck = 1 << 5, kAuthorizationFlagLeastPrivileged = 1 << 5 };

extern OSStatus SecPolicyCopy(CSSM_CERT_TYPE, const CSSM_OID *, SecPolicyRef *);
extern OSStatus SecIdentitySearchCreateWithPolicy(SecPolicyRef, CFStringRef, uint32, CFTypeRef, Boolean,
                                                  SecIdentitySearchRef *);
#include <AssertMacros.h>
#define require_quiet __Require_Quiet
extern CFDictionaryRef SecAccessControlGetConstraints(SecAccessControlRef);
extern CFTypeRef SecAccessControlGetProtection(SecAccessControlRef);
extern CFDataRef SecKeyCopySubjectPublicKeyInfo(SecKeyRef);
extern OSStatus SecRequirementEvaluate(SecRequirementRef, CFArrayRef, CFDictionaryRef, SecCSFlags);
extern Boolean SecTranslocateIsTranslocatedURL(CFURLRef, Boolean *, CFErrorRef *);
extern Boolean SecTranslocateURLShouldRunTranslocated(CFURLRef, Boolean *, CFErrorRef *);
extern CFURLRef SecTranslocateCreateOriginalPathForURL(CFURLRef, CFErrorRef *);
extern OSStatus SecCertificateFindBySubjectKeyID(CFTypeRef, const CSSM_DATA *, SecCertificateRef *);
