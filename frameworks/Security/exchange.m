#import "store.h"
#include <openssl/pem.h>
#include <openssl/dh.h>
#include <openssl/dsa.h>
#include <CommonCrypto/CommonDigest.h>
#include <openssl/pkcs12.h>
#include <openssl/pkcs7.h>

SEC const CFStringRef kSecImportExportKeychain = CFSTR("keychain");
SEC const CFStringRef kSecImportExportAccess = CFSTR("access");
SEC const CFStringRef kSecImportToMemoryOnly = CFSTR("memory");

static id legacyKey(EVP_PKEY *key, bool privateKey);

static SecKeyRef createKey(NSData *bits, id type, id keyClass) {
    if ([type intValue] == CSSM_ALGID_DSA || [type intValue] == CSSM_ALGID_DH) {
        const unsigned char *p = bits.bytes;
        bool priv = [keyClass isEqual:Obj(kSecAttrKeyClassPrivate)];
        EVP_PKEY *value = priv ? d2i_AutoPrivateKey(NULL, &p, bits.length) : d2i_PUBKEY(NULL, &p, bits.length);
        id key = value ? legacyKey(value, priv) : nil;
        EVP_PKEY_free(value);
        return CopyRef(SecKeyRef, key);
    }
    NSDictionary *attrs = @{Obj(kSecAttrKeyType) : type, Obj(kSecAttrKeyClass) : keyClass};
    return SecKeyCreateWithData(Ref(CFDataRef, bits), Ref(CFDictionaryRef, attrs), NULL);
}

static id nativeKey(EVP_PKEY *key, bool privateKey) {
    if (!key) {
        return nil;
    }
    int kind = EVP_PKEY_base_id(key);
    NSMutableData *data;
    id type;
    if (kind == EVP_PKEY_DSA || kind == EVP_PKEY_DH) {
        return legacyKey(key, privateKey);
    }
    if (kind == EVP_PKEY_RSA) {
        type = Obj(kSecAttrKeyTypeRSA);
        unsigned char *bytes = NULL;
        int length = privateKey ? i2d_PrivateKey(key, &bytes) : i2d_PublicKey(key, &bytes);
        if (length <= 0) {
            return nil;
        }
        data = [NSMutableData dataWithBytes:bytes length:length];
        OPENSSL_free(bytes);
    } else if (kind == EVP_PKEY_EC) {
        type = Obj(kSecAttrKeyTypeECSECPrimeRandom);
        EC_KEY *ec = EVP_PKEY_get0_EC_KEY(key);
        const EC_GROUP *group = EC_KEY_get0_group(ec);
        size_t size = (EC_GROUP_get_degree(group) + 7) / 8;
        data = [NSMutableData dataWithLength:1 + (privateKey ? 3 : 2) * size];
        if (EC_POINT_point2oct(group, EC_KEY_get0_public_key(ec), POINT_CONVERSION_UNCOMPRESSED, data.mutableBytes,
                               data.length, NULL) != 1 + 2 * size) {
            return nil;
        }
        if (privateKey && BN_bn2binpad(EC_KEY_get0_private_key(ec), (unsigned char *)data.mutableBytes + 1 + 2 * size,
                                       (int)size) != (int)size) {
            return nil;
        }
    } else {
        return nil;
    }
    return CFBridgingRelease(
        createKey(data, type, privateKey ? Obj(kSecAttrKeyClassPrivate) : Obj(kSecAttrKeyClassPublic)));
}

static EVP_PKEY *externalKey(SecKeyRef key, bool *privateKey) {
    NSDictionary *attrs = CFBridgingRelease(SecKeyCopyAttributes(key));
    NSData *bits = CFBridgingRelease(SecKeyCopyExternalRepresentation(key, NULL));
    if (!bits.length) {
        return NULL;
    }
    *privateKey = [attrs[Obj(kSecAttrKeyClass)] isEqual:Obj(kSecAttrKeyClassPrivate)];
    const unsigned char *bytes = bits.bytes;
    if ([attrs[Obj(kSecAttrKeyType)] isEqual:Obj(kSecAttrKeyTypeRSA)]) {
        return *privateKey ? d2i_AutoPrivateKey(NULL, &bytes, bits.length)
                           : d2i_PublicKey(EVP_PKEY_RSA, NULL, &bytes, bits.length);
    }
    int algorithm = [attrs[Obj(kSecAttrKeyType)] intValue];
    if (algorithm == CSSM_ALGID_DSA || algorithm == CSSM_ALGID_DH) {
        return *privateKey ? d2i_AutoPrivateKey(NULL, &bytes, bits.length) : d2i_PUBKEY(NULL, &bytes, bits.length);
    }
    if (![attrs[Obj(kSecAttrKeyType)] isEqual:Obj(kSecAttrKeyTypeECSECPrimeRandom)]) {
        return NULL;
    }
    size_t size = (bits.length - 1) / (*privateKey ? 3 : 2);
    int curve = size == 32 ? NID_X9_62_prime256v1 : size == 48 ? NID_secp384r1 : size == 66 ? NID_secp521r1 : 0;
    if (!curve || bits.length != 1 + size * (*privateKey ? 3 : 2)) {
        return NULL;
    }
    EC_KEY *ec = EC_KEY_new_by_curve_name(curve);
    EVP_PKEY *result = NULL;
    if (ec && o2i_ECPublicKey(&ec, &bytes, 1 + size * 2)) {
        BIGNUM *secret = *privateKey ? BN_bin2bn(bytes, (int)size, NULL) : NULL;
        if ((!*privateKey || (secret && EC_KEY_set_private_key(ec, secret))) && EC_KEY_check_key(ec)) {
            result = EVP_PKEY_new();
            if (result && !EVP_PKEY_set1_EC_KEY(result, ec)) {
                EVP_PKEY_free(result);
                result = NULL;
            }
        }
        BN_clear_free(secret);
    }
    EC_KEY_free(ec);
    return result;
}

