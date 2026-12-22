#pragma once

#import <Security/SecTrustSettings.h>

extern OSStatus SecTrustedApplicationValidateWithPath(SecTrustedApplicationRef, const char *);

static inline bool userTrustSettingsEnabled(void) {
    id disabled = CFBridgingRelease(CFPreferencesCopyValue(
        CFSTR("DisableUserTrustSettings"), CFSTR("com.apple.security"), kCFPreferencesAnyUser, kCFPreferencesAnyHost));
    return ![disabled boolValue];
}

static inline SecTrustSettingsResult codeSigningSetting(SecCertificateRef certificate, SecTrustSettingsDomain last,
                                                        SecTrustSettingsKeyUsage keyUsage) {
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
            if (usage && usage.unsignedIntValue != kSecTrustSettingsKeyUseAny && usage.unsignedIntValue != keyUsage) {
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
