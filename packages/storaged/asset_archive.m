#import "storaged.h"
#import "swipterm.h"
#import <AppleArchive/AppleArchive.h>
#import <AppleArchive/AppleEncryptedArchive.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include <fcntl.h>

extern CFArrayRef SecTrustGetAppleAnchors(void);

static NSData *base64(NSString *value) {
    if (![value isKindOfClass:NSString.class]) {
        return nil;
    }
    value = [[value stringByReplacingOccurrencesOfString:@"-"
                                              withString:@"+"] stringByReplacingOccurrencesOfString:@"_"
                                                                                         withString:@"/"];
    value = [value stringByPaddingToLength:(value.length + 3) & ~3ul withString:@"=" startingAtIndex:0];
    return [[NSData alloc] initWithBase64EncodedString:value options:0];
}

static NSData *sha256(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static bool verify_catalog(NSArray<NSString *> *parts, NSArray *chain) {
    NSMutableArray *certificates = [NSMutableArray array];
    for (NSString *encoded in chain) {
        NSData *data = base64(encoded);
        if (!data) {
            return false;
        }
        id certificate = CFBridgingRelease(SecCertificateCreateWithData(NULL, (__bridge CFDataRef)data));
        if (!certificate) {
            return false;
        }
        [certificates addObject:certificate];
    }
    if (!certificates.count) {
        return false;
    }
    id policy = CFBridgingRelease(SecPolicyCreateBasicX509());
    SecTrustRef trust = NULL;
    if (SecTrustCreateWithCertificates((__bridge CFArrayRef)certificates, (__bridge SecPolicyRef)policy, &trust)) {
        return false;
    }
    SecTrustSetNetworkFetchAllowed(trust, false);
    bool valid = !SecTrustSetAnchorCertificates(trust, SecTrustGetAppleAnchors()) &&
                 SecTrustEvaluateWithError(trust, NULL);
    NSArray *path = valid ? CFBridgingRelease(SecTrustCopyCertificateChain(trust)) : nil;
    CFRelease(trust);
    if (!path.count) {
        return false;
    }
    NSData *root = CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)path.lastObject));
    // Apple Root CA - G3 and the production Pallas signing identity.
    if (![sha256(root) isEqual:base64(@"YzQ6v7iaagPrtX6bP1+nvnxPXHVvMBezqMSIw2U+kXk=")]) {
        return false;
    }
    SecCertificateRef signer = (__bridge SecCertificateRef)path.firstObject;
    NSString *subject = CFBridgingRelease(SecCertificateCopySubjectSummary(signer));
    if (![subject isEqual:@"Pallas ECDH SIGN PROD"]) {
        return false;
    }
    NSString *message = [NSString stringWithFormat:@"%@.%@", parts[0], parts[1]];
    NSData *signature = base64(parts[2]);
    if (!signature.length) {
        return false;
    }
    SecKeyRef key = SecCertificateCopyKey(signer);
    if (!key) {
        return false;
    }
    valid = SecKeyVerifySignature(key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                  (__bridge CFDataRef)[message dataUsingEncoding:NSASCIIStringEncoding],
                                  (__bridge CFDataRef)signature, NULL);
    CFRelease(key);
    return valid;
}

NSDictionary *asset_catalog(NSData *data, NSString *type) {
    NSString *token = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
    NSArray *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 3) {
        return nil;
    }
    NSData *header = base64(parts[0]);
    NSDictionary *fields = header ? [NSJSONSerialization JSONObjectWithData:header options:0 error:NULL] : nil;
    if (![fields isKindOfClass:NSDictionary.class] || ![fields[@"alg"] isEqual:@"ES256"] ||
        ![fields[@"x5c"] isKindOfClass:NSArray.class] || !verify_catalog(parts, fields[@"x5c"])) {
        return nil;
    }
    NSData *payload = base64(parts[1]);
    NSDictionary *catalog = payload ? [NSJSONSerialization JSONObjectWithData:payload
                                                                      options:NSJSONReadingMutableContainers
                                                                        error:NULL]
                                    : nil;
    if (![catalog[@"Assets"] isKindOfClass:NSArray.class]) {
        return nil;
    }
    for (NSMutableDictionary *asset in catalog[@"Assets"]) {
        if (![asset[@"AssetType"] isEqual:type]) {
            return nil;
        }
        for (NSString *field in @[ @"_Measurement", @"_Measurement-SHA256" ]) {
            if (asset[field]) {
                asset[field] = base64(asset[field]);
            }
        }
    }
    NSISO8601DateFormatter *dates = [NSISO8601DateFormatter new];
    dates.formatOptions = NSISO8601DateFormatWithFullDate;
    NSDate *posted = [dates dateFromString:catalog[@"PostingDate"]];
    if (!posted || !catalog[@"AssetSetId"]) {
        return nil;
    }
    return @{
        @"Assets" : catalog[@"Assets"],
        @"AssetType" : type,
        @"CachedAssetSetId" : catalog[@"AssetSetId"],
        @"postedDate" : posted,
        @"catalogInfo" : @{@"isLiveServer" : @YES},
        @"lastTimeChecked" : [NSDate date],
        @"DownloadedFromLive" : @"https://gdmf.apple.com/v2/assets"
    };
}

// MAGetAssetIdFromDict uses legacy SHA-1 identifiers for directory names, independent of download verification.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static void name_hash(NSString *string, unsigned char *hash) {
    CC_SHA1(string.UTF8String, (CC_LONG)string.length + 1, hash);
}