static id nativeCertificate(X509 *x509) {
    unsigned char *bytes = NULL;
    int length = i2d_X509(x509, &bytes);
    if (length <= 0) {
        return nil;
    }
    id cert = CFBridgingRelease(certificateFromData([NSData dataWithBytes:bytes length:length]));
    OPENSSL_free(bytes);
    return cert;
}

static X509 *externalCertificate(SecCertificateRef cert) {
    NSData *der = certificateData(cert);
    const unsigned char *bytes = der.bytes;
    return d2i_X509(NULL, &bytes, der.length);
}

id itemObject(NSDictionary *record) {
    unsigned type = [record[@"class"] unsignedIntValue];
    NSData *data = record[@"data"];
    if (!data) {
        return nil;
    }
    if (type == kSecCertificateItemClass) {
        return CFBridgingRelease(certificateFromData(data));
    }
    if (type != kSecPrivateKeyItemClass && type != kSecPublicKeyItemClass) {
        return nil;
    }
    if (![record[@"attrs"][@"type"] isKindOfClass:NSData.class]) {
        return nil;
    }
    NSString *kind = [[NSString alloc] initWithData:record[@"attrs"][@"type"] encoding:NSUTF8StringEncoding];
    if (!kind) {
        return nil;
    }
    return CFBridgingRelease(createKey(
        data, kind, type == kSecPrivateKeyItemClass ? Obj(kSecAttrKeyClassPrivate) : Obj(kSecAttrKeyClassPublic)));
}

static NSMutableDictionary *keyRecordAttributes(NSDictionary *values) {
    uint32_t bits = [values[Obj(kSecAttrKeySizeInBits)] unsignedIntValue];
    NSData *size = [NSData dataWithBytes:&bits length:sizeof(bits)];
    NSMutableDictionary *attrs = [@{@"bsiz" : size, @"esiz" : size} mutableCopy];
    attrs[@"type"] = [values[Obj(kSecAttrKeyType)] dataUsingEncoding:NSUTF8StringEncoding];
    attrs[@"kcls"] = [values[Obj(kSecAttrKeyClass)] dataUsingEncoding:NSUTF8StringEncoding];
    attrs[@"klbl"] = values[Obj(kSecAttrApplicationLabel)];
    return attrs;
}

extern CFDataRef SecCertificateCopyPublicKeySHA1Digest(SecCertificateRef);
extern CFDataRef SecCertificateGetSubjectKeyID(SecCertificateRef);

OSStatus addSecurityObject(NSString *path, id object, id access, NSDictionary **result) {
    CFTypeID type = CFGetTypeID(Ref(CFTypeRef, object));
    if (type == SecIdentityGetTypeID()) {
        SecIdentityRef identity = Ref(SecIdentityRef, object);
        SecCertificateRef cert = NULL;
        SecKeyRef key = NULL;
        OSStatus status = SecIdentityCopyCertificate(identity, &cert);
        if (status) {
            return status;
        }
        status = SecIdentityCopyPrivateKey(identity, &key);
        if (!status) {
            status = addSecurityObject(path, Obj(key), access, NULL);
            if (!status || status == errSecDuplicateItem) {
                status = addSecurityObject(path, Obj(cert), nil, result);
            }
            CFRelease(key);
        }
        CFRelease(cert);
        return status;
    }
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    SecItemClass kind;
    NSData *bytes;
    if (type == SecCertificateGetTypeID()) {
        kind = kSecCertificateItemClass;
        SecCertificateRef cert = Ref(SecCertificateRef, object);
        bytes = certificateData(cert);
        NSString *label = CFBridgingRelease(SecCertificateCopySubjectSummary(cert));
        attrs[@"labl"] = [label dataUsingEncoding:NSUTF8StringEncoding];
        attrs[@"slnr"] = CFBridgingRelease(SecCertificateCopySerialNumberData(cert, NULL));
        attrs[@"issr"] = CFBridgingRelease(SecCertificateCopyNormalizedIssuerSequence(cert));
        attrs[@"subj"] = CFBridgingRelease(SecCertificateCopyNormalizedSubjectSequence(cert));
        attrs[@"pkhh"] = CFBridgingRelease(SecCertificateCopyPublicKeySHA1Digest(cert));
        attrs[@"skid"] = Obj(SecCertificateGetSubjectKeyID(cert));
    } else if (type == SecKeyGetTypeID()) {
        SecKeyRef key = Ref(SecKeyRef, object);
        NSDictionary *values = CFBridgingRelease(SecKeyCopyAttributes(key));
        bytes = CFBridgingRelease(SecKeyCopyExternalRepresentation(key, NULL));
        if (!bytes) {
            return errSecDataNotAvailable;
        }
        kind = [values[Obj(kSecAttrKeyClass)] isEqual:Obj(kSecAttrKeyClassPrivate)] ? kSecPrivateKeyItemClass
                                                                                    : kSecPublicKeyItemClass;
        [attrs addEntriesFromDictionary:keyRecordAttributes(values)];
    } else {
        return errSecParam;
    }
    return itemAdd(path, kind, attrs, bytes, access, result);
}

