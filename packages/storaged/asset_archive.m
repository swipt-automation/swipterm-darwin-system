#import "storaged.h"
#import "swipterm.h"
#import <AppleArchive/AppleArchive.h>
#import <AppleArchive/AppleEncryptedArchive.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include <crt_externs.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern CFArrayRef SecTrustGetAppleAnchors(void);

typedef struct CCDigestCtx *CCDigestRef;
extern CCDigestRef CCDigestCreate(uint32_t algorithm);
extern int CCDigestUpdate(CCDigestRef digest, const void *data, size_t length);
extern int CCDigestFinal(CCDigestRef digest, uint8_t *output);
extern size_t CCDigestGetOutputSizeFromRef(CCDigestRef digest);
extern void CCDigestDestroy(CCDigestRef digest);

NSData *file_digest(NSString *path, digest_algorithm algorithm, NSError **error) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return failure(error, errno);
    }
    CCDigestRef digest = CCDigestCreate(algorithm);
    NSMutableData *buffer = [NSMutableData dataWithLength:1 << 20];
    ssize_t count;
    while ((count = read(fd, buffer.mutableBytes, buffer.length)) > 0) {
        CCDigestUpdate(digest, buffer.bytes, count);
    }
    int code = count < 0 ? errno : 0;
    close(fd);
    NSMutableData *result = [NSMutableData dataWithLength:CCDigestGetOutputSizeFromRef(digest)];
    CCDigestFinal(digest, result.mutableBytes);
    CCDigestDestroy(digest);
    return code ? failure(error, code) : result;
}

NSData *data_digest(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

NSString *hex_string(NSData *data) {
    NSMutableString *text = [NSMutableString string];
    const uint8_t *bytes = data.bytes;
    for (size_t i = 0; i < data.length; ++i) {
        [text appendFormat:@"%02x", bytes[i]];
    }
    return text;
}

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
    bool valid =
        !SecTrustSetAnchorCertificates(trust, SecTrustGetAppleAnchors()) && SecTrustEvaluateWithError(trust, NULL);
    NSArray *path = valid ? CFBridgingRelease(SecTrustCopyCertificateChain(trust)) : nil;
    CFRelease(trust);
    if (!path.count) {
        return false;
    }
    NSData *root = CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)path.lastObject));
    // Apple Root CA - G3 and the production Pallas signing identity.
    if (![data_digest(root) isEqual:base64(@"YzQ6v7iaagPrtX6bP1+nvnxPXHVvMBezqMSIw2U+kXk=")]) {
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

NSDictionary *asset_catalog(NSData *data, NSString *type, NSString *server) {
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
        NSLog(@"no catalog of %@: %@", type, catalog);
        return nil;
    }
    NSArray *binary = [catalog[@"Transformations"] allKeysForObject:@"data"];
    for (NSMutableDictionary *asset in catalog[@"Assets"]) {
        if (![asset[@"AssetType"] isEqual:type]) {
            return nil;
        }
        for (NSString *field in binary) {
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
        @"DownloadedFromLive" : server
    };
}

// The names of asset directories are the SHA-1 digests of MAGetAssetIdFromDict.
static NSData *name_digest(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
#pragma clang diagnostic pop
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSData *combine(NSData *left, NSData *right) {
    NSMutableData *result = [left mutableCopy];
    uint8_t *bytes = result.mutableBytes;
    for (size_t i = 0; i < right.length; ++i) {
        bytes[i] ^= ((const uint8_t *)right.bytes)[i];
    }
    return result;
}

static NSData *value_digest(id value) {
    if ([value isKindOfClass:NSString.class]) {
        return name_digest([NSData dataWithBytes:[value UTF8String]
                                          length:[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 1]);
    }
    if ([value isKindOfClass:NSData.class]) {
        return name_digest(value);
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSData *result = value_digest(@"array");
        for (id item in value) {
            result = combine(result, value_digest(item));
        }
        return result;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSData *result = value_digest(@"dictionary");
        for (NSString *key in value) {
            NSMutableData *pair = [value_digest(key) mutableCopy];
            [pair appendData:value_digest([value objectForKey:key])];
            result = combine(result, name_digest(pair));
        }
        return result;
    }
    if (value == (__bridge id)kCFBooleanTrue || value == (__bridge id)kCFBooleanFalse) {
        bool flag = [value boolValue];
        return name_digest([NSData dataWithBytes:&flag length:sizeof(flag)]);
    }
    if ([value isKindOfClass:NSNumber.class]) {
        int64_t number = [value longLongValue];
        return name_digest([NSData dataWithBytes:&number length:number >= -1 && number <= 12 ? 4 : 8]);
    }
    return value_digest(@"NULL");
}

NSString *asset_identifier(NSDictionary *attributes) {
    NSMutableDictionary *hashed = [NSMutableDictionary dictionary];
    for (NSString *key in attributes) {
        if (![key hasPrefix:@"_"] || [key isEqual:@"_ContentVersion"] || [key isEqual:@"_CompatibilityVersion"] ||
            [key isEqual:@"_MasteredVersion"]) {
            hashed[key] = attributes[key];
        }
    }
    return hex_string(combine(value_digest(attributes[@"AssetType"]), value_digest(hashed)));
}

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

static asset_status unzip(NSString *archive, NSString *destination) {
    char *argv[] = {"/usr/bin/ditto",
                    "-x",
                    "-k",
                    (char *)archive.fileSystemRepresentation,
                    (char *)destination.fileSystemRepresentation,
                    NULL};
    pid_t child;
    int status;
    if (posix_spawn(&child, argv[0], NULL, NULL, argv, *_NSGetEnviron())) {
        return ASSET_IO_ERROR;
    }
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) {
            return ASSET_IO_ERROR;
        }
    }
    return status ? ASSET_EXTRACT_FAILED : ASSET_OK;
}

asset_status asset_extract(NSDictionary *record, NSString *archive, NSString *destination, NSError **error) {
    NSData *expected = record[@"_Measurement-SHA256"];
    NSData *actual = file_digest(archive, expected ? DIGEST_SHA256 : DIGEST_SHA1, error);
    if (!actual) {
        return ASSET_IO_ERROR;
    }
    if (![actual isEqual:expected ?: record[@"_Measurement"]]) {
        return ASSET_CORRUPT;
    }
    if (![record[@"AssetFormat"] isKindOfClass:NSString.class] || ![record[@"AssetFormat"] hasPrefix:@"Apple"]) {
        return unzip(archive, destination);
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
    NSData *key = base64(record[@"ArchiveDecryptionKey"]);
    NSData *identifier = base64(record[@"ArchiveID"]);
    AEAContext context = key ? AEAContextCreateWithEncryptedStream(file) : NULL;
    AAByteStream stream = file;
    asset_status status = ASSET_OK;
    if (key) {
        uint8_t identity[64];
        size_t length;
        stream = context && !AEAContextSetSymmetricKey(context, key.bytes, key.length)
                     ? AEADecryptionInputStreamOpen(file, context, 0, 2)
                     : NULL;
        if (!stream || AEAContextGetArchiveIdentifier(context, sizeof(identity), identity, &length) ||
            ![identifier isEqual:[NSData dataWithBytes:identity length:length]]) {
            status = ASSET_BAD_ARCHIVE;
        }
    }
    if (!status && !extract_stream(stream, host)) {
        status = ASSET_EXTRACT_FAILED;
    }
    if (stream && stream != file && AAByteStreamClose(stream) && !status) {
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
