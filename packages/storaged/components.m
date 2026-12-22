#import "storaged.h"
#import <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

NSData *component_digest(NSString *path, NSError **error) {
    NSInputStream *stream = [NSInputStream inputStreamWithFileAtPath:path];
    CC_SHA512_CTX context;
    CC_SHA384_Init(&context);
    [stream open];
    uint8_t buffer[65536];
    NSInteger n;
    while ((n = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        CC_SHA384_Update(&context, buffer, (CC_LONG)n);
    }
    if (n < 0) {
        *error = stream.streamError;
    }
    [stream close];
    if (n < 0) {
        return nil;
    }
    unsigned char digest[CC_SHA384_DIGEST_LENGTH];
    CC_SHA384_Final(digest, &context);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static bool matches_chip(NSDictionary *identity) {
    // The generic IMG4 coprocessor of Apple Silicon macOS, independent of the physical SoC.
    const unsigned int generic_chip = 0xff10, generic_product_class = 0xf1;
    NSString *chip = identity[@"Cryptex1,ChipID"];
    NSString *product = identity[@"Cryptex1,ProductClass"];
    if (![chip isKindOfClass:NSString.class] || ![product isKindOfClass:NSString.class]) {
        return false;
    }
    NSScanner *scanner = [NSScanner scannerWithString:chip];
    unsigned int value;
    if (![scanner scanHexInt:&value] || !scanner.isAtEnd || value != generic_chip) {
        return false;
    }
    scanner = [NSScanner scannerWithString:product];
    return [scanner scanHexInt:&value] && scanner.isAtEnd && value == generic_product_class &&
           [identity[@"Cryptex1,Type"] isEqual:@3];
}

NSDictionary *component_verify(NSString *data, NSError **error) {
    NSString *restore = [data stringByAppendingPathComponent:@"Restore"];
    NSString *path = [restore stringByAppendingPathComponent:@"BuildManifest.plist"];
    if (access(path.fileSystemRepresentation, R_OK)) {
        return failure(error, errno);
    }
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:path] error:error];
    if (!manifest) {
        return nil;
    }
    for (NSDictionary *identity in manifest[@"BuildIdentities"]) {
        NSDictionary *files = identity[@"Manifest"];
        NSString *dmg = files[@"Cryptex1,GenericDmg"][@"Info"][@"Path"];
        if (!dmg || !matches_chip(identity)) {
            continue;
        }
        NSString *variant = identity[@"Info"][@"Variant"];
        if (!variant.length || !valid_name(dmg)) {
            return failure(error, EINVAL);
        }
        for (NSDictionary *entry in files.allValues) {
            NSString *relative = entry[@"Info"][@"Path"];
            if (!relative.length || relative.isAbsolutePath || [relative.pathComponents containsObject:@".."]) {
                return failure(error, EINVAL);
            }
            NSString *file = [restore stringByAppendingPathComponent:relative];
            char resolved[PATH_MAX];
            if (!realpath(file.fileSystemRepresentation, resolved) || ![@(resolved) isEqual:file]) {
                return failure(error, EINVAL);
            }
            NSData *digest = component_digest(file, error);
            if (!digest) {
                return nil;
            }
            if (![digest isEqual:entry[@"Digest"]]) {
                return failure(error, EAUTH);
            }
        }
        NSString *infoFile = files[@"Cryptex1,CryptexInfoPlist"][@"Info"][@"Path"];
        if (!infoFile.length) {
            return failure(error, EINVAL);
        }
        infoFile = [restore stringByAppendingPathComponent:infoFile];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoFile];
        NSString *bundle = info[@"CFBundleIdentifier"];
        NSString *version = info[@"CFBundleVersion"];
        if (!valid_name(bundle) || !valid_name(version)) {
            return failure(error, EINVAL);
        }
        return @{
            @"image" : [@"Restore" stringByAppendingPathComponent:dmg],
            @"variant" : variant,
            @"bundle" : bundle,
            @"version" : version,
            @"digest" : files[@"Cryptex1,GenericDmg"][@"Digest"],
            @"installation" : NSUUID.UUID.UUIDString
        };
    }
    return failure(error, ESRCH);
}

id component_request(NSDictionary *request, uid_t uid, NSError **error) {
    NSString *data = request[@"directory"];
    if (![data isKindOfClass:NSString.class] || !data.isAbsolutePath) {
        return failure(error, EINVAL);
    }
    char resolved[PATH_MAX];
    if (!realpath(data.fileSystemRepresentation, resolved)) {
        return failure(error, errno);
    }
    data = @(resolved);
    NSString *asset = data.stringByDeletingLastPathComponent;
    NSString *type = asset.stringByDeletingLastPathComponent.lastPathComponent;
    if (![data.lastPathComponent isEqual:@"AssetData"] || ![asset.pathExtension isEqual:@"asset"] ||
        ![asset.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent isEqual:ASSET_ROOT]) {
        return failure(error, ENOENT);
    }
    NSString *identifier = asset.lastPathComponent.stringByDeletingPathExtension;
    NSString *receipt = [[ASSET_STATE stringByAppendingPathComponent:type] stringByAppendingPathComponent:identifier];
    NSDictionary *record = asset_record(receipt, asset, error);
    if (!record) {
        return nil;
    }
    NSDictionary *component = record[@"component"];
    if (![component[@"variant"] isEqual:request[@"variant"]]) {
        return failure(error, ESRCH);
    }
    NSString *source = [data stringByAppendingPathComponent:component[@"image"]];
    NSString *volume = [receipt stringByAppendingPathComponent:@"Volume"];
    NSString *op = request[@"operation"];
    if ([op isEqual:@"component.resolve"] || [op isEqual:@"component.authenticate"]) {
        return component[@"installation"];
    }
    if (![component[@"installation"] isEqual:request[@"installation"]]) {
        return failure(error, EAUTH);
    }
    if ([op isEqual:@"component.unmount"]) {
        NSDictionary *eject = @{
            @"operation" : @"eject",
            @"source" : source,
            @"unmount" : @YES,
            @"force" : @([request[@"force"] boolValue])
        };
        id result = image_request(eject, uid, error);
        return *error ? nil : result;
    }
    if (![op isEqual:@"component.mount"]) {
        return failure(error, ENOTSUP);
    }
    NSString *path = [NSString stringWithFormat:@"%@/%@-v%@.%@", CRYPTEX_MOUNTS, component[@"bundle"],
                                                component[@"version"], [NSUUID.UUID.UUIDString substringToIndex:6]];
    return image_mount(source, volume, path, uid, error);
}
