#import "PackageKit.h"

extern CFBundleRef _CFBundleCreateUnique(CFAllocatorRef allocator, CFURLRef url);
extern CFURLRef _CFBundleCopyInfoPlistURL(CFBundleRef bundle);

static NSString *const short_version_key = @"CFBundleShortVersionString";
static NSString *const bundle_version_key = @"CFBundleVersion";
static NSString *const source_version_key = @"SourceVersion";
static NSString *const build_version_key = @"BuildVersion";

static NSString *normalize_version(NSString *version) {
    if (!version.length) {
        return nil;
    }
    NSArray<NSString *> *numbers =
        [[version componentsSeparatedByString:@" "].firstObject componentsSeparatedByString:@"."];
    int parts[3] = {0};
    for (NSUInteger index = 0; index < MIN(numbers.count, 3); ++index) {
        parts[index] = numbers[index].intValue;
    }
    return [NSString stringWithFormat:@"%d.%d.%d", parts[0], parts[1], parts[2]];
}

@implementation PKBundleComponentVersion {
    NSString *_originalShortVersion;
    NSString *_originalBundleVersion;
    BOOL _onDisk;
}

+ (instancetype)bundleComponentVersionWithOnDiskBundle:(NSBundle *)bundle {
    CFBundleRef object = _CFBundleCreateUnique(NULL, (__bridge CFURLRef)bundle.bundleURL);
    if (!object) {
        return [[self alloc] initWithAttributes:nil forOnDiskComponent:YES];
    }
    PKBundleComponentVersion *version = [self bundleComponentVersionWithOnDiskCFBundle:object];
    CFRelease(object);
    return version;
}

+ (instancetype)bundleComponentVersionWithOnDiskCFBundle:(CFBundleRef)bundle {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    [attributes addEntriesFromDictionary:(__bridge NSDictionary *)CFBundleGetInfoDictionary(bundle)];
    NSURL *versions = CFBridgingRelease(CFBundleCopyResourceURL(bundle, CFSTR("version"), CFSTR("plist"), NULL));
    if (!versions) {
        NSURL *info = CFBridgingRelease(_CFBundleCopyInfoPlistURL(bundle));
        versions = [info.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"version.plist"];
    }
    if (versions) {
        [attributes addEntriesFromDictionary:[NSDictionary dictionaryWithContentsOfURL:versions]];
    }
    return [[self alloc] initWithAttributes:attributes forOnDiskComponent:YES];
}

+ (instancetype)bundleComponentVersionWithPackageAttributes:(NSDictionary *)attributes {
    return [[self alloc] initWithAttributes:attributes forOnDiskComponent:NO];
}

- (instancetype)initWithAttributes:(NSDictionary *)attributes forOnDiskComponent:(BOOL)onDisk {
    return [self initWithShortVersionString:[attributes[short_version_key] description]
                              bundleVersion:[attributes[bundle_version_key] description]
                              sourceVersion:[attributes[source_version_key] description]
                               buildVersion:[attributes[build_version_key] description]
                         forOnDiskComponent:onDisk];
}

- (instancetype)initWithCombinedVersionString:(NSString *)string forOnDiskComponent:(BOOL)onDisk {
    NSString *versions[3] = {nil};
    NSArray<NSString *> *parts = [string componentsSeparatedByString:@"-"];
    for (NSUInteger index = 0; index < MIN(parts.count, 3); ++index) {
        versions[index] = [parts[index] isEqualToString:@"*"] ? nil : parts[index];
    }
    return [self initWithShortVersionString:versions[0]
                              bundleVersion:versions[1]
                              sourceVersion:versions[2]
                               buildVersion:nil
                         forOnDiskComponent:onDisk];
}

- (instancetype)initWithShortVersionString:(NSString *)shortVersion
                             bundleVersion:(NSString *)bundleVersion
                             sourceVersion:(NSString *)sourceVersion
                              buildVersion:(NSString *)buildVersion
                        forOnDiskComponent:(BOOL)onDisk {
    if ((self = [super init])) {
        _originalShortVersion = [shortVersion copy];
        _originalBundleVersion = [bundleVersion copy];
        _shortVersionString = normalize_version(shortVersion);
        _bundleVersion = normalize_version(bundleVersion);
        _sourceVersion = [sourceVersion copy];
        _buildVersion = [buildVersion copy];
        _onDisk = onDisk;
    }
    return self;
}

- (NSDictionary<NSString *, NSString *> *)attributeDictionary {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    attributes[short_version_key] = _originalShortVersion;
    attributes[bundle_version_key] = _originalBundleVersion;
    attributes[source_version_key] = _sourceVersion;
    return attributes;
}

- (NSString *)combinedVersionString {
    return [@[ _shortVersionString ?: @"*", _bundleVersion ?: @"*", _sourceVersion ?: @"*" ]
        componentsJoinedByString:@"-"];
}

- (NSComparisonResult)compare:(PKBundleComponentVersion *)other {
    return [self compare:other withProperVersionOrdering:NO];
}

- (NSComparisonResult)properCompare:(PKBundleComponentVersion *)other {
    return [self compare:other withProperVersionOrdering:YES];
}

- (NSComparisonResult)compare:(PKBundleComponentVersion *)other withProperVersionOrdering:(BOOL)proper {
    NSArray<NSString *> *keys = proper ? @[ @"bundleVersion", @"shortVersionString", @"sourceVersion" ]
                                       : @[ @"shortVersionString", @"bundleVersion", @"sourceVersion" ];
    for (NSString *key in keys) {
        NSString *value = [self valueForKey:key] ?: (_onDisk ? @"0" : nil);
        NSString *otherValue = [other valueForKey:key] ?: (other->_onDisk ? @"0" : nil);
        if (value && otherValue) {
            NSComparisonResult result = [value compare:otherValue options:NSNumericSearch];
            if (result != NSOrderedSame) {
                return result;
            }
        }
    }
    return NSOrderedSame;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ <%@>", super.description, self.combinedVersionString];
}

@end
