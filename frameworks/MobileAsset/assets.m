#import "storage.h"
#include <sys/mount.h>

@interface NSObject (MobileAsset)
- (id)initWithAssetId:(NSString *)identifier forAssetType:(NSString *)type attributes:(NSDictionary *)attributes;
- (NSString *)assetType;
- (NSString *)assetId;
- (NSDictionary *)additionalServerParams;
- (NSString *)sourceDirectory;
- (NSDictionary *)encodeAsPlist;
- (BOOL)disableUI;
- (void)setTotalWritten:(int64_t)written;
- (void)setTotalExpected:(int64_t)expected;
- (void)setExpectedTimeRemaining:(double)remaining;
- (instancetype)initWithAttributes:(NSDictionary *)attributes;
- (void)logAsset;
@end

typedef void (^Completion)(NSInteger, NSError *);

static void complete(Completion callback, NSString *operation, NSInteger result, NSError *underlying) {
    NSError *error = nil;
    if (result) {
        error = [NSError errorWithDomain:[@"com.apple.MobileAssetError." stringByAppendingString:operation]
                                    code:result
                                userInfo:underlying ? @{NSUnderlyingErrorKey : underlying} : nil];
    }
    callback(result, error);
}

static NSError *download_options(NSObject *options, NSMutableDictionary *request, BOOL catalog) {
    Class type = objc_lookUpClass("MADownloadOptions");
    NSObject *defaults = [type new];
    if (!options) {
        options = defaults;
    }
    if (![options isKindOfClass:type]) {
        return [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
    }
    NSDictionary *server = [options additionalServerParams];
    NSMutableDictionary *values = [[options encodeAsPlist] mutableCopy];
    NSMutableDictionary *standard = [[defaults encodeAsPlist] mutableCopy];
    if (!values || !standard) {
        return [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
    }
    if (catalog && [server[@"RequestedBuild"] isKindOfClass:NSString.class]) {
        request[@"build"] = server[@"RequestedBuild"];
    }
    if (server.count != (request[@"build"] ? 1u : 0u) || [options sourceDirectory] ||
        [options disableUI] != [defaults disableUI]) {
        return [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
    }
    [values removeObjectForKey:@"AdditionalServerParams"];
    NSMutableDictionary *network = [NSMutableDictionary dictionary];
    for (NSString *key in @[
             @"allowsCellularAccess", @"allowsExpensive", @"allowsConstrained", @"timeoutIntervalForResource",
             @"discretionary"
         ]) {
        network[key] = values[key];
        [values removeObjectForKey:key];
        [standard removeObjectForKey:key];
    }
    if (![values isEqual:standard]) {
        return [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
    }
    if ([network[@"timeoutIntervalForResource"] longLongValue] < -1) {
        return [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
    }
    request[@"network"] = network;
    return nil;
}

static NSDictionary *query(NSString *type, BOOL installed, NSError **error) {
    return storage_request(@{@"operation" : @"asset.query", @"type" : type, @"installed" : @(installed)}, nil, error);
}

@interface SwiptermAsset : NSObject
@property(copy) NSString *assetId;
@property(copy) NSDictionary *attributes;
@property NSInteger state;
@property(copy) void (^progress)(id);
@end

@implementation SwiptermAsset

+ (void)startCatalogDownload:(NSString *)type options:(id)options completionWithError:(Completion)callback {
    NSMutableDictionary *request = [@{@"operation" : @"asset.catalog", @"type" : type} mutableCopy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = download_options(options, request, YES);
        if (error) {
            complete(callback, @"Download", 22, error);
            return;
        }
        NSNumber *result = storage_request(request, nil, &error);
        complete(callback, @"Download", result ? result.integerValue : 1, error);
    });
}

- (instancetype)initWithIdentifier:(NSString *)identifier record:(NSDictionary *)record {
    if ((self = [super init])) {
        _assetId = [identifier copy];
        _attributes = record[@"attributes"];
        _state = [record[@"state"] integerValue];
    }
    return self;
}

+ (instancetype)loadSync:(id)absolute withPurpose:(NSString *)purpose error:(NSError **)error {
    if (purpose.length) {
        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
        }
        return nil;
    }
    NSString *identifier = [absolute assetId];
    NSDictionary *record = query([absolute assetType], NO, error)[identifier];
    if (!record) {
        if (error && !*error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOENT userInfo:nil];
        }
        return nil;
    }
    return [[self alloc] initWithIdentifier:identifier record:record];
}

- (NSString *)assetType {
    return _attributes[@"AssetType"];
}

- (id)absoluteAssetId {
    return [[objc_lookUpClass("MAAbsoluteAssetId") alloc] initWithAssetId:_assetId
                                                             forAssetType:self.assetType
                                                               attributes:_attributes];
}

- (void)logAsset {
    NSDictionary *properties = @{@"AssetType" : self.assetType, @"AssetState" : @(_state), @"AssetId" : _assetId};
    id asset = [[objc_lookUpClass("MAAsset") alloc]
        initWithAttributes:@{@"AssetProperties" : _attributes, @"AssetAddedProperties" : properties}];
    [asset logAsset];
}

- (NSURL *)getLocalUrl {
    NSString *type = [self.assetType stringByReplacingOccurrencesOfString:@"." withString:@"_"];
    NSString *path = [NSString stringWithFormat:@"/System/Library/AssetsV2/%@/%@.asset/AssetData", type, _assetId];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

- (BOOL)refreshState {
    NSDictionary *record = query(self.assetType, NO, NULL)[_assetId];
    if (!record) {
        return NO;
    }
    self.state = [record[@"state"] integerValue];
    return YES;
}

- (BOOL)spaceCheck:(int64_t *)required {
    NSNumber *shortfall =
        storage_request(@{@"operation" : @"asset.space", @"type" : self.assetType, @"id" : self.assetId}, nil, NULL);
    if (!shortfall) {
        return NO;
    }
    if (required) {
        *required = shortfall.longLongValue;
    }
    return !shortfall.unsignedLongLongValue;
}

- (void)attachProgressCallBack:(void (^)(id))progress {
    self.progress = progress;
}

- (void)cancelDownload:(void (^)(NSInteger))callback {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSNumber *result = storage_request(
            @{@"operation" : @"asset.cancel", @"type" : self.assetType, @"id" : self.assetId}, nil, NULL);
        callback(result ? result.integerValue : 1);
    });
}

- (void)purgeWithError:(Completion)callback {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSNumber *result = storage_request(
            @{@"operation" : @"asset.purge", @"type" : self.assetType, @"id" : self.assetId}, nil, &error);
        if (result && !result.integerValue) {
            self.state = 1;
        }
        complete(callback, @"Purge", result ? result.integerValue : 1, error);
    });
}

