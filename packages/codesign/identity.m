#import "codesign.h"

#include <sys/param.h>

extern CFDataRef SecCertificateGetSHA1Digest(SecCertificateRef certificate);

static NSString *common_name(SecCertificateRef certificate) {
    CFStringRef name = nullptr;
    SecCertificateCopyCommonName(certificate, &name);
    return CFBridgingRelease(name);
}

static NSString *keychain_path(SecCertificateRef certificate) {
    SecKeychainRef keychain = nullptr;
    if (SecKeychainItemCopyKeychain((SecKeychainItemRef)certificate, &keychain)) {
        return @"(unknown keychain)";
    }
    char path[MAXPATHLEN];
    UInt32 length = sizeof(path);
    OSStatus status = SecKeychainGetPath(keychain, &length, path);
    CFRelease(keychain);
    return status ? @"(unknown keychain)" : @(path);
}

static id certificate_of(id identity) {
    SecCertificateRef certificate;
    OSStatus status = SecIdentityCopyCertificate((__bridge SecIdentityRef)identity, &certificate);
    if (status) {
        fatal("%s", status_message(status).UTF8String);
    }
    return CFBridgingRelease(certificate);
}

static id search(NSString *name, SecPolicyRef policy, id keychain) {
    NSMutableDictionary *query = [@{
        KEY(kSecClass) : KEY(kSecClassIdentity),
        KEY(kSecAttrCanSign) : @YES,
        KEY(kSecMatchPolicy) : CFBridgingRelease(policy),
        KEY(kSecMatchLimit) : KEY(kSecMatchLimitAll),
        KEY(kSecReturnRef) : @YES,
    } mutableCopy];
    if (keychain) {
        query[KEY(kSecMatchSearchList)] = @[ keychain ];
    }
    CFTypeRef matches;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &matches);
    if (status == errSecItemNotFound) {
        return nil;
    }
    if (status) {
        fatal("%s: %s", name.UTF8String, status_message(status).UTF8String);
    }

    const char *text = name.UTF8String;
    bool fingerprint = strlen(text) == 40 && strspn(text, "0123456789abcdefABCDEF") == 40;
    bool any = [name isEqualToString:@"*"];
    id best = nil, best_certificate = nil;
    NSString *best_name = nil;
    for (id identity in (NSArray *)CFBridgingRelease(matches)) {
        id certificate = certificate_of(identity);
        if (fingerprint) {
            NSData *digest = (__bridge NSData *)SecCertificateGetSHA1Digest((__bridge SecCertificateRef)certificate);
            if ([hex_string(digest) caseInsensitiveCompare:name] == NSOrderedSame) {
                return identity;
            }
            continue;
        }
        if (any) {
            return identity;
        }
        NSString *candidate = common_name((__bridge SecCertificateRef)certificate);
        if (![candidate containsString:name]) {
            continue;
        }
        bool exact = [candidate isEqualToString:name], best_exact = [best_name isEqualToString:name];
        if (best && exact == best_exact) {
            if ([certificate isEqual:best_certificate]) {
                continue;
            }
            NSString *path = keychain_path((__bridge SecCertificateRef)certificate);
            NSString *best_path = keychain_path((__bridge SecCertificateRef)best_certificate);
            if ([path isEqualToString:best_path]) {
                fatal("%s: ambiguous (matches \"%s\" and \"%s\" in %s)", text, candidate.UTF8String,
                      best_name.UTF8String, path.UTF8String);
            }
            fatal("%s: ambiguous (matches \"%s\" in %s and \"%s\" in %s)", text, candidate.UTF8String, path.UTF8String,
                  best_name.UTF8String, best_path.UTF8String);
        }
        if (!best || exact) {
            best = identity;
            best_certificate = certificate;
            best_name = candidate;
        }
    }
    return best;
}

id find_identity(const char *argument, const char *keychain_name) {
    if (!strcmp(argument, "-")) {
        return NSNull.null;
    }
    NSString *name = @(argument);
    id keychain = nil;
    if (keychain_name) {
        SecKeychainRef reference = nullptr;
        OSStatus status = SecKeychainOpen(keychain_name, &reference);
        if (status) {
            fatal("%s: %s", keychain_name, status_message(status).UTF8String);
        }
        keychain = CFBridgingRelease(reference);
    }
    SecIdentityRef preferred = nullptr;
    OSStatus status = SecIdentityCopyPreference((__bridge CFStringRef)name, 0, nullptr, &preferred);
    if (status && status != errSecItemNotFound) {
        fatal("%s: %s", argument, status_message(status).UTF8String);
    }
    if (preferred) {
        return CFBridgingRelease(preferred);
    }
    id identity = search(name, SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nullptr), keychain);
    if (identity) {
        return identity;
    }
    identity = search(name, SecPolicyCreateBasicX509(), keychain);
    if (identity) {
        fatal("%s: this identity cannot be used for signing code",
              common_name((__bridge SecCertificateRef)certificate_of(identity)).UTF8String);
    }
    fatal("%s: no identity found", argument);
}
