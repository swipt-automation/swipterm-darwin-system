#import "store.h"
#import <Security/cssmapple.h>

#define CODE(name) {name, #name}

// The messages of macOS for the results of SecTrustGetCssmResultCode. iOS has none for them.
static const struct {
    CSSM_RETURN code;
    const char *message;
} trustErrors[] = {
    CODE(CSSMERR_CSP_INVALID_DATA),
    CODE(CSSMERR_CSP_ALGID_MISMATCH),
    CODE(CSSMERR_CSP_UNSUPPORTED_KEY_SIZE),
    CODE(CSSMERR_CSP_INVALID_DIGEST_ALGORITHM),
    CODE(CSSMERR_TP_CERT_EXPIRED),
    CODE(CSSMERR_TP_CERT_NOT_VALID_YET),
    CODE(CSSMERR_TP_CERT_REVOKED),
    CODE(CSSMERR_TP_CERT_SUSPENDED),
    CODE(CSSMERR_TP_VERIFY_ACTION_FAILED),
    CODE(CSSMERR_TP_INVALID_CERTIFICATE),
    CODE(CSSMERR_TP_INVALID_CERT_AUTHORITY),
    CODE(CSSMERR_TP_INVALID_NAME),
    CODE(CSSMERR_TP_INVALID_POLICY_IDENTIFIERS),
    CODE(CSSMERR_TP_NOT_TRUSTED),
    {CSSMERR_APPLETP_HOSTNAME_MISMATCH, "Host name mismatch"},
    {CSSMERR_APPLETP_UNKNOWN_CRITICAL_EXTEN, "Non-understood extension with Critical flag true"},
    {CSSMERR_APPLETP_NO_BASIC_CONSTRAINTS, "Basic Constraints extension required per policy, but not present"},
    {CSSMERR_APPLETP_INVALID_CA, "Invalid BasicConstraints.CA"},
    {CSSMERR_APPLETP_INVALID_AUTHORITY_ID, "Invalid Authority Key ID"},
    {CSSMERR_APPLETP_INVALID_KEY_USAGE, "Invalid Key Usage for policy"},
    {CSSMERR_APPLETP_INVALID_EXTENDED_KEY_USAGE, "Invalid Extended Key Usage for policy"},
    {CSSMERR_APPLETP_PATH_LEN_CONSTRAINT, "PathLengthConstraint exceeded"},
    {CSSMERR_APPLETP_UNKNOWN_CERT_EXTEN, "Unknown critical cert extension"},
    {CSSMERR_APPLETP_SMIME_EMAIL_ADDRS_NOT_FOUND, "S/MIME Email address mismatch"},
    {CSSMERR_APPLETP_INCOMPLETE_REVOCATION_CHECK, "revocation check not successful for each cert"},
    {CSSMERR_APPLETP_CODE_SIGN_DEVELOPMENT, "Development style Code Signing Cert Detected"},
    {CSSMERR_APPLETP_TRUST_SETTING_DENY, "Trust Setting: deny"},
    {CSSMERR_APPLETP_INVALID_EMPTY_SUBJECT, "Invalid empty SubjectName"},
    {CSSMERR_APPLETP_MISSING_REQUIRED_EXTENSION, "Missing required extension"},
    {CSSMERR_APPLETP_IDENTIFIER_MISSING, "Required name or identifier not present"},
    {CSSMERR_APPLETP_CA_PIN_MISMATCH, "Certificate authority pinning mismatch"},
    {CSSMERR_APPLETP_LEAF_PIN_MISMATCH, "Leaf pinning mismatch"},
};

SEC CFStringRef SecCopyErrorMessageString(OSStatus status, void *reserved) {
    if (status >= errSecErrnoBase && status <= errSecErrnoLimit) {
        return CopyRef(CFStringRef, ([NSString stringWithFormat:@"UNIX[%s]", strerror(status - errSecErrnoBase)]));
    }
    for (size_t i = 0; i < sizeof(trustErrors) / sizeof(*trustErrors); i++) {
        if ((OSStatus)trustErrors[i].code == status) {
            return CopyRef(CFStringRef, @(trustErrors[i].message));
        }
    }
    return Host(SecCopyErrorMessageString)(status, reserved);
}
