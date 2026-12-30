#import "signature.h"
#import <Security/Security.h>

#define KEY(name) ((__bridge id)(name))

extern CFDataRef SecCertificateGetSHA1Digest(SecCertificateRef certificate);
extern CFDataRef SecCertificateCopyExtensionValue(SecCertificateRef certificate, CFTypeRef oid, bool *critical);
extern CFMutableDictionaryRef SecCmsTSAGetDefaultContext(CFErrorRef *error) CF_RETURNS_RETAINED;
extern void CmsMessageSetTSAContext(CMSEncoderRef encoder, CFTypeRef context);

@interface Signer : NSObject {
  @public
    id identity;
    id authority;
    bool timestamp;
    size_t size;
}
@end

@implementation Signer
@end

static id certificate_of(id identity) {
    SecCertificateRef certificate = NULL;
    SecIdentityCopyCertificate((__bridge SecIdentityRef)identity, &certificate);
    return CFBridgingRelease(certificate);
}

static NSString *common_name(id certificate) {
    CFStringRef name = NULL;
    SecCertificateCopyCommonName((__bridge SecCertificateRef)certificate, &name);
    return CFBridgingRelease(name);
}

static NSString *keychain_path(SecKeychainRef keychain) {
    char path[PATH_MAX];
    UInt32 length = sizeof(path);
    return keychain && SecKeychainGetPath(keychain, &length, path) == errSecSuccess ? @(path) : nil;
}

static NSString *keychain_of(id certificate) {
    SecKeychainRef keychain = NULL;
    SecKeychainItemCopyKeychain((__bridge SecKeychainItemRef)certificate, &keychain);
    return keychain_path((__bridge SecKeychainRef)CFBridgingRelease(keychain));
}

// A keychain has an absolute path or is one of the search list.
static id open_keychain(NSString *path) {
    if (!path.isAbsolutePath) {
        CFArrayRef keychains = NULL;
        SecKeychainCopyDomainSearchList(kSecPreferencesDomainDynamic, &keychains);
        for (id keychain in (NSArray *)CFBridgingRelease(keychains)) {
            if ([keychain_path((__bridge SecKeychainRef)keychain) isEqualToString:path]) {
                return keychain;
            }
        }
    }
    SecKeychainRef keychain = NULL;
    SecKeychainOpen(path.fileSystemRepresentation, &keychain);
    return CFBridgingRelease(keychain);
}

static id search(NSDictionary *conditions, NSString *keychain) {
    NSMutableDictionary *query = [conditions mutableCopy];
    query[KEY(kSecReturnRef)] = @YES;
    id searched = keychain ? open_keychain(keychain) : nil;
    if (searched) {
        query[KEY(kSecMatchSearchList)] = @[ searched ];
    }
    CFTypeRef found = NULL;
    return SecItemCopyMatching((__bridge CFDictionaryRef)query, &found) == errSecSuccess ? CFBridgingRelease(found)
                                                                                        : nil;
}

static NSArray *identities(NSString *prefix, SecPolicyRef policy, NSString *keychain) {
    NSMutableDictionary *query = [@{
        KEY(kSecClass) : KEY(kSecClassIdentity),
        KEY(kSecMatchLimit) : KEY(kSecMatchLimitAll),
        KEY(kSecAttrCanSign) : @YES,
        KEY(kSecMatchPolicy) : CFBridgingRelease(policy),
    } mutableCopy];
    [query setValue:prefix forKey:KEY(kSecMatchSubjectStartsWith)];
    return search(query, keychain);
}

// The identities that are not for signing code.
static NSArray *installer_identities(NSString *prefix, NSString *keychain, bool *excluded) {
    NSArray *code = identities(prefix, SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, NULL), keychain);
    NSMutableArray *installer = [identities(prefix, SecPolicyCreateBasicX509(), keychain) mutableCopy];
    [installer removeObjectsInArray:code ?: @[]];
    *excluded = code.count;
    return installer;
}

typedef enum { MATCH_FINGERPRINT, MATCH_NAME, MATCH_PART, MATCH_ANY, NO_MATCH } match;

