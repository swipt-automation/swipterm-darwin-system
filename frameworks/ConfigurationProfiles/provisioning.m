#import "swipterm.h"
#import <Foundation/Foundation.h>
#import <Security/CMSDecoder.h>

SWIPTERM_EXPORT NSString *const CPInstalledProvisioningProfilesDataKey = @"CPInstalledProvisioningProfilesDataKey";
SWIPTERM_EXPORT NSString *const CPInstalledProvisioningProfilesDictionaryKey =
    @"CPInstalledProvisioningProfilesDictionaryKey";
SWIPTERM_EXPORT NSString *const CPInstalledProvisioningProfilesDictionaryApplicationIdentifierPrefixKey =
    @"ApplicationIdentifierPrefix";
SWIPTERM_EXPORT NSString *const CPInstalledProvisioningProfilesUserDataKey =
    @"CPInstalledProvisioningProfilesUserDataKey";

SWIPTERM_EXPORT
@interface CPProvisioningProfile : NSObject <NSSecureCoding>
+ (instancetype)profileFromDict:(NSDictionary *)dict;
- (instancetype)initFromDict:(NSDictionary *)dict;
- (NSDictionary *)profileDict;
- (NSString *)uuid;
- (NSString *)name;
- (NSString *)appName;
- (NSString *)applicationID;
- (NSString *)teamName;
- (NSArray<NSString *> *)teamIdentifier;
- (NSDictionary *)entitlements;
- (NSDate *)creationDate;
- (NSDate *)expirationDate;
- (NSArray<NSData *> *)developerCertificates;
- (NSArray<NSString *> *)provisionedDevices;
- (BOOL)provisionedForAllDevices;
- (BOOL)hasExpired;
- (NSDictionary *)userData;
- (id)userDataForKey:(NSString *)key;
- (void)setUserData:(id)value forKey:(NSString *)key;
- (int)verificationState;
- (NSString *)signerName;
@end

static int verifyCMSSignature(NSData *data, NSString **signerNameOut) {
    if (signerNameOut) {
        *signerNameOut = nil;
    }
    if (![data isKindOfClass:NSData.class] || !data.length) {
        return 0;
    }
    CMSDecoderRef decoder = NULL;
    if (CMSDecoderCreate(&decoder) != errSecSuccess || !decoder) {
        return 0;
    }
    int state = 0;
    if (CMSDecoderUpdateMessage(decoder, data.bytes, data.length) == errSecSuccess &&
        CMSDecoderFinalizeMessage(decoder) == errSecSuccess) {
        size_t signers = 0;
        if (CMSDecoderGetNumSigners(decoder, &signers) == errSecSuccess && signers > 0) {
            SecPolicyRef policy = SecPolicyCreateBasicX509();
            CMSSignerStatus status = kCMSSignerUnsigned;
            if (policy &&
                CMSDecoderCopySignerStatus(decoder, 0, policy, true, &status, NULL, NULL) == errSecSuccess) {
                state = status == kCMSSignerValid ? 1 : 2;
            } else {
                state = 2;
            }
            if (policy) {
                CFRelease(policy);
            }
            if (signerNameOut) {
                SecCertificateRef cert = NULL;
                if (CMSDecoderCopySignerCert(decoder, 0, &cert) == errSecSuccess && cert) {
                    *signerNameOut = CFBridgingRelease(SecCertificateCopySubjectSummary(cert));
                    CFRelease(cert);
                }
            }
        }
    }
    CFRelease(decoder);
    return state;
}