static NSString *passwordString(CFTypeRef value, SecKeyImportExportFlags flags) {
    id password = Obj(value);
    if (!password && (flags & kSecKeySecurePassphrase)) {
        password = readPassword("Passphrase: ");
    }
    if ([password isKindOfClass:NSData.class]) {
        return [[NSString alloc] initWithData:password encoding:NSUTF8StringEncoding];
    }
    return password;
}

static OSStatus storeObjects(NSArray *objects, SecKeychainRef keychain, SecAccessRef access) {
    if (!keychain) {
        return 0;
    }
    for (id object in objects) {
        OSStatus status = addSecurityObject(keychainPath(keychain), object, Obj(access), NULL);
        if (status && status != errSecDuplicateItem) {
            return status;
        }
    }
    return 0;
}

static OSStatus parseP12(NSData *data, NSString *password, NSMutableArray *objects) {
    const unsigned char *bytes = data.bytes;
    PKCS12 *p12 = d2i_PKCS12(NULL, &bytes, data.length);
    if (!p12) {
        return errSecUnknownFormat;
    }
    X509 *cert = NULL;
    EVP_PKEY *key = NULL;
    STACK_OF(X509) *chain = NULL;
    int ok = PKCS12_parse(p12, password.UTF8String ?: "", &key, &cert, &chain);
    PKCS12_free(p12);
    id certificate = cert ? nativeCertificate(cert) : nil;
    id privateKey = nativeKey(key, true);
    if (certificate) {
        [objects addObject:certificate];
    }
    if (privateKey) {
        [objects addObject:privateKey];
    }
    for (int i = 0; i < sk_X509_num(chain); i++) {
        id ca = nativeCertificate(sk_X509_value(chain, i));
        if (ca) {
            [objects addObject:ca];
        }
    }
    if (key && !privateKey) {
        ok = 0;
    }
    X509_free(cert);
    EVP_PKEY_free(key);
    sk_X509_pop_free(chain, X509_free);
    return ok && objects.count ? 0 : errSecAuthFailed;
}

SEC OSStatus SecPKCS12Import(CFDataRef input, CFDictionaryRef options, CFArrayRef *out) {
    NSDictionary *opts = Obj(options);
    NSMutableArray *objects = [NSMutableArray array];
    OSStatus status = parseP12(Obj(input), opts[@"passphrase"], objects);
    if (status) {
        return status;
    }
    if (![opts[@"memory"] boolValue]) {
        NSString *path = opts[@"keychain"] ?: keychainPath(NULL);
        if (!path) {
            return errSecNoDefaultKeychain;
        }
        status = storeObjects(objects, Ref(SecKeychainRef, path), Ref(SecAccessRef, opts[@"access"]));
        if (status) {
            return status;
        }
    }
    NSMutableArray *chain = [NSMutableArray array];
    id key;
    for (id object in objects) {
        if (CFGetTypeID(Ref(CFTypeRef, object)) == SecKeyGetTypeID()) {
            key = object;
        } else {
            [chain addObject:object];
        }
    }
    NSMutableDictionary *entry = [@{@"chain" : chain} mutableCopy];
    if (chain.count) {
        SecCertificateRef cert = Ref(SecCertificateRef, chain.firstObject);
        entry[@"label"] = CFBridgingRelease(SecCertificateCopySubjectSummary(cert));
        if (key) {
            entry[@"identity"] = CFBridgingRelease(SecIdentityCreate(NULL, cert, Ref(SecKeyRef, key)));
        }
        SecTrustRef trust = NULL;
        SecPolicyRef policy = SecPolicyCreateBasicX509();
        if (!SecTrustCreateWithCertificates(Ref(CFArrayRef, chain), policy, &trust)) {
            entry[@"trust"] = CFBridgingRelease(trust);
        }
        CFRelease(policy);
    }
    *out = CopyRef(CFArrayRef, @[ entry ]);
    return 0;
}