static match match_identity(id identity, NSString *text) {
    id certificate = certificate_of(identity);
    NSMutableString *fingerprint = [NSMutableString string];
    NSData *digest = (__bridge NSData *)SecCertificateGetSHA1Digest((__bridge SecCertificateRef)certificate);
    for (NSUInteger index = 0; index < digest.length; ++index) {
        [fingerprint appendFormat:@"%02x", ((const uint8_t *)digest.bytes)[index]];
    }
    NSString *name = common_name(certificate);
    if ([fingerprint caseInsensitiveCompare:text] == NSOrderedSame) {
        return MATCH_FINGERPRINT;
    }
    if (!name) {
        return NO_MATCH;
    }
    return [text isEqualToString:@"*"]    ? MATCH_ANY
           : [name isEqualToString:text] ? MATCH_NAME
           : [name rangeOfString:text options:NSCaseInsensitiveSearch].length ? MATCH_PART
                                                                              : NO_MATCH;
}

static id find_identity(const product_signature *signature, NSString **reason) {
    bool excluded, ignored;
    NSArray *candidates = installer_identities(signature->identity, signature->keychain, &excluded);
    if (candidates.count == 1) {
        return candidates[0];
    }
    id best = nil;
    match best_match = NO_MATCH;
    if (candidates.count || !excluded) {
        for (id identity in installer_identities(nil, signature->keychain, &ignored)) {
            match match = match_identity(identity, signature->identity);
            if (match < best_match) {
                best = identity;
                best_match = match;
            }
        }
    }
    if (!best) {
        NSString *place =
            signature->keychain ? [NSString stringWithFormat:@" in keychain at “%@”", signature->keychain] : @"";
        *reason = [NSString stringWithFormat:@"Could not find appropriate signing identity for “%@”%@.%@",
                                             signature->identity, place,
                                             excluded ? @" An installer signing identity (not an application signing "
                                                        @"identity) is required for signing flat-style products."
                                                      : @""];
    }
    return best;
}

// The certificates that issued the one of the identity, and those that the user names.
static NSArray *supporting_certificates(id certificate, const product_signature *signature) {
    NSMutableArray *certificates = [NSMutableArray array];
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = NULL;
    if (SecTrustCreateWithCertificates((__bridge CFTypeRef)certificate, policy, &trust) == errSecSuccess) {
        (void)SecTrustEvaluateWithError(trust, NULL);
        [certificates addObjectsFromArray:CFBridgingRelease(SecTrustCopyCertificateChain(trust)) ?: @[]];
        [certificates removeObject:certificate];
        CFRelease(trust);
    }
    CFRelease(policy);
    for (NSString *name in signature->certificates) {
        id found = search(@{KEY(kSecClass) : KEY(kSecClassCertificate), KEY(kSecMatchSubjectWholeString) : name},
                          signature->keychain);
        if (!found) {
            NSString *place =
                signature->keychain ? [NSString stringWithFormat:@" in keychain at \"%@\"", signature->keychain] : @"";
            fail(@"Could not find intermediate certificate for \"%@\"%@.", name, place);
        }
        [certificates addObject:found];
    }
    return certificates;
}

static int32_t give_signature(NSData *value, uint8_t **bytes, uint32_t *length) {
    if (!value) {
        return -1;
    }
    *length = (uint32_t)value.length;
    *bytes = malloc(value.length);
    [value getBytes:*bytes length:value.length];
    return 0;
}

static int32_t sign_rsa(xar_signature_t signature, void *context, uint8_t *digest, uint32_t digest_length,
                        uint8_t **bytes, uint32_t *length) {
    (void)signature;
    Signer *signer = (__bridge Signer *)context;
    SecKeyRef key = NULL;
    CFErrorRef error = NULL;
    CFDataRef value = NULL;
    if (SecIdentityCopyPrivateKey((__bridge SecIdentityRef)signer->identity, &key) == errSecSuccess) {
        NSData *content = [NSData dataWithBytes:digest length:digest_length];
        value = SecKeyCreateSignature(key, kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA1,
                                      (__bridge CFDataRef)content, &error);
        CFRelease(key);
    }
    if (!value) {
        NSLog(@"SignData failed: %@", CFBridgingRelease(error));
    }
    return give_signature(CFBridgingRelease(value), bytes, length);
}

// CmsMessageSetTSAContext does nothing before the encoder is given content, and does not retain the context.
static OSStatus request_timestamp(Signer *signer, CMSEncoderRef encoder) {
    CFErrorRef error = NULL;
    signer->authority = CFBridgingRelease(SecCmsTSAGetDefaultContext(&error));
    if (!signer->authority) {
        return (OSStatus)((NSError *)CFBridgingRelease(error)).code;
    }
    CmsMessageSetTSAContext(encoder, (__bridge CFTypeRef)signer->authority);
    return errSecSuccess;
}