NSString *asset_identifier(NSDictionary *attributes) {
    unsigned char result[CC_SHA1_DIGEST_LENGTH], pair[CC_SHA1_DIGEST_LENGTH * 2], value[CC_SHA1_DIGEST_LENGTH];
    name_hash(attributes[@"AssetType"], result);
    name_hash(@"dictionary", value);
    for (size_t i = 0; i < sizeof(result); ++i) {
        result[i] ^= value[i];
    }
    for (NSString *key in attributes) {
        if ([key hasPrefix:@"_"] && ![key isEqual:@"_ContentVersion"] && ![key isEqual:@"_CompatibilityVersion"] &&
            ![key isEqual:@"_MasteredVersion"]) {
            continue;
        }
        name_hash(key, pair);
        id field = attributes[key];
        unsigned char *second = pair + sizeof(result);
        if ([field isKindOfClass:NSString.class]) {
            name_hash(field, second);
        } else if (CFGetTypeID((__bridge CFTypeRef)field) == CFBooleanGetTypeID()) {
            bool flag = [field boolValue];
            CC_SHA1(&flag, sizeof(flag), second);
        } else if ([field isKindOfClass:NSNumber.class]) {
            int64_t number = [field longLongValue];
            CC_SHA1(&number, sizeof(number), second);
        } else {
            return nil;
        }
        CC_SHA1(pair, sizeof(pair), value);
        for (size_t i = 0; i < sizeof(result); ++i) {
            result[i] ^= value[i];
        }
    }
    char text[2 * sizeof(result) + 1];
    for (size_t i = 0; i < sizeof(result); ++i) {
        snprintf(text + 2 * i, 3, "%02x", result[i]);
    }
    return @(text);
}

#pragma clang diagnostic pop

// aa patch feeds the composite archive to the asset extractor, including the destination fixup records.
extern void *AAAssetExtractorCreate(const char *path, uint64_t *offset, uint64_t flags);
extern ssize_t AAAssetExtractorWrite(void *extractor, const void *bytes, size_t length);
extern int AAAssetExtractorDestroy(void *extractor, uint64_t *offset);

static bool extract_stream(AAByteStream stream, const char *path) {
    uint64_t offset = 0;
    void *extractor = AAAssetExtractorCreate(path, &offset, 0);
    if (!extractor) {
        return false;
    }
    size_t capacity = 1 << 20;
    uint8_t *buffer = malloc(capacity);
    ssize_t count = -1;
    while (buffer && (count = AAByteStreamRead(stream, buffer, capacity)) > 0) {
        for (ssize_t i = 0; i < count;) {
            ssize_t written = AAAssetExtractorWrite(extractor, buffer + i, count - i);
            if (written <= 0) {
                free(buffer);
                AAAssetExtractorDestroy(extractor, NULL);
                return false;
            }
            i += written;
        }
    }
    free(buffer);
    return AAAssetExtractorDestroy(extractor, &offset) == 0 && count == 0;
}

asset_status asset_extract(NSDictionary *record, NSString *archive, NSString *destination) {
    NSData *expected = record[@"_Measurement-SHA256"];
    if (expected.length != CC_SHA256_DIGEST_LENGTH || ![record[@"AssetFormat"] isEqual:@"AppleArchive"]) {
        return ASSET_BAD_FORMAT;
    }
    NSData *bytes = [NSData dataWithContentsOfFile:archive options:NSDataReadingMappedAlways error:NULL];
    if (!bytes || bytes.length != [record[@"_DownloadSize"] unsignedLongLongValue] || bytes.length > UINT32_MAX ||
        ![sha256(bytes) isEqual:expected]) {
        return ASSET_CORRUPT;
    }
    NSData *key = base64(record[@"ArchiveDecryptionKey"]);
    NSData *identifier = base64(record[@"ArchiveID"]);
    if (!key.length || !identifier.length) {
        return ASSET_NO_KEY;
    }
    // AppleArchive belongs to the host and takes only host paths.
    char host[PATH_MAX];
    if (!swipterm_path_to_host(destination.fileSystemRepresentation, host, true)) {
        return ASSET_IO_ERROR;
    }
    AAByteStream file = AAFileStreamOpenWithFD(open(archive.fileSystemRepresentation, O_RDONLY | O_CLOEXEC), 1);
    if (!file) {
        return ASSET_IO_ERROR;
    }
    AEAContext context = AEAContextCreateWithEncryptedStream(file);
    AAByteStream stream = context && !AEAContextSetSymmetricKey(context, key.bytes, key.length)
                              ? AEADecryptionInputStreamOpen(file, context, 0, 2)
                              : NULL;
    asset_status status = ASSET_BAD_ARCHIVE;
    uint8_t identity[64];
    size_t length;
    if (stream && !AEAContextGetArchiveIdentifier(context, sizeof(identity), identity, &length) &&
        [identifier isEqual:[NSData dataWithBytes:identity length:length]]) {
        status = extract_stream(stream, host) ? ASSET_OK : ASSET_EXTRACT_FAILED;
    }
    if (stream && AAByteStreamClose(stream) && !status) {
        status = ASSET_BAD_ARCHIVE;
    }
    if (context) {
        AEAContextDestroy(context);
    }
    if (AAByteStreamClose(file) && !status) {
        status = ASSET_IO_ERROR;
    }
    return status;
}
