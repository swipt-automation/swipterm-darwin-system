#import "storaged.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <sys/xattr.h>

static NSString *partial_path(NSString *receipt) {
    return [receipt stringByAppendingPathExtension:@"partial"];
}

static int asset_space(NSDictionary *record, NSString *receipt, uint64_t *shortfall, NSError **error) {
    uint64_t download = [record[@"_DownloadSize"] unsignedLongLongValue];
    uint64_t unpacked = [record[@"_UnarchivedSize"] unsignedLongLongValue];
    struct stat file;
    if (!lstat(partial_path(receipt).fileSystemRepresentation, &file) && (uint64_t)file.st_size <= download) {
        download -= file.st_size;
    }
    return check_space(receipt.stringByDeletingLastPathComponent, download + unpacked, shortfall, error);
}

static const uid_t nsurlsessiond = 242;

static bool asset_metadata(NSString *directory, NSError **error) {
    NSArray *paths = [NSFileManager.defaultManager subpathsOfDirectoryAtPath:directory error:error];
    if (!paths) {
        return false;
    }
    for (NSString *path in [paths arrayByAddingObject:@""]) {
        NSString *file = path.length ? [directory stringByAppendingPathComponent:path] : directory;
        if (lchown(file.fileSystemRepresentation, nsurlsessiond, 0)) {
            failure(error, errno);
            return false;
        }
    }
    NSDate *now = [NSDate date];
    double modified = now.timeIntervalSinceReferenceDate;
    NSData *usage = [NSKeyedArchiver archivedDataWithRootObject:@(now.timeIntervalSince1970)
                                          requiringSecureCoding:YES
                                                          error:error];
    if (!usage) {
        return false;
    }
    // The two timestamps use different epochs. Component downloads have no originating GUI agent.
    const char quarantine[] = "0086;00000000;;";
    const char *path = directory.fileSystemRepresentation;
    if (setxattr(path, "com.apple.nsurlsessiond.szmodtime", &modified, sizeof(modified), 0, XATTR_NOFOLLOW) ||
        setxattr(path, "ClientUsage", usage.bytes, usage.length, 0, XATTR_NOFOLLOW) ||
        setxattr(path, "com.apple.quarantine", quarantine, sizeof(quarantine) - 1, 0, XATTR_NOFOLLOW)) {
        failure(error, errno);
        return false;
    }
    return true;
}

static int check_directory(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY);
    if (fd < 0) {
        return errno;
    }
    close(fd);
    return 0;
}

static NSDictionary *receipt_attributes(NSString *receipt) {
    NSString *path = [receipt stringByAppendingPathComponent:@"Record.plist"];
    NSDictionary *attributes = [NSDictionary dictionaryWithContentsOfFile:path][@"attributes"];
    if (![attributes isKindOfClass:NSDictionary.class] || !valid_name(attributes[@"AssetType"])) {
        return nil;
    }
    NSString *type = [attributes[@"AssetType"] stringByReplacingOccurrencesOfString:@"." withString:@"_"];
    return [type isEqual:receipt.stringByDeletingLastPathComponent.lastPathComponent] &&
                   [asset_identifier(attributes) isEqual:receipt.lastPathComponent]
               ? attributes
               : nil;
}

static NSDictionary *installed_attributes(NSString *receipt, NSString *asset) {
    return check_directory([asset stringByAppendingPathComponent:@"AssetData"]) ? nil : receipt_attributes(receipt);
}

static NSString *asset_path(NSString *directory, NSString *identifier) {
    return [directory stringByAppendingPathComponent:[identifier stringByAppendingPathExtension:@"asset"]];
}

bool assets_start(NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    // What an earlier instance left behind.
    if (!remove_if_present(ASSET_STAGING, error)) {
        return false;
    }
    for (NSString *type in [manager contentsOfDirectoryAtPath:ASSET_STATE error:NULL]) {
        NSString *state = [ASSET_STATE stringByAppendingPathComponent:type];
        NSString *directory = [ASSET_ROOT stringByAppendingPathComponent:type];
        for (NSString *identifier in [manager contentsOfDirectoryAtPath:state error:NULL]) {
            NSString *receipt = [state stringByAppendingPathComponent:identifier];
            if (!receipt_attributes(receipt)) {
                continue;
            }
            bool installed = installed_attributes(receipt, asset_path(directory, identifier)) != nil;
            // Earlier versions kept the content of the disk image of a component in the receipt.
            NSString *stale = installed ? [receipt stringByAppendingPathComponent:@"Volume"] : receipt;
            if (!remove_if_present(stale, error)) {
                return false;
            }
        }
    }
    return true;
}

