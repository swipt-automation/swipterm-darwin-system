#import <Foundation/Foundation.h>
#import <Security/Security.h>

@interface SwiptermCertificateData : NSObject
@property(nonatomic, readonly) SecCertificateRef certificate;
@end

@implementation SwiptermCertificateData

- (instancetype)initWithCertificate:(SecCertificateRef)certificate {
    if ((self = [super init])) {
        if (!certificate) {
            return nil;
        }
        _certificate = (SecCertificateRef)CFRetain(certificate);
    }
    return self;
}

- (void)dealloc {
    if (_certificate) {
        CFRelease(_certificate);
    }
}

@end