- (void)startDownload:(id)options completionWithError:(Completion)callback {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary *request =
            [@{@"operation" : @"asset.download", @"type" : self.assetType, @"id" : self.assetId} mutableCopy];
        NSError *error = download_options(options, request, NO);
        if (error) {
            complete(callback, @"Download", 22, error);
            return;
        }
        NSTimeInterval start = NSDate.timeIntervalSinceReferenceDate;
        NSNumber *result = storage_request(
            request,
            ^(uint64_t written) {
                if (!self.progress) {
                    return;
                }
                id notification = [objc_lookUpClass("MAProgressNotification") new];
                uint64_t expected = [self.attributes[@"_DownloadSize"] unsignedLongLongValue];
                [notification setTotalExpected:expected];
                [notification setTotalWritten:written];
                [notification setExpectedTimeRemaining:(NSDate.timeIntervalSinceReferenceDate - start) *
                                                       (expected - written) / written];
                self.progress(notification);
            },
            &error);
        if (result && !result.integerValue) {
            [self refreshState];
        }
        complete(callback, @"Download", result ? result.integerValue : 1, error);
    });
}

@end

@interface SwiptermAssetQuery : NSObject
@property(copy) NSString *assetType;
@property(copy) NSArray *results;
@property(strong) NSMutableDictionary *filters;
@property NSInteger returnTypes;
@end

@implementation SwiptermAssetQuery

- (instancetype)initWithType:(NSString *)type {
    if ((self = [super init])) {
        _assetType = [type copy];
        _filters = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)returnTypes:(NSInteger)types {
    self.returnTypes = types;
}

- (NSInteger)addKeyValuePair:(NSString *)key with:(id)value {
    _filters[key] = value;
    return 0;
}

- (NSInteger)addKeyValueNull:(NSString *)key {
    _filters[key] = NSNull.null;
    return 0;
}

- (NSInteger)queryMetaDataSync {
    NSDictionary *records = query(self.assetType, _returnTypes == 1, NULL);
    if (!records) {
        return 3;
    }
    NSMutableArray *assets = [NSMutableArray array];
    for (NSString *identifier in records) {
        NSDictionary *record = records[identifier];
        BOOL matches = YES;
        for (NSString *key in _filters) {
            if (![(record[@"attributes"][key] ?: NSNull.null) isEqual:_filters[key]]) {
                matches = NO;
                break;
            }
        }
        if (matches) {
            [assets addObject:[[SwiptermAsset alloc] initWithIdentifier:identifier record:record]];
        }
    }
    self.results = assets;
    return 0;
}

- (void)queryMetaDataWithError:(Completion)callback {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                   ^{ complete(callback, @"Query", [self queryMetaDataSync], nil); });
}

@end
