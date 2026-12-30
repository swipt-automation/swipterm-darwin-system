#import "storage.h"
#include <sys/mount.h>

@interface NSObject (MobileAsset)
- (id)initWithAssetId:(NSString *)identifier forAssetType:(NSString *)type attributes:(NSDictionary *)attributes;
- (NSString *)assetType;
- (NSString *)assetId;
- (NSDictionary *)encodeAsPlist;
- (void)setTotalWritten:(int64_t)written;
- (void)setTotalExpected:(int64_t)expected;
- (void)setExpectedTimeRemaining:(double)remaining;
- (instancetype)initWithAttributes:(NSDictionary *)attributes;
- (void)logAsset;
@end

typedef void (^Completion)(NSInteger, NSError *);

// Of MAOperationResult and MADownloadResult.
enum { OPERATION_FAILED = 2, OPERATION_INVALID = 5, DOWNLOAD_NO_STANDARD_URL = 25 };

static void complete(Completion callback, NSString *operation, NSInteger result, NSError *underlying) {
    if (!callback) {
        return;
    }
    NSError *error = nil;
    if (result) {
        error = [NSError errorWithDomain:[@"com.apple.MobileAssetError." stringByAppendingString:operation]
                                    code:result
                                userInfo:underlying ? @{NSUnderlyingErrorKey : underlying} : nil];
    }
    callback(result, error);
}

static NSDictionary *encoded_options(NSObject *options) {
    return [options ?: [objc_lookUpClass("MADownloadOptions") new] encodeAsPlist] ?: @{};
}

// Where this process gets the catalog of a type from, by type. A type without its own values has those of "".
static NSMutableDictionary<NSString *, NSMutableDictionary *> *servers(void) {
    static NSMutableDictionary *servers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ servers = [NSMutableDictionary dictionary]; });
    return servers;
}

static id server_value(NSString *type, NSString *key) {
    NSMutableDictionary *all = servers();
    @synchronized(all) {
        return all[type ?: @""][key] ?: all[@""][key];
    }
}

static NSInteger set_server_value(NSString *type, NSString *key, id value) {
    NSMutableDictionary *all = servers();
    @synchronized(all) {
        NSMutableDictionary *values = all[type ?: @""] ?: [NSMutableDictionary dictionary];
        values[key] = value;
        all[type ?: @""] = values;
    }
    return 0;
}

SWIPTERM_EXPORT NSInteger MASetPallasEnabled(NSString *type, BOOL enabled) {
    return set_server_value(type, @"enabled", @(enabled));
}

static BOOL pallas_enabled(NSString *type) {
    return [server_value(type, @"enabled") ?: @YES boolValue];
}

SWIPTERM_EXPORT NSInteger MAGetPallasEnabled(NSString *type, BOOL *enabled) {
    if (enabled) {
        *enabled = pallas_enabled(type);
    }
    return 0;
}

// Without Pallas, macOS gets catalogs as files from such a server. storaged gets them from Pallas only.
SWIPTERM_EXPORT NSInteger MASetServerUrlOverride(NSString *type, NSString *server) {
    (void)type;
    return server ? OPERATION_FAILED : 0;
}

SWIPTERM_EXPORT NSInteger MASetPallasAudienceForType(NSString *audience, NSString *type) {
    return set_server_value(type, @"audience", audience);
}

SWIPTERM_EXPORT NSInteger MASetPallasAudience(NSString *audience) {
    return set_server_value(nil, @"audience", audience);
}

SWIPTERM_EXPORT NSString *MAGetPallasAudience(NSString *type) {
    return server_value(type, @"audience");
}

SWIPTERM_EXPORT NSInteger MASetPallasUrlForType(NSURL *url, NSString *type) {
    if (url && ![url isKindOfClass:NSURL.class]) {
        return OPERATION_INVALID;
    }
    return set_server_value(type, @"server", url.absoluteString);
}

SWIPTERM_EXPORT NSInteger MASetPallasUrl(NSURL *url) {
    return MASetPallasUrlForType(url, nil);
}

