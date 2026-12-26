#import "store.h"

extern OSStatus SecTrustedApplicationValidateWithPath(SecTrustedApplicationRef, const char *);

SecTrustSettingsResult requirementTrustSetting(SecCertificateRef certificate, bool isAnchor) {
    SecTrustSettingsDomain last = isAnchor ? kSecTrustSettingsDomainSystem : kSecTrustSettingsDomainAdmin;
    SecTrustSettingsDomain first =
        userTrustSettingsEnabled() ? kSecTrustSettingsDomainUser : kSecTrustSettingsDomainAdmin;
    for (SecTrustSettingsDomain domain = first; domain <= last; domain++) {
        CFArrayRef values = NULL;
        OSStatus status = SecTrustSettingsCopyTrustSettings(certificate, domain, &values);
        if (status == errSecItemNotFound || status == errSecNoTrustSettings) {
            continue;
        }
        if (status) {
            return kSecTrustSettingsResultDeny;
        }
        NSArray *settings = CFBridgingRelease(values);
        if (!settings.count) {
            return kSecTrustSettingsResultTrustRoot;
        }

        for (NSDictionary *setting in settings) {
            if (setting[(__bridge id)kSecTrustSettingsPolicyString]) {
                continue;
            }
            NSNumber *usage = setting[(__bridge id)kSecTrustSettingsKeyUsage];
            if (usage && usage.unsignedIntValue != kSecTrustSettingsKeyUseAny) {
                continue;
            }
            SecPolicyRef policy = (__bridge SecPolicyRef)setting[(__bridge id)kSecTrustSettingsPolicy];
            if (policy) {
                NSDictionary *properties = CFBridgingRelease(SecPolicyCopyProperties(policy));
                if (![properties[(__bridge id)kSecPolicyOid] isEqual:(__bridge id)kSecPolicyAppleCodeSigning]) {
                    continue;
                }
            }
            id app = setting[(__bridge id)kSecTrustSettingsApplication];
            if (app && SecTrustedApplicationValidateWithPath((__bridge SecTrustedApplicationRef)app, NULL)) {
                continue;
            }
            unsigned result =
                [setting[(__bridge id)kSecTrustSettingsResult] unsignedIntValue] ?: kSecTrustSettingsResultTrustRoot;
            if (result != kSecTrustSettingsResultUnspecified) {
                return result;
            }
        }
    }
    return kSecTrustSettingsResultUnspecified;
}
