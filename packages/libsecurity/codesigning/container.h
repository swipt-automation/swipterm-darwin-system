#pragma once

#include <Security/SecTrustSettings.h>

__BEGIN_DECLS

SecTrustSettingsResult requirementTrustSetting(SecCertificateRef certificate, bool isAnchor);

__END_DECLS