SWIPTERM_EXPORT NSURL *MAGetPallasUrlForType(NSString *type) {
    NSString *server = server_value(type, @"server");
    return server ? [NSURL URLWithString:server] : nil;
}

SWIPTERM_EXPORT NSURL *MAGetPallasUrl(void) {
    return MAGetPallasUrlForType(nil);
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
    if (!pallas_enabled(type)) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                       ^{ complete(callback, @"Download", DOWNLOAD_NO_STANDARD_URL, nil); });
        return;
    }
    NSMutableDictionary *request =
        [@{@"operation" : @"asset.catalog", @"type" : type, @"options" : encoded_options(options)} mutableCopy];
    request[@"audience"] = server_value(type, @"audience");
    request[@"server"] = server_value(type, @"server");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSNumber *result = storage_request(request, nil, &error);
        complete(callback, @"Download", result ? result.integerValue : 1, error);
    });
}

+ (void)startCatalogDownload:(NSString *)type options:(id)options then:(void (^)(NSInteger))callback {
    [self startCatalogDownload:type
                       options:options
           completionWithError:^(NSInteger result, NSError *error) {
               (void)error;
               callback(result);
           }];
}

+ (void)startCatalogDownload:(NSString *)type then:(void (^)(NSInteger))callback {
    [self startCatalogDownload:type options:nil then:callback];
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
    NSDictionary *properties =
        @{@"AssetType" : self.assetType ?: @"", @"AssetState" : @(_state), @"AssetId" : _assetId ?: @""};
    id asset = [[objc_lookUpClass("MAAsset") alloc]
        initWithAttributes:@{@"AssetProperties" : _attributes ?: @{}, @"AssetAddedProperties" : properties}];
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
        if (callback) {
            callback(result ? result.integerValue : 1);
        }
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

- (void)purge:(void (^)(NSInteger))callback {
    [self purgeWithError:^(NSInteger result, NSError *error) {
        (void)error;
        callback(result);
    }];
}

- (void)startDownload:(id)options then:(void (^)(NSInteger))callback {
    [self startDownload:options
        completionWithError:^(NSInteger result, NSError *error) {
            (void)error;
            callback(result);
        }];
}

- (void)startDownload:(id)options completionWithError:(Completion)callback {
    NSDictionary *request = @{
        @"operation" : @"asset.download",
        @"type" : self.assetType,
        @"id" : self.assetId,
        @"options" : encoded_options(options)
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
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
                double remaining = written > 0 && expected > written
                                       ? (NSDate.timeIntervalSinceReferenceDate - start) * (double)(expected - written) /
                                             (double)written
                                       : 0;
                [notification setExpectedTimeRemaining:remaining];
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
@property(strong) NSMutableDictionary<NSString *, NSArray *> *filters;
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
    _filters[key] = @[ value ];
    return 0;
}

- (NSInteger)addKeyValueArray:(NSString *)key with:(NSArray *)values {
    _filters[key] = values;
    return 0;
}

- (NSInteger)addKeyValueNull:(NSString *)key {
    _filters[key] = @[ NSNull.null ];
    return 0;
}

- (NSInteger)queryMetaDataSync {
    return [self queryWithError:NULL];
}

- (NSInteger)queryWithError:(NSError **)error {
    NSDictionary *records = query(self.assetType, _returnTypes == 1, error);
    if (!records) {
        return 3;
    }
    NSMutableArray *assets = [NSMutableArray array];
    for (NSString *identifier in records) {
        NSDictionary *record = records[identifier];
        BOOL matches = YES;
        for (NSString *key in _filters) {
            if (![_filters[key] containsObject:record[@"attributes"][key] ?: NSNull.null]) {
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

- (void)queryMetaData:(void (^)(NSInteger))callback {
    [self queryMetaDataWithError:^(NSInteger result, NSError *error) {
        (void)error;
        callback(result);
    }];
}

- (void)queryMetaDataWithError:(Completion)callback {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                   ^{
                       NSError *error = nil;
                       NSInteger result = [self queryWithError:&error];
                       complete(callback, @"Query", result, error);
                   });
}

@end