static int pemPassword(char *buffer, int size, int writing, void *context) {
    (void)writing;
    if (!context) {
        return 0;
    }
    size_t length = strlen(context);
    if (length >= (size_t)size) {
        return -1;
    }
    memcpy(buffer, context, length);
    return (int)length;
}

static id decodeDER(NSData *data, NSString *password, SecExternalItemType *kind) {
    const unsigned char *bytes = data.bytes;
    X509 *cert = d2i_X509(NULL, &bytes, data.length);
    if (cert) {
        id result = nativeCertificate(cert);
        X509_free(cert);
        *kind = kSecItemTypeCertificate;
        return result;
    }
    bytes = data.bytes;
    EVP_PKEY *key = d2i_AutoPrivateKey(NULL, &bytes, data.length);
    bool privateKey = true;
    if (!key) {
        BIO *bio = BIO_new_mem_buf(data.bytes, (int)data.length);
        key = d2i_PKCS8PrivateKey_bio(bio, NULL, pemPassword, (void *)password.UTF8String);
        BIO_free(bio);
    }
    if (!key) {
        privateKey = false;
        bytes = data.bytes;
        key = d2i_PUBKEY(NULL, &bytes, data.length);
    }
    id result = nativeKey(key, privateKey);
    EVP_PKEY_free(key);
    *kind = privateKey ? kSecItemTypePrivateKey : kSecItemTypePublicKey;
    return result;
}

static OSStatus parsePKCS7(NSData *data, NSMutableArray *objects) {
    BIO *bio = BIO_new_mem_buf(data.bytes, (int)data.length);
    if (!bio) {
        return errSecAllocate;
    }
    PKCS7 *container = PEM_read_bio_PKCS7(bio, NULL, pemPassword, NULL);
    BIO_free(bio);
    if (!container) {
        const unsigned char *bytes = data.bytes;
        container = d2i_PKCS7(NULL, &bytes, data.length);
    }
    if (!container) {
        return errSecUnknownFormat;
    }
    if (PKCS7_type_is_signed(container) && container->d.sign) {
        STACK_OF(X509) *certificates = container->d.sign->cert;
        for (int i = 0; i < sk_X509_num(certificates); i++) {
            id cert = nativeCertificate(sk_X509_value(certificates, i));
            if (cert) {
                [objects addObject:cert];
            }
        }
    }
    PKCS7_free(container);
    return objects.count ? 0 : errSecDecode;
}

static OSStatus writePKCS7(BIO *bio, NSArray *objects, bool pem) {
    PKCS7 *container = PKCS7_new();
    if (!container) {
        return errSecAllocate;
    }
    bool ok = PKCS7_set_type(container, NID_pkcs7_signed) && PKCS7_content_new(container, NID_pkcs7_data);
    for (id item in objects) {
        if (!ok || CFGetTypeID(Ref(CFTypeRef, item)) != SecCertificateGetTypeID()) {
            ok = false;
            break;
        }
        X509 *cert = externalCertificate(Ref(SecCertificateRef, item));
        ok = cert && PKCS7_add_certificate(container, cert);
        X509_free(cert);
    }
    if (ok) {
        ok = pem ? PEM_write_bio_PKCS7(bio, container) : i2d_PKCS7_bio(bio, container);
    }
    PKCS7_free(container);
    return ok ? 0 : errSecUnknownFormat;
}

