#import "store.h"
#include <Security/oids.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

SEC const CFStringRef kSecOIDX509V1ValidityNotBefore = CFSTR("2.16.840.1.113741.2.1.1.1.6");
SEC const CFStringRef kSecOIDX509V1ValidityNotAfter = CFSTR("2.16.840.1.113741.2.1.1.1.7");
SEC const CFStringRef kSecOIDX509V1SubjectName = CFSTR("2.16.840.1.113741.2.1.1.1.8");
SEC const CFStringRef kSecOIDX509V1IssuerName = CFSTR("2.16.840.1.113741.2.1.1.1.5");
SEC const CFStringRef kSecOIDX509V1SerialNumber = CFSTR("2.16.840.1.113741.2.1.1.1.3");
SEC const CFStringRef kSecSubjectAltNameIPAddress = CFSTR("iPAddress");

extern const UInt8 *SecCertificateGetBytePtr(SecCertificateRef cert);
extern CFIndex SecCertificateGetLength(SecCertificateRef cert);

static NSDictionary *property(NSString *type, NSString *label, id value) {
    return @{@"type" : type, @"label" : label, @"value" : value};
}

static NSArray *nameProperties(X509_NAME *name) {
    NSMutableArray *values = [NSMutableArray array];
    for (int i = 0; i < X509_NAME_entry_count(name); i++) {
        X509_NAME_ENTRY *entry = X509_NAME_get_entry(name, i);
        char oid[128];
        OBJ_obj2txt(oid, sizeof(oid), X509_NAME_ENTRY_get_object(entry), 1);
        unsigned char *utf8 = NULL;
        int length = ASN1_STRING_to_UTF8(&utf8, X509_NAME_ENTRY_get_data(entry));
        if (length < 0) {
            continue;
        }
        NSString *text = [[NSString alloc] initWithBytes:utf8 length:length encoding:NSUTF8StringEncoding];
        OPENSSL_free(utf8);
        if (text) {
            [values addObject:property(@"string", @(oid), text)];
        }
    }
    return values;
}

static NSNumber *dateValue(const ASN1_TIME *value) {
    struct tm tm = {};
    if (!ASN1_TIME_to_tm(value, &tm)) {
        return nil;
    }
    return @(timegm(&tm) - kCFAbsoluteTimeIntervalSince1970);
}

SEC CFDictionaryRef SecCertificateCopyValues(SecCertificateRef cert, CFArrayRef keys, CFErrorRef *error) {
    const unsigned char *bytes = SecCertificateGetBytePtr(cert);
    X509 *x509 = d2i_X509(NULL, &bytes, SecCertificateGetLength(cert));
    if (!x509) {
        if (error) {
            *error = CFErrorCreate(NULL, kCFErrorDomainOSStatus, errSecDecode, NULL);
        }
        return NULL;
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    void (^add)(CFStringRef, NSString *, id) = ^(CFStringRef oid, NSString *type, id value) {
        if (value && (!keys || [Obj(keys) containsObject:Obj(oid)])) {
            result[Obj(oid)] = property(type, Obj(oid), value);
        }
    };
    add(kSecOIDX509V1SubjectName, @"section", nameProperties(X509_get_subject_name(x509)));
    add(kSecOIDX509V1IssuerName, @"section", nameProperties(X509_get_issuer_name(x509)));
    add(kSecOIDX509V1SerialNumber, @"data", CFBridgingRelease(SecCertificateCopySerialNumberData(cert, NULL)));
    add(kSecOIDX509V1ValidityNotBefore, @"date", dateValue(X509_get0_notBefore(x509)));
    add(kSecOIDX509V1ValidityNotAfter, @"date", dateValue(X509_get0_notAfter(x509)));
    for (int i = 0; i < X509_get_ext_count(x509); i++) {
        X509_EXTENSION *extension = X509_get_ext(x509, i);
        char oid[128];
        OBJ_obj2txt(oid, sizeof(oid), X509_EXTENSION_get_object(extension), 1);
        ASN1_OCTET_STRING *value = X509_EXTENSION_get_data(extension);
        add(Ref(CFStringRef, @(oid)), @"data",
            [NSData dataWithBytes:ASN1_STRING_get0_data(value) length:ASN1_STRING_length(value)]);
    }
    X509_free(x509);
    return CopyRef(CFDictionaryRef, result);
}

SEC OSStatus SecCertificateCreateFromData(const CSSM_DATA *data, CSSM_CERT_TYPE type, CSSM_CERT_ENCODING encoding,
                                          SecCertificateRef *cert) {
    if (type != CSSM_CERT_X_509v3 || encoding != CSSM_CERT_ENCODING_DER) {
        return errSecUnknownFormat;
    }
    *cert = certificateFromData([NSData dataWithBytes:data->Data length:data->Length]);
    return *cert ? 0 : errSecDecode;
}

SEC OSStatus SecCertificateGetData(SecCertificateRef cert, CSSM_DATA_PTR data) {
    data->Length = SecCertificateGetLength(cert);
    data->Data = (uint8_t *)SecCertificateGetBytePtr(cert);
    return 0;
}

SEC OSStatus SecCertificateAddToKeychain(SecCertificateRef cert, SecKeychainRef keychain) {
    return addSecurityObject(keychainPath(keychain), Obj(cert), nil, 0, 0, NULL);
}

static NSString *normalizedAlias(NSString *name) {
    NSRange at = [name rangeOfString:@"@"];
    if (at.location == NSNotFound) {
        return name;
    }
    return [[name substringToIndex:NSMaxRange(at)]
        stringByAppendingString:[name substringFromIndex:NSMaxRange(at)].lowercaseString];
}

SEC OSStatus SecKeychainSearchCreateForCertificateByEmail(CFTypeRef refs, const char *email,
                                                          SecKeychainSearchRef *out) {
    NSMutableArray *results = [NSMutableArray array];
    OSStatus status = itemSearch(refs, kSecCertificateItemClass, @{}, results);
    if (status && status != errSecItemNotFound) {
        return status;
    }
    NSMutableArray *matches = [NSMutableArray array];
    NSString *alias = email ? normalizedAlias(@(email)) : nil;
    for (id ref in results) {
        itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
            SecCertificateRef cert = Ref(SecCertificateRef, itemObject(ref, record));
            if (!cert) {
                return errSecDecode;
            }
            CFArrayRef emails = NULL;
            SecCertificateCopyEmailAddresses(cert, &emails);
            NSArray *names = CFBridgingRelease(emails);
            if (!names.count) {
                NSString *label = CFBridgingRelease(SecCertificateCopySubjectSummary(cert));
                names = @[ label ?: @"X509 Certificate" ];
            }
            for (NSString *name in names) {
                if (!alias || [normalizedAlias(name) isEqual:alias]) {
                    [matches addObject:ref];
                    break;
                }
            }
            return 0;
        });
    }
    *out = CopyRef(SecKeychainSearchRef, matches.objectEnumerator);
    return 0;
}

SEC OSStatus SecCertificateFindByEmail(CFTypeRef refs, const char *email, SecCertificateRef *cert) {
    SecKeychainSearchRef search = NULL;
    OSStatus status = SecKeychainSearchCreateForCertificateByEmail(refs, email, &search);
    if (!status) {
        status = SecKeychainSearchCopyNext(search, (SecKeychainItemRef *)cert);
        CFRelease(search);
    }
    return status;
}