static asset_status extract_asset(NSDictionary *record, NSString *archive, NSString *staging, NSError **error) {
    if (![NSFileManager.defaultManager createDirectoryAtPath:staging
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:error]) {
        return ASSET_IO_ERROR;
    }
    asset_status status = asset_extract(record, archive, staging, error);
    if (status) {
        return status;
    }
    NSString *plist = [staging stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
    if (![info[@"CFBundleIdentifier"] isEqual:record[@"AssetType"]] ||
        check_directory([staging stringByAppendingPathComponent:@"AssetData"])) {
        return ASSET_BAD_FORMAT;
    }
    return asset_metadata(staging, error) ? ASSET_OK : ASSET_IO_ERROR;
}

static asset_status install_asset(NSDictionary *record, NSString *directory, NSString *state, uid_t uid,
                                  NSDictionary *options, bool (^progress)(uint64_t), NSError **error) {
    NSString *identifier = asset_identifier(record);
    NSString *target = asset_path(directory, identifier);
    NSString *receipt = [state stringByAppendingPathComponent:identifier];
    NSString *partial = partial_path(receipt);
    if (installed_attributes(receipt, target)) {
        return remove_if_present(partial, error) ? ASSET_OK : ASSET_IO_ERROR;
    }
    int space = asset_space(record, receipt, NULL, error);
    if (space) {
        return space == ENOSPC ? ASSET_NO_SPACE : ASSET_IO_ERROR;
    }
    asset_status status = asset_transfer(record, partial, options, progress, error);
    if (status) {
        if (status == ASSET_CORRUPT) {
            remove_if_present(partial, NULL);
        }
        return status;
    }
    NSString *staging = [ASSET_STAGING
        stringByAppendingPathComponent:[directory.lastPathComponent stringByAppendingPathExtension:identifier]];
    if (!remove_if_present(staging, error) || !components_purge(target, uid, error) ||
        !remove_if_present(target, error) || !remove_if_present(receipt, error)) {
        return ASSET_IO_ERROR;
    }
    status = extract_asset(record, partial, staging, error);
    if (!status) {
        NSURL *file = [NSURL fileURLWithPath:[receipt stringByAppendingPathComponent:@"Record.plist"]];
        if (![NSFileManager.defaultManager createDirectoryAtPath:receipt
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:error] ||
            ![@{@"attributes" : record} writeToURL:file error:error]) {
            status = ASSET_IO_ERROR;
        } else if (rename(staging.fileSystemRepresentation, target.fileSystemRepresentation)) {
            failure(error, errno);
            status = ASSET_PUBLISH_FAILED;
        }
    }
    if (status) {
        remove_if_present(staging, NULL);
        remove_if_present(receipt, NULL);
    }
    if (status != ASSET_IO_ERROR) {
        remove_if_present(partial, NULL);
    }
    return status;
}

static asset_status purge_asset(NSString *directory, NSString *receipt, uid_t uid, NSError **error) {
    NSString *asset = asset_path(directory, receipt.lastPathComponent);
    NSString *partial = partial_path(receipt);
    NSFileManager *manager = NSFileManager.defaultManager;
    if (![manager fileExistsAtPath:asset] && ![manager fileExistsAtPath:partial]) {
        return ASSET_ABSENT;
    }
    if (!components_purge(asset, uid, error) || !remove_if_present(asset, error) ||
        !remove_if_present(partial, error) || !remove_if_present(receipt, error)) {
        return ASSET_IO_ERROR;
    }
    return ASSET_OK;
}

static NSDictionary *catalog_entries(NSString *catalog, NSError **error) {
    NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    if (![NSFileManager.defaultManager fileExistsAtPath:catalog]) {
        return entries;
    }
    NSDictionary *content = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:catalog] error:error];
    if (!content) {
        return nil;
    }
    for (NSDictionary *item in content[@"Assets"]) {
        entries[asset_identifier(item)] = item;
    }
    return entries;
}

