#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <xar/xar.h>

// The trust levels of PackageKit that an archive can have here.
typedef enum : int {
    TRUST_INVALID_SIGNATURE = 0,
    TRUST_REVOKED = 1,
    TRUST_NOT_TRUSTED = 2,
    TRUST_NOT_SIGNED = 100,
    TRUST_EXPIRED_CERTIFICATE = 101,
    TRUST_SYSTEM = 202,
    TRUST_DEVELOPER = 300,
    TRUST_TESTFLIGHT_DEVELOPMENT = 324,
    TRUST_TESTFLIGHT = 325,
    TRUST_DEVELOPER_ID = 350,
    TRUST_APP_STORE_DEVELOPMENT = 400,
    TRUST_APP_STORE = 401,
    TRUST_APPLE_SOFTWARE = 501,
} trust_level;

// Also returns the certificates of the signer, if the signature is valid, for the caller to release.
trust_level archive_trust(xar_t archive, CFArrayRef *certificates);

// Whether the content of every file matches its checksum.
bool archive_verify(xar_t archive);