SEC OSStatus SecItemImport(CFDataRef input, CFStringRef filename, SecExternalFormat *format, SecExternalItemType *type,
                           SecItemImportExportFlags flags, const SecItemImportExportKeyParameters *params,
                           SecKeychainRef keychain, CFArrayRef *out) {
    (void)filename;
    (void)flags;
    NSData *data = Obj(input);
    if (!data.length || data.length > INT_MAX) {
        return errSecParam;
    }
    SecExternalFormat encoding = format ? *format : kSecFormatUnknown;
    SecExternalItemType kind = kSecItemTypeUnknown;
    NSMutableArray *objects = [NSMutableArray array];
    NSString *password = params ? passwordString(params->passphrase, 0) : nil;
    if (encoding == kSecFormatPKCS12 || encoding == kSecFormatUnknown) {
        OSStatus status = parseP12(data, password, objects);
        if (status == errSecAuthFailed && params && (params->flags & kSecKeySecurePassphrase)) {
            password = passwordString(NULL, params->flags);
            [objects removeAllObjects];
            status = parseP12(data, password, objects);
        }
        if (!status) {
            encoding = kSecFormatPKCS12;
        } else if (encoding == kSecFormatPKCS12 || status != errSecUnknownFormat) {
            return status;
        }
    }
    if (encoding == kSecFormatPKCS7 || encoding == kSecFormatUnknown) {
        OSStatus status = parsePKCS7(data, objects);
        if (!status) {
            encoding = kSecFormatPKCS7;
        } else if (encoding == kSecFormatPKCS7 || status != errSecUnknownFormat) {
            return status;
        }
    }
    if (!objects.count) {
        NSString *pem = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
        if ([pem containsString:@"-----BEGIN "]) {
            if ([pem containsString:@"ENCRYPTED"] && !password && params) {
                password = passwordString(NULL, params->flags);
            }
            for (NSString *part in [pem componentsSeparatedByString:@"-----BEGIN "]) {
                if (![part containsString:@"-----END "]) {
                    continue;
                }
                NSData *block = [[@"-----BEGIN " stringByAppendingString:part] dataUsingEncoding:NSUTF8StringEncoding];
                BIO *bio = BIO_new_mem_buf(block.bytes, (int)block.length);
                id object;
                if ([part hasPrefix:@"CERTIFICATE"]) {
                    X509 *cert = PEM_read_bio_X509(bio, NULL, pemPassword, NULL);
                    if (cert) {
                        object = nativeCertificate(cert);
                    }
                    X509_free(cert);
                    kind = kSecItemTypeCertificate;
                } else {
                    bool priv = ![part hasPrefix:@"PUBLIC KEY"];
                    EVP_PKEY *key = priv ? PEM_read_bio_PrivateKey(bio, NULL, pemPassword, (void *)password.UTF8String)
                                         : PEM_read_bio_PUBKEY(bio, NULL, pemPassword, NULL);
                    object = nativeKey(key, priv);
                    EVP_PKEY_free(key);
                    kind = priv ? kSecItemTypePrivateKey : kSecItemTypePublicKey;
                }
                BIO_free(bio);
                if (!object) {
                    return errSecDecode;
                }
                [objects addObject:object];
            }
        } else {
            id object = decodeDER(data, password, &kind);
            if (!object && params && (params->flags & kSecKeySecurePassphrase)) {
                object = decodeDER(data, passwordString(NULL, params->flags), &kind);
            }
            if (object) {
                [objects addObject:object];
            }
        }
        if (!objects.count) {
            return errSecUnknownFormat;
        }
        encoding = objects.count > 1                 ? kSecFormatPEMSequence
                   : kind == kSecItemTypeCertificate ? kSecFormatX509Cert
                                                     : kSecFormatOpenSSL;
    }
    OSStatus status = storeObjects(objects, keychain, params ? params->accessRef : NULL);
    if (status) {
        return status;
    }
    if (format) {
        *format = encoding;
    }
    if (type) {
        *type = objects.count > 1 || encoding == kSecFormatPKCS12 || encoding == kSecFormatPKCS7 ? kSecItemTypeAggregate
                                                                                                 : kind;
    }
    if (out) {
        *out = CopyRef(CFArrayRef, objects);
    }
    return 0;
}

static OSStatus writePKCS12(BIO *bio, NSArray *objects, NSString *password) {
    EVP_PKEY *key = NULL;
    X509 *leaf = NULL;
    STACK_OF(X509) *chain = sk_X509_new_null();
    OSStatus status = errSecParam;
    for (id value in objects) {
        if (CFGetTypeID(Ref(CFTypeRef, value)) == SecKeyGetTypeID()) {
            if (key) {
                goto done;
            }
            bool priv;
            key = externalKey(Ref(SecKeyRef, value), &priv);
            if (!key || !priv) {
                goto done;
            }
        } else {
            X509 *cert = externalCertificate(Ref(SecCertificateRef, value));
            if (!cert) {
                goto done;
            }
            sk_X509_push(chain, cert);
        }
    }
    for (int i = 0; i < sk_X509_num(chain); i++) {
        if (!key || X509_check_private_key(sk_X509_value(chain, i), key)) {
            leaf = sk_X509_delete(chain, i);
            break;
        }
    }
    if (leaf) {
        PKCS12 *p12 = PKCS12_create(password.UTF8String ?: "", NULL, key, leaf, chain, 0, 0, 0, 0, 0);
        if (p12 && i2d_PKCS12_bio(bio, p12)) {
            status = 0;
        }
        PKCS12_free(p12);
    }
done:
    X509_free(leaf);
    EVP_PKEY_free(key);
    sk_X509_pop_free(chain, X509_free);
    return status;
}

