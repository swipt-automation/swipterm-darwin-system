#import "store.h"
#import "codesign_settings.h"

SecTrustSettingsResult requirementTrustSetting(SecCertificateRef certificate, bool isAnchor) {
    SecTrustSettingsDomain last = isAnchor ? kSecTrustSettingsDomainSystem : kSecTrustSettingsDomainAdmin;
    return codeSigningSetting(certificate, last, kSecTrustSettingsKeyUseAny);
}