@implementation CPProvisioningProfile {
    NSMutableDictionary *_profileDict;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

+ (instancetype)profileFromDict:(NSDictionary *)dict {
    return [[self alloc] initFromDict:dict];
}

- (instancetype)initFromDict:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    if ((self = [super init])) {
        _profileDict = [dict mutableCopy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSSet *classes = [NSSet setWithObjects:NSDictionary.class, NSArray.class, NSString.class, NSNumber.class,
                                           NSData.class, NSDate.class, nil];
    NSDictionary *dict = [coder decodeObjectOfClasses:classes forKey:@"profileDict"];
    return [self initFromDict:dict];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_profileDict forKey:@"profileDict"];
}

- (NSDictionary *)profileDict {
    return _profileDict;
}

- (NSDictionary *)innerDictionary {
    id inner = _profileDict[CPInstalledProvisioningProfilesDictionaryKey];
    return [inner isKindOfClass:NSDictionary.class] ? inner : nil;
}

- (NSString *)uuid {
    return self.innerDictionary[@"UUID"];
}

- (NSString *)name {
    return self.innerDictionary[@"Name"];
}

- (NSString *)appName {
    return self.innerDictionary[@"AppIDName"];
}

- (NSString *)applicationID {
    NSDictionary *inner = self.innerDictionary;
    id rawEntitlements = inner[@"Entitlements"];
    NSDictionary *entitlements = [rawEntitlements isKindOfClass:NSDictionary.class] ? rawEntitlements : nil;
    return entitlements[@"com.apple.application-identifier"] ?: inner[@"com.apple.application-identifier"]
                                                             ?: entitlements[@"application-identifier"];
}

- (NSString *)teamName {
    return self.innerDictionary[@"TeamName"];
}

- (NSArray<NSString *> *)teamIdentifier {
    return self.innerDictionary[@"TeamIdentifier"];
}

- (NSDictionary *)entitlements {
    return self.innerDictionary[@"Entitlements"];
}

- (NSDate *)creationDate {
    return self.innerDictionary[@"CreationDate"];
}

- (NSDate *)expirationDate {
    return self.innerDictionary[@"ExpirationDate"];
}

- (NSArray<NSData *> *)developerCertificates {
    return self.innerDictionary[@"DeveloperCertificates"];
}

- (NSArray<NSString *> *)provisionedDevices {
    return self.innerDictionary[@"ProvisionedDevices"];
}

- (BOOL)provisionedForAllDevices {
    return [self.innerDictionary[@"ProvisionsAllDevices"] boolValue];
}

- (BOOL)hasExpired {
    NSDate *expiration = self.expirationDate;
    return expiration ? expiration.timeIntervalSinceNow < 0 : NO;
}

- (NSDictionary *)userData {
    id data = _profileDict[CPInstalledProvisioningProfilesUserDataKey];
    return [data isKindOfClass:NSDictionary.class] ? data : nil;
}

- (id)userDataForKey:(NSString *)key {
    return key ? self.userData[key] : nil;
}

- (void)setUserData:(id)value forKey:(NSString *)key {
    if (!key) {
        return;
    }
    NSMutableDictionary *data = [self.userData mutableCopy] ?: [NSMutableDictionary dictionary];
    data[key] = value;
    _profileDict[CPInstalledProvisioningProfilesUserDataKey] = data;
}

- (int)verificationState {
    return verifyCMSSignature(_profileDict[CPInstalledProvisioningProfilesDataKey], NULL);
}

- (NSString *)signerName {
    NSString *name = nil;
    verifyCMSSignature(_profileDict[CPInstalledProvisioningProfilesDataKey], &name);
    return name;
}

@end

static NSData *decodeCMSContent(NSData *data) {
    CMSDecoderRef decoder = NULL;
    if (CMSDecoderCreate(&decoder) != errSecSuccess || !decoder) {
        return nil;
    }
    NSData *content = nil;
    if (CMSDecoderUpdateMessage(decoder, data.bytes, data.length) == errSecSuccess &&
        CMSDecoderFinalizeMessage(decoder) == errSecSuccess) {
        CFDataRef extracted = NULL;
        if (CMSDecoderCopyContent(decoder, &extracted) == errSecSuccess && extracted) {
            content = CFBridgingRelease(extracted);
        }
    }
    CFRelease(decoder);
    return content;
}

SWIPTERM_EXPORT
@interface CPProvisioningManager : NSObject
+ (instancetype)sharedProvisioningManager;
+ (instancetype)sharedProvisioningManager:(id)options;
- (NSDictionary *)validateAndCopyProfileFromData:(NSData *)data error:(NSError **)error;
- (NSDictionary *)combinedProvisioningDictionaryFromData:(NSData *)data
                                            withUserData:(NSDictionary *)userData
                                                   error:(NSError **)error;
@end

@implementation CPProvisioningManager

+ (instancetype)sharedProvisioningManager {
    static CPProvisioningManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        manager = [self new];
    });
    return manager;
}

+ (instancetype)sharedProvisioningManager:(id)options {
    (void)options;
    return [self sharedProvisioningManager];
}

- (NSDictionary *)validateAndCopyProfileFromData:(NSData *)data error:(NSError **)error {
    if (![data isKindOfClass:NSData.class] || !data.length) {
        if (error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSPropertyListReadCorruptError userInfo:nil];
        }
        return nil;
    }
    // ConfigurationProfiles extracts the CMS payload when signed and falls back to parsing raw plist bytes.
    NSData *payload = decodeCMSContent(data) ?: data;
    id plist = [NSPropertyListSerialization propertyListWithData:payload
                                                         options:NSPropertyListMutableContainersAndLeaves
                                                          format:NULL
                                                           error:error];
    if (![plist isKindOfClass:NSDictionary.class]) {
        if (error && !*error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSPropertyListReadCorruptError userInfo:nil];
        }
        return nil;
    }
    return plist;
}

- (NSDictionary *)combinedProvisioningDictionaryFromData:(NSData *)data
                                            withUserData:(NSDictionary *)userData
                                                   error:(NSError **)error {
    NSMutableDictionary *profile = [[self validateAndCopyProfileFromData:data error:error] mutableCopy];
    if (!profile) {
        return nil;
    }
    id entitlements = profile[@"Entitlements"];
    if ([entitlements isKindOfClass:NSDictionary.class] && !profile[@"com.apple.application-identifier"]) {
        id appID = entitlements[@"com.apple.application-identifier"];
        if (appID) {
            profile[@"com.apple.application-identifier"] = appID;
        }
    }
    NSMutableDictionary *combined = [@{
        CPInstalledProvisioningProfilesDataKey : data,
        CPInstalledProvisioningProfilesDictionaryKey : profile,
    } mutableCopy];
    if (userData) {
        combined[CPInstalledProvisioningProfilesUserDataKey] = [userData mutableCopy];
    }
    return combined;
}

@end
