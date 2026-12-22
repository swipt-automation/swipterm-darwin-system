#import "codesign.h"
#import "codesign_settings.h"
#import <Security/SecRequirementPriv.h>

extern CFArrayRef SecCertificateCopyOrganizationalUnit(SecCertificateRef);
extern OSStatus SecCertificateIsSelfSigned(SecCertificateRef, Boolean *);
extern SecPolicyRef SecPolicyCreateAppleSoftwareSigning(void);
extern SecPolicyRef SecPolicyCreateCodeSigning(void);
extern void SecPolicySetOptionsValue(SecPolicyRef, CFStringRef, CFTypeRef);

static OSStatus verifyTeam(SecTrustRef trust, CFStringRef teamID) {
    // SecStaticCode::isAppleDeveloperCert limits team ID checks to these Apple signing identities.
    static SecRequirementRef developer;
    static OSStatus parseStatus;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        parseStatus = SecRequirementCreateWithString(
            CFSTR("anchor apple generic and (certificate leaf[field.1.2.840.113635.100.6.1.2] exists"
                  " or certificate leaf[field.1.2.840.113635.100.6.1.12] exists"
                  " or (certificate 1[field.1.2.840.113635.100.6.2.6] exists"
                  " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists)"
                  " or certificate leaf[field.1.2.840.113635.100.6.1.7] exists"
                  " or certificate leaf[field.1.2.840.113635.100.6.1.4] exists)"),
            0, &developer);
    });
    if (parseStatus) {
        return parseStatus;
    }
    NSArray *chain = CFBridgingRelease(SecTrustCopyCertificateChain(trust));
    if (!chain.count) {
        return errSecCSSignatureFailed;
    }
    OSStatus status = SecRequirementEvaluate(developer, (__bridge CFArrayRef)chain, NULL, 0);
    if (status == errSecCSReqFailed) {
        return errSecSuccess;
    }
    if (status) {
        return status;
    }
    SecCertificateRef leaf = (__bridge SecCertificateRef)chain.firstObject;
    NSArray *units = CFBridgingRelease(SecCertificateCopyOrganizationalUnit(leaf));
    return units.count && ![units.firstObject isEqual:(__bridge id)teamID] ? errSecCSBadTeamIdentifier : errSecSuccess;
}

static OSStatus verifyChain(SecTrustRef trust, NSArray *certificates, CFDateRef timestamp, SecCSFlags flags,
                            uint32_t signatureFlags, NSArray *policies) {
    OSStatus status = 0;
    if (flags & kSecCSNoNetworkAccess) {
        status = SecTrustSetNetworkFetchAllowed(trust, false);
    }
    if (!status && timestamp) {
        status = SecTrustSetVerifyDate(trust, timestamp);
    }
    if (status) {
        return status;
    }

    SecTrustSettingsResult setting = kSecTrustSettingsResultUnspecified;
    if (!(flags & kSecCSUseSoftwareSigningCert)) {
        setting = codeSigningSetting((__bridge SecCertificateRef)certificates.firstObject, kSecTrustSettingsDomainAdmin,
                                     kSecTrustSettingsKeyUseSignature);
        if (setting == kSecTrustSettingsResultDeny) {
            return errSecTrustSettingDeny;
        }
    }

    id anchor = nil;
    if (setting == kSecTrustSettingsResultTrustRoot || setting == kSecTrustSettingsResultTrustAsRoot) {
        anchor = certificates.firstObject;
    } else if (!(flags & kSecCSCheckTrustedAnchors)) {
        // SecStaticCode::verifySignature uses CSSM_TP_ACTION_IMPLICIT_ANCHORS for static file verification.
        Boolean selfSigned = false;
        status = SecCertificateIsSelfSigned((__bridge SecCertificateRef)certificates.lastObject, &selfSigned);
        if (status) {
            return status;
        }
        if (selfSigned) {
            anchor = certificates.lastObject;
        }
    }
    if (anchor) {
        status = SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef) @[ anchor ]);
        if (!status) {
            status = SecTrustSetAnchorCertificatesOnly(trust, false);
        }
        if (status) {
            return status;
        }
    }

    bool checkExpiration =
        timestamp || (flags & kSecCSConsiderExpiration) || (signatureFlags & kSecCodeSignatureForceExpiration);
    for (;;) {
        CFErrorRef error = NULL;
        if (SecTrustEvaluateWithError(trust, &error)) {
            return errSecSuccess;
        }
        NSError *failure = CFBridgingRelease(error);
        status = (OSStatus)failure.code ?: errSecNotTrusted;
        if (checkExpiration || (status != errSecCertificateExpired && status != errSecCertificateNotValidYet)) {
            return status;
        }

        // Without a secure timestamp macOS retries a date failure with CSSM_TP_ACTION_ALLOW_EXPIRED.
        checkExpiration = true;
        SecPolicySetOptionsValue((__bridge SecPolicyRef)policies.firstObject, CFSTR("TemporalValidity"),
                                 kCFBooleanFalse);
        status = SecTrustSetPolicies(trust, (__bridge CFArrayRef)policies);
        if (status) {
            return status;
        }
    }
}

OSStatus verify_trust(CFArrayRef certificates, CFDateRef timestamp, SecCSFlags flags, uint32_t signatureFlags,
                      CFStringRef teamID) {
    if (!certificates || !CFArrayGetCount(certificates)) {
        return errSecCSSignatureFailed;
    }
    bool software = flags & kSecCSUseSoftwareSigningCert;
    id policy = CFBridgingRelease(software ? SecPolicyCreateAppleSoftwareSigning() : SecPolicyCreateCodeSigning());
    if (!policy) {
        return errSecInternalComponent;
    }
    if (!software) {
        // SecPolicyCreateCodeSigning also accepts anyExtendedKeyUsage on iOS.
        SecPolicySetOptionsValue((__bridge SecPolicyRef)policy, CFSTR("ExtendedKeyUsage"), CFSTR("1.3.6.1.5.5.7.3.3"));
    }
    NSArray *policies = @[ policy ];
    if (!software && (flags & (kSecCSNoNetworkAccess | kSecCSEnforceRevocationChecks))) {
        CFOptionFlags options =
            (flags & kSecCSNoNetworkAccess) ? kSecRevocationNetworkAccessDisabled : kSecRevocationUseAnyAvailableMethod;
        id revocation = CFBridgingRelease(SecPolicyCreateRevocation(options));
        if (!revocation) {
            return errSecInternalComponent;
        }
        policies = @[ policy, revocation ];
    }
    SecTrustRef trust = NULL;
    OSStatus status = SecTrustCreateWithCertificates(certificates, (__bridge CFArrayRef)policies, &trust);
    if (status) {
        return status;
    }
    status = verifyChain(trust, (__bridge id)certificates, timestamp, flags, signatureFlags, policies);
    if (!status && teamID) {
        status = verifyTeam(trust, teamID);
    }
    CFRelease(trust);
    return status;
}
