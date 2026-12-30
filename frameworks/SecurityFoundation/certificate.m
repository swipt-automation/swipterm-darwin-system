#import <Foundation/Foundation.h>
#import <Security/Security.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

extern CFAbsoluteTime SecCertificateNotValidAfter(SecCertificateRef certificate);

@interface SwiptermCertificateData : NSObject
@end

@implementation SwiptermCertificateData {
    SecCertificateRef _certificate;
    SecTrustRef _trust;
    NSData *_bytes;
    CSSM_DATA _data;
}

- (instancetype)initWithCertificate:(SecCertificateRef)certificate {
    if ((self = [super init])) {
        if (!certificate) {
            return nil;
        }
        [self setCertificate:certificate];
    }
    return self;
}

- (instancetype)initWithData:(const CSSM_DATA *)data {
    if (!data || !data->Data) {
        return nil;
    }
    SecCertificateRef certificate = SecCertificateCreateWithData(
        nullptr, (__bridge CFDataRef)[NSData dataWithBytes:data->Data length:data->Length]);
    self = [self initWithCertificate:certificate];
    if (certificate) {
        CFRelease(certificate);
    }
    return self;
}

- (instancetype)initWithTrust:(SecTrustRef)trust {
    NSArray *chain = trust ? CFBridgingRelease(SecTrustCopyCertificateChain(trust)) : nil;
    if ((self = [self initWithCertificate:(__bridge SecCertificateRef)chain.firstObject])) {
        [self setTrust:trust];
    }
    return self;
}

- (void)dealloc {
    if (_certificate) {
        CFRelease(_certificate);
    }
    if (_trust) {
        CFRelease(_trust);
    }
}

- (SecCertificateRef)certificate {
    return _certificate;
}

- (void)setCertificate:(SecCertificateRef)certificate {
    if (certificate) {
        CFRetain(certificate);
    }
    if (_certificate) {
        CFRelease(_certificate);
    }
    _certificate = certificate;
    _bytes = certificate ? CFBridgingRelease(SecCertificateCopyData(certificate)) : nil;
    _data = (CSSM_DATA){.Length = _bytes.length, .Data = (uint8 *)_bytes.bytes};
}

- (SecTrustRef)trust {
    return _trust;
}

- (void)setTrust:(SecTrustRef)trust {
    if (trust) {
        CFRetain(trust);
    }
    if (_trust) {
        CFRelease(_trust);
    }
    _trust = trust;
}

- (CSSM_DATA *)data {
    return &_data;
}

- (CSSM_DATA *)certData {
    return &_data;
}

- (NSDate *)expirationDate {
    return _certificate ? [NSDate dateWithTimeIntervalSinceReferenceDate:SecCertificateNotValidAfter(_certificate)] : nil;
}

- (BOOL)expired {
    NSDate *date = self.expirationDate;
    return date && date.timeIntervalSinceNow < 0;
}

- (SecKeychainRef)keychain {
    SecKeychainRef keychain = nullptr;
    if (_certificate) {
        SecKeychainItemCopyKeychain((SecKeychainItemRef)_certificate, &keychain);
    }
    return keychain ? (SecKeychainRef)CFAutorelease(keychain) : nullptr;
}

- (BOOL)isEqual:(id)other {
    return [other isKindOfClass:SwiptermCertificateData.class] &&
           [_bytes isEqualToData:((SwiptermCertificateData *)other)->_bytes];
}

- (NSUInteger)hash {
    return _bytes.hash;
}

@end

#pragma clang diagnostic pop