SEC OSStatus SecItemExport(CFTypeRef input, SecExternalFormat format, SecItemImportExportFlags flags,
                           const SecItemImportExportKeyParameters *params, CFDataRef *out) {
    NSArray *items = CFGetTypeID(input) == CFArrayGetTypeID() ? Obj(input) : @[ Obj(input) ];
    NSMutableArray *objects = [NSMutableArray array];
    for (id item in items) {
        __block id value = item;
        if ([item isKindOfClass:NSDictionary.class]) {
            OSStatus status = itemRead(item, false, ^OSStatus(NSMutableDictionary *record) {
                if (!itemAuthorized(record)) {
                    return errSecAuthFailed;
                }
                if (!record[@"data"]) {
                    return errSecInteractionNotAllowed;
                }
                if (record[@"attrs"][@"flags"]) {
                    uint32 flags;
                    [record[@"attrs"][@"flags"] getBytes:&flags length:sizeof(flags)];
                    if (!(flags & CSSM_KEYATTR_EXTRACTABLE)) {
                        return errSecDataNotAvailable;
                    }
                }
                value = itemObject(record);
                return value ? 0 : errSecInvalidItemRef;
            });
            if (status) {
                return status;
            }
        }
        CFTypeID type = CFGetTypeID(Ref(CFTypeRef, value));
        if (type == SecIdentityGetTypeID()) {
            SecCertificateRef cert = NULL;
            SecKeyRef key = NULL;
            if (SecIdentityCopyCertificate(Ref(SecIdentityRef, value), &cert)) {
                return errSecInvalidItemRef;
            }
            [objects addObject:CFBridgingRelease(cert)];
            if (SecIdentityCopyPrivateKey(Ref(SecIdentityRef, value), &key)) {
                return errSecInvalidItemRef;
            }
            [objects addObject:CFBridgingRelease(key)];
        } else if (type == SecCertificateGetTypeID() || type == SecKeyGetTypeID()) {
            [objects addObject:value];
        } else {
            return errSecParam;
        }
    }
    if (!objects.count) {
        return errSecItemNotFound;
    }
    bool pem = (flags & kSecItemPemArmour) || format == kSecFormatPEMSequence || objects.count > 1;
    bool wrap = format == kSecFormatWrappedPKCS8 || format == kSecFormatWrappedOpenSSL || format == kSecFormatPKCS12;
    NSString *password = params && wrap ? passwordString(params->passphrase, params->flags) : nil;
    if (wrap && !password) {
        return errSecPassphraseRequired;
    }
    BIO *bio = BIO_new(BIO_s_mem());
    if (!bio) {
        return errSecAllocate;
    }
    OSStatus status = 0;
    if (format == kSecFormatPKCS12) {
        status = writePKCS12(bio, objects, password);
    } else if (format == kSecFormatPKCS7) {
        status = writePKCS7(bio, objects, (flags & kSecItemPemArmour) != 0);
    } else {
        for (id value in objects) {
            int ok = 0;
            if (CFGetTypeID(Ref(CFTypeRef, value)) == SecCertificateGetTypeID()) {
                X509 *cert = externalCertificate(Ref(SecCertificateRef, value));
                if (cert) {
                    ok = pem ? PEM_write_bio_X509(bio, cert) : i2d_X509_bio(bio, cert);
                }
                X509_free(cert);
            } else {
                bool priv;
                EVP_PKEY *key = externalKey(Ref(SecKeyRef, value), &priv);
                if (key) {
                    if (!priv) {
                        ok = pem ? PEM_write_bio_PUBKEY(bio, key) : i2d_PUBKEY_bio(bio, key);
                    } else if (wrap) {
                        char *pass = (char *)password.UTF8String;
                        ok = (pem ? PEM_write_bio_PKCS8PrivateKey : i2d_PKCS8PrivateKey_bio)(
                            bio, key, EVP_aes_256_cbc(), pass, (int)strlen(pass), NULL, NULL);
                    } else {
                        ok = pem ? PEM_write_bio_PrivateKey(bio, key, NULL, NULL, 0, NULL, NULL)
                                 : i2d_PrivateKey_bio(bio, key);
                    }
                }
                EVP_PKEY_free(key);
            }
            if (!ok) {
                status = errSecUnknownFormat;
                break;
            }
        }
    }
    if (!status) {
        char *buffer = NULL;
        long length = BIO_get_mem_data(bio, &buffer);
        *out = CFDataCreate(NULL, (UInt8 *)buffer, length);
    }
    BIO_free(bio);
    return status;
}

static SecItemImportExportKeyParameters convertParams(const SecKeyImportExportParameters *params) {
    return (SecItemImportExportKeyParameters){.version = params->version,
                                              .flags = params->flags,
                                              .passphrase = params->passphrase,
                                              .alertTitle = params->alertTitle,
                                              .alertPrompt = params->alertPrompt,
                                              .accessRef = params->accessRef};
}

SEC OSStatus SecKeychainItemImport(CFDataRef data, CFStringRef filename, SecExternalFormat *format,
                                   SecExternalItemType *type, SecItemImportExportFlags flags,
                                   const SecKeyImportExportParameters *params, SecKeychainRef keychain,
                                   CFArrayRef *out) {
    SecItemImportExportKeyParameters converted;
    if (params) {
        converted = convertParams(params);
    }
    return SecItemImport(data, filename, format, type, flags, params ? &converted : NULL, keychain, out);
}