static NSDictionary *query_assets(NSString *directory, NSString *state, NSDictionary *entries, bool installed,
                                  NSError **error) {
    NSMutableDictionary *results = [NSMutableDictionary dictionary];
    NSFileManager *manager = NSFileManager.defaultManager;
    NSArray *files = @[];
    if ([manager fileExistsAtPath:directory]) {
        files = [manager contentsOfDirectoryAtPath:directory error:error];
        if (!files) {
            return nil;
        }
    }
    for (NSString *file in files) {
        if (![file.pathExtension isEqual:@"asset"]) {
            continue;
        }
        NSString *identifier = file.stringByDeletingPathExtension;
        NSDictionary *attributes = installed_attributes([state stringByAppendingPathComponent:identifier],
                                                        [directory stringByAppendingPathComponent:file]);
        if (attributes) {
            results[identifier] = @{@"attributes" : attributes, @"state" : entries[identifier] ? @2 : @3};
        } else {
            NSLog(@"invalid asset %@ excluded from installed results", identifier);
        }
    }
    for (NSString *identifier in installed ? @{} : entries) {
        if (!results[identifier]) {
            results[identifier] = @{@"attributes" : entries[identifier], @"state" : @1};
        }
    }
    return results;
}

static int lock_directory(NSString *directory) {
    return open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW_ANY);
}

id asset_request(NSDictionary *request, uid_t uid, bool (^progress)(uint64_t), NSError **error) {
    NSString *type = request[@"type"];
    if (!valid_name(type)) {
        return failure(error, EINVAL);
    }
    NSString *name = [type stringByReplacingOccurrencesOfString:@"." withString:@"_"];
    NSString *directory = [ASSET_ROOT stringByAppendingPathComponent:name];
    NSString *state = [ASSET_STATE stringByAppendingPathComponent:name];
    NSString *catalog = [directory stringByAppendingPathComponent:[name stringByAppendingString:@".xml"]];
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *op = request[@"operation"];
    NSString *identifier = request[@"id"];
    if ([op isEqual:@"asset.cancel"] || [op isEqual:@"asset.purge"]) {
        if (!valid_name(identifier)) {
            return failure(error, EINVAL);
        }
        NSString *receipt = [state stringByAppendingPathComponent:identifier];
        bool cancelled = transfer_cancel(partial_path(receipt));
        if ([op isEqual:@"asset.cancel"]) {
            return @(cancelled ? ASSET_OK : ASSET_ABSENT);
        }
        int lock = lock_directory(directory);
        if (lock < 0) {
            if (errno == ENOENT) {
                return @(ASSET_ABSENT);
            }
            failure(error, errno);
            return @(ASSET_IO_ERROR);
        }
        asset_status status = purge_asset(directory, receipt, uid, error);
        close(lock);
        return @(status);
    }
    if ([op isEqual:@"asset.catalog"]) {
        if (![manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:error] ||
            ![manager createDirectoryAtPath:state withIntermediateDirectories:YES attributes:nil error:error]) {
            return @(ASSET_IO_ERROR);
        }
        return @(catalog_fetch(type, request, catalog, error));
    }
    if ([op isEqual:@"asset.download"] && ![manager fileExistsAtPath:catalog]) {
        return failure(error, ENOENT);
    }
    NSDictionary *entries = catalog_entries(catalog, error);
    if (!entries) {
        return nil;
    }
    if ([op isEqual:@"asset.query"]) {
        return query_assets(directory, state, entries, [request[@"installed"] boolValue], error);
    }
    NSDictionary *entry = entries[identifier];
    if ([op isEqual:@"asset.space"]) {
        if (!entry) {
            return failure(error, ENOENT);
        }
        uint64_t shortfall = 0;
        int code = asset_space(entry, [state stringByAppendingPathComponent:identifier], &shortfall, NULL);
        return code && code != ENOSPC ? failure(error, code) : @(shortfall);
    }
    if ([op isEqual:@"asset.download"]) {
        if (!entry) {
            return @(ASSET_NOT_IN_CATALOG);
        }
        int lock = lock_directory(directory);
        if (lock < 0) {
            return @(ASSET_IO_ERROR);
        }
        asset_status status = ASSET_IO_ERROR;
        if ([manager createDirectoryAtPath:state withIntermediateDirectories:YES attributes:nil error:error]) {
            status = install_asset(entry, directory, state, uid, request[@"options"], progress, error);
        }
        close(lock);
        return @(status);
    }
    return failure(error, ENOTSUP);
}
