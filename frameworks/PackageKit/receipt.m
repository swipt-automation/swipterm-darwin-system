#import "PackageKit.h"

static NSString *const apple_receipts = @"Library/Apple/System/Library/Receipts";
static NSString *const system_receipts = @"private/var/db/receipts";
static NSString *const legacy_receipts = @"Library/Receipts";

@implementation PKReceipt {
    NSString *_bomPath;
    NSString *_plistPath;
    NSDictionary *_attributes;
}

+ (NSString *)storageDirectoryOnVolume:(NSString *)volume appleSoftware:(BOOL)appleSoftware {
    if (appleSoftware) {
        return [volume stringByAppendingPathComponent:apple_receipts];
    }
    NSString *directory = [volume stringByAppendingPathComponent:system_receipts];
    return [NSFileManager.defaultManager fileExistsAtPath:directory.stringByDeletingLastPathComponent]
               ? directory
               : [volume stringByAppendingPathComponent:legacy_receipts];
}

+ (NSArray<PKReceipt *> *)receiptsOnVolumeAtPath:(NSString *)volume {
    NSMutableArray *receipts = [NSMutableArray array];
    for (NSString *directory in @[
             @"System/Library/Receipts", apple_receipts, system_receipts, legacy_receipts, @"Library/Receipts/boms"
         ]) {
        NSString *path = [volume stringByAppendingPathComponent:directory];
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil]) {
            if ([name.pathExtension isEqualToString:@"bom"]) {
                [receipts addObject:[[self alloc] initWithBOMPath:[path stringByAppendingPathComponent:name]]];
            }
        }
    }
    return receipts;
}

+ (NSArray<PKReceipt *> *)receiptsOnVolumeAtPath:(NSString *)volume
                      matchingPackageIdentifiers:(NSArray<NSString *> *)identifiers {
    NSMutableArray<PKReceipt *> *receipts = [NSMutableArray array];
    for (PKReceipt *receipt in [self receiptsOnVolumeAtPath:volume]) {
        if ([identifiers containsObject:receipt.packageIdentifier]) {
            [receipts addObject:receipt];
        }
    }
    [receipts sortUsingComparator:^(PKReceipt *first, PKReceipt *second) {
        return [second.packageVersion ?: @"" compare:first.packageVersion ?: @"" options:NSNumericSearch];
    }];
    return receipts;
}

+ (NSArray<PKReceipt *> *)receiptsOnVolumeAtPath:(NSString *)volume matchingPackageIdentifier:(NSString *)identifier {
    return [self receiptsOnVolumeAtPath:volume matchingPackageIdentifiers:identifier ? @[ identifier ] : @[]];
}

+ (instancetype)receiptWithIdentifier:(NSString *)identifier volume:(NSString *)volume {
    return [self receiptsOnVolumeAtPath:volume matchingPackageIdentifier:identifier].firstObject;
}

- (instancetype)initWithBOMPath:(NSString *)path {
    if ((self = [super init])) {
        _bomPath = [path copy];
        NSString *plist = [path.stringByDeletingPathExtension stringByAppendingPathExtension:@"plist"];
        _attributes = [NSDictionary dictionaryWithContentsOfFile:plist];
        if (_attributes) {
            _plistPath = plist;
        }
    }
    return self;
}

- (NSString *)packageIdentifier {
    return _attributes[@"PackageIdentifier"] ?: _bomPath.lastPathComponent.stringByDeletingPathExtension;
}

- (NSString *)packageVersion {
    return _attributes[@"PackageVersion"];
}

- (NSArray<NSString *> *)packageGroups {
    return _attributes[@"PackageGroups"];
}

- (NSDate *)installDate {
    return _attributes[@"InstallDate"]
               ?: [NSFileManager.defaultManager attributesOfItemAtPath:_bomPath error:nil].fileModificationDate;
}

- (NSString *)installPrefixPath {
    return _attributes[@"InstallPrefixPath"];
}

- (NSString *)installProcessName {
    return _attributes[@"InstallProcessName"];
}

- (NSString *)installToken {
    return _attributes[@"InstallToken"];
}

- (NSArray<NSString *> *)receiptStoragePaths {
    return _plistPath ? @[ _plistPath, _bomPath ] : @[ _bomPath ];
}

- (NSData *)BOMData {
    return [NSData dataWithContentsOfFile:_bomPath];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ <id=%@, version=%@>", super.description, self.packageIdentifier,
                                      self.packageVersion];
}

@end