SEC OSStatus SecKeychainItemExport(CFTypeRef input, SecExternalFormat format, SecItemImportExportFlags flags,
                                   const SecKeyImportExportParameters *params, CFDataRef *out) {
    SecItemImportExportKeyParameters converted;
    if (params) {
        converted = convertParams(params);
    }
    return SecItemExport(input, format, flags, params ? &converted : NULL, out);
}

// SecKeyPriv.h version 4 key descriptor. The mobile SecKeyCreateWithData has no DH or DSA decoder.
typedef struct {
    uint32_t version;
    const char *name;
    uint32_t extraBytes;
    void (*initThroughCompute[7])(void);
    size_t (*blockSize)(SecKeyRef);
    CFDictionaryRef (*copyDictionary)(SecKeyRef);
    void (*describeThroughUnwrap[5])(void);
    CFDataRef (*copyExternalRepresentation)(SecKeyRef, CFErrorRef *);
    SecKeyRef (*copyPublicKey)(SecKeyRef);
    void (*operationThroughSetParameter[4])(void);
} KeyDescriptor;

extern SecKeyRef SecKeyCreate(CFAllocatorRef, const KeyDescriptor *, const uint8_t *, CFIndex,
                              uint32_t) CF_RETURNS_RETAINED;

static char keyInfo;

static CFDictionaryRef legacyAttributes(SecKeyRef key) {
    return CopyRef(CFDictionaryRef, objc_getAssociatedObject(Obj(key), &keyInfo)[@"attributes"]);
}

static CFDataRef legacyRepresentation(SecKeyRef key, CFErrorRef *error __unused) {
    return CopyRef(CFDataRef, objc_getAssociatedObject(Obj(key), &keyInfo)[@"data"]);
}

static SecKeyRef legacyPublicKey(SecKeyRef key) {
    return CopyRef(SecKeyRef, objc_getAssociatedObject(Obj(key), &keyInfo)[@"public"] ?: Obj(key));
}

static size_t legacySize(SecKeyRef key) {
    return [objc_getAssociatedObject(Obj(key), &keyInfo)[@"bytes"] unsignedIntegerValue];
}