static OSStatus encode_message(Signer *signer, CMSEncoderRef encoder, const uint8_t *digest, uint32_t digest_length,
                               CFDataRef *message) {
    return CMSEncoderAddSigners(encoder, (__bridge CFTypeRef)signer->identity)
        ?: CMSEncoderSetSignerAlgorithm(encoder, kCMSEncoderDigestAlgorithmSHA1)
        ?: CMSEncoderSetCertificateChainMode(encoder, kCMSCertificateChainWithRoot)
        ?: CMSEncoderSetHasDetachedContent(encoder, true)
        ?: CMSEncoderAddSignedAttributes(encoder, kCMSAttrSigningTime)
        ?: CMSEncoderUpdateContent(encoder, digest, digest_length)
        ?: (signer->timestamp ? request_timestamp(signer, encoder) : errSecSuccess)
        ?: CMSEncoderCopyEncodedContent(encoder, message);
}

static int32_t sign_cms(xar_signature_t signature, void *context, uint8_t *digest, uint32_t digest_length,
                        uint8_t **bytes, uint32_t *length) {
    (void)signature;
    Signer *signer = (__bridge Signer *)context;
    CMSEncoderRef encoder = NULL;
    CFDataRef content = NULL;
    OSStatus status = CMSEncoderCreate(&encoder) ?: encode_message(signer, encoder, digest, digest_length, &content);
    if (encoder) {
        CFRelease(encoder);
    }
    NSData *message = CFBridgingRelease(content);
    if (status != errSecSuccess) {
        NSString *text = CFBridgingRelease(SecCopyErrorMessageString(status, NULL));
        NSLog(@"CMS signature encoding failed: %@ (%ld)", text, (long)status);
        return -1;
    }
    if (message.length > signer->size) {
        NSLog(@"CMS-encoded signature is %lu, expected %lu maximum (use --signature-size to adjust maximum)",
              (unsigned long)message.length, signer->size);
        return -1;
    }
    NSMutableData *padded = [message mutableCopy];
    padded.length = signer->size;
    return give_signature(padded, bytes, length);
}

static bool is_developer_id(id certificate) {
    for (NSString *extension in @[ @"1.2.840.113635.100.6.1.13", @"1.2.840.113635.100.6.1.14" ]) {
        if (CFBridgingRelease(SecCertificateCopyExtensionValue((__bridge SecCertificateRef)certificate,
                                                               (__bridge CFStringRef)extension, NULL))) {
            return true;
        }
    }
    return false;
}

static size_t rsa_signature_size(id certificate) {
    SecKeyRef key = SecCertificateCopyKey((__bridge SecCertificateRef)certificate);
    size_t size = key ? SecKeyGetBlockSize(key) : 0;
    if (key) {
        CFRelease(key);
    }
    return size;
}

NSString *add_signatures(xar_t archive, const product_signature *signature) {
    NSString *reason = nil;
    id identity = find_identity(signature, &reason);
    if (!identity) {
        return reason;
    }
    Signer *signer = [Signer new];
    signer->identity = identity;
    id certificate = certificate_of(identity);
    signer->timestamp = signature->timestamp ? signature->timestamp.boolValue : is_developer_id(certificate);
    signer->size = signature->size ? (size_t)signature->size : signer->timestamp ? 9216 : 6144;
    if (signer->timestamp) {
        report(@"Using timestamp authority for signature");
    }
    report(@"Signing %@ with identity \"%@\" from keychain %@", signature->subject ?: @"product",
           common_name(certificate), keychain_of(certificate));
    // The archive calls the signer when it is closed.
    void *context = (void *)CFBridgingRetain(signer);
    xar_signature_t signatures[] = {
        xar_signature_new(archive, "RSA", (int32_t)rsa_signature_size(certificate), sign_rsa, context),
        xar_signature_new_extended(archive, "CMS", (int32_t)signer->size, sign_cms, context),
    };
    NSArray *supporting = supporting_certificates(certificate, signature);
    for (id item in supporting) {
        report(@"Adding certificate \"%@\"", common_name(item));
    }
    for (id item in [@[ certificate ] arrayByAddingObjectsFromArray:supporting]) {
        NSData *data = CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)item));
        xar_signature_add_x509certificate(signatures[0], data.bytes, (uint32_t)data.length);
        xar_signature_add_x509certificate(signatures[1], data.bytes, (uint32_t)data.length);
    }
    return nil;
}