static id legacyKey(EVP_PKEY *key, bool priv) {
    static const KeyDescriptor descriptor = {
        .version = 4,
        .name = "SwiptermLegacyKey",
        .blockSize = legacySize,
        .copyDictionary = legacyAttributes,
        .copyExternalRepresentation = legacyRepresentation,
        .copyPublicKey = legacyPublicKey,
    };
    int kind = EVP_PKEY_base_id(key);
    if (kind != EVP_PKEY_DSA && kind != EVP_PKEY_DH) {
        return nil;
    }
    unsigned char *p = NULL;
    int n = i2d_PUBKEY(key, &p);
    if (n <= 0) {
        return nil;
    }
    unsigned char hash[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(p, n, hash);
    if (priv) {
        OPENSSL_free(p);
        p = NULL;
        PKCS8_PRIV_KEY_INFO *info = EVP_PKEY2PKCS8(key);
        if (!info) {
            return nil;
        }
        n = i2d_PKCS8_PRIV_KEY_INFO(info, &p);
        PKCS8_PRIV_KEY_INFO_free(info);
        if (n <= 0) {
            return nil;
        }
    }
    NSData *encoded = [NSData dataWithBytes:p length:n];
    OPENSSL_cleanse(p, n);
    OPENSSL_free(p);
    int bits = EVP_PKEY_bits(key);
    NSDictionary *attributes = @{
        Obj(kSecAttrKeyType) : @(kind == EVP_PKEY_DSA ? CSSM_ALGID_DSA : CSSM_ALGID_DH).stringValue,
        Obj(kSecAttrKeyClass) : priv ? Obj(kSecAttrKeyClassPrivate) : Obj(kSecAttrKeyClassPublic),
        Obj(kSecAttrApplicationLabel) : [NSData dataWithBytes:hash length:sizeof(hash)],
        Obj(kSecAttrKeySizeInBits) : @(bits),
        Obj(kSecAttrCanDerive) : @(kind == EVP_PKEY_DH),
        Obj(kSecAttrCanSign) : @(priv && kind == EVP_PKEY_DSA),
        Obj(kSecAttrCanVerify) : @(!priv && kind == EVP_PKEY_DSA)
    };
    NSMutableDictionary *values =
        [@{@"data" : encoded,
           @"attributes" : attributes,
           @"bytes" : @((bits + 7) / 8)} mutableCopy];
    if (priv) {
        values[@"public"] = legacyKey(key, false);
    }
    id result = CFBridgingRelease(SecKeyCreate(NULL, &descriptor, NULL, 0, 0));
    if (result) {
        objc_setAssociatedObject(result, &keyInfo, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return result;
}

static id generatePair(CSSM_ALGORITHMS algorithm, uint32 bits) {
    if (algorithm == CSSM_ALGID_RSA) {
        NSDictionary *params = @{
            Obj(kSecAttrKeyType) : Obj(kSecAttrKeyTypeRSA),
            Obj(kSecAttrKeySizeInBits) : @(bits),
            Obj(kSecAttrIsPermanent) : @NO
        };
        CFErrorRef error = NULL;
        id key = CFBridgingRelease(SecKeyCreateRandomKey(Ref(CFDictionaryRef, params), &error));
        BOOL legacySize = error && CFErrorGetCode(error) == errSecParam;
        if (error) {
            CFRelease(error);
        }
        if (key || !legacySize) {
            return key;
        }
    }
    EVP_PKEY *pair = EVP_PKEY_new();
    if (!pair) {
        return nil;
    }
    bool ok = false;
    if (algorithm == CSSM_ALGID_DSA) {
        DSA *dsa = DSA_new();
        ok = dsa && DSA_generate_parameters_ex(dsa, bits, NULL, 0, NULL, NULL, NULL) && DSA_generate_key(dsa) &&
             EVP_PKEY_set1_DSA(pair, dsa);
        DSA_free(dsa);
    } else if (algorithm == CSSM_ALGID_DH) {
        DH *dh = DH_new();
        ok = dh && DH_generate_parameters_ex(dh, bits, DH_GENERATOR_2, NULL) && DH_generate_key(dh) &&
             EVP_PKEY_set1_DH(pair, dh);
        DH_free(dh);
    } else if (algorithm == CSSM_ALGID_RSA) {
        RSA *rsa = RSA_new();
        BIGNUM *e = BN_new();
        ok = rsa && e && BN_set_word(e, RSA_F4) && RSA_generate_key_ex(rsa, bits, e, NULL) &&
             EVP_PKEY_set1_RSA(pair, rsa);
        BN_free(e);
        RSA_free(rsa);
    }
    id result = ok ? nativeKey(pair, true) : nil;
    EVP_PKEY_free(pair);
    return result;
}

SEC OSStatus SecKeyCreatePair(SecKeychainRef chain, CSSM_ALGORITHMS algorithm, uint32 bits, CSSM_CC_HANDLE context,
                              CSSM_KEYUSE publicUsage, uint32 publicAttrs, CSSM_KEYUSE privateUsage,
                              uint32 privateAttrs, SecAccessRef access, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    if (context) {
        return errSecInvalidContext;
    }
    if (algorithm != CSSM_ALGID_RSA && algorithm != CSSM_ALGID_DSA && algorithm != CSSM_ALGID_DH) {
        return errSecInvalidAlgorithm;
    }
    if (bits < 512 || bits > 16384 || bits % 8) {
        return errSecUnsupportedKeySize;
    }
    id priv = generatePair(algorithm, bits);
    if (!priv) {
        return errSecUnsupportedKeySize;
    }
    id pub = CFBridgingRelease(SecKeyCopyPublicKey(Ref(SecKeyRef, priv)));
    if (!pub) {
        return errSecInvalidKeyRef;
    }
    if ((publicAttrs | privateAttrs) & CSSM_KEYATTR_PERMANENT) {
        NSString *path = keychainPath(chain);
        NSMutableArray *refs = [NSMutableArray array];
        OSStatus status = keychainRead(path, true, ^OSStatus(NSMutableDictionary *db) {
            for (id key in @[ pub, priv ]) {
                uint32 flags = key == pub ? publicAttrs : privateAttrs;
                if (!(flags & CSSM_KEYATTR_PERMANENT)) {
                    continue;
                }
                CSSM_KEYUSE usage = key == pub ? publicUsage : privateUsage;
                SecItemClass kind = key == pub ? kSecPublicKeyItemClass : kSecPrivateKeyItemClass;
                NSData *bytes = CFBridgingRelease(SecKeyCopyExternalRepresentation(Ref(SecKeyRef, key), NULL));
                NSDictionary *values = CFBridgingRelease(SecKeyCopyAttributes(Ref(SecKeyRef, key)));
                if (!bytes || !values) {
                    return errSecDataNotAvailable;
                }
                NSMutableDictionary *attrs = keyRecordAttributes(values);
                attrs[@"labl"] = [[Obj(access) firstObject][@"label"] dataUsingEncoding:NSUTF8StringEncoding];
                attrs[@"usage"] = [NSData dataWithBytes:&usage length:sizeof(usage)];
                attrs[@"flags"] = [NSData dataWithBytes:&flags length:sizeof(flags)];
                NSDictionary *ref;
                OSStatus result = itemInsert(db, path, kind, attrs, bytes, Obj(access), &ref);
                if (result) {
                    return result;
                }
                [refs addObject:ref];
            }
            return 0;
        });
        if (status) {
            return status;
        }
        for (id ref in refs) {
            keychainEvent(kSecAddEvent, path, ref);
        }
    }
    if (publicKey) {
        *publicKey = CopyRef(SecKeyRef, pub);
    }
    if (privateKey) {
        *privateKey = CopyRef(SecKeyRef, priv);
    }
    return 0;
}
