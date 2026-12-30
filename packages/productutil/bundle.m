#import "productutil.h"
#include <sys/stat.h>

extern CFBundleRef _CFBundleCreateUnique(CFAllocatorRef allocator, CFURLRef url);
extern CFURLRef _CFBundleCopyInfoPlistURL(CFBundleRef bundle);

@implementation DiskBundle {
    CFBundleRef _bundle;
}

- (instancetype)initWithPath:(NSString *)path in:(NSString *)directory parent:(DiskBundle *)parent {
    self = [super init];
    _path = path;
    _parent = parent;
    NSURL *url = [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:path] isDirectory:YES];
    _bundle = _CFBundleCreateUnique(nullptr, (__bridge CFURLRef)url);
    return _bundle ? self : nil;
}

- (void)dealloc {
    if (_bundle) {
        CFRelease(_bundle);
    }
}

- (NSString *)identifier {
    return (__bridge NSString *)CFBundleGetIdentifier(_bundle);
}

- (NSDictionary *)info {
    return (__bridge NSDictionary *)CFBundleGetInfoDictionary(_bundle);
}

- (PKBundleComponentVersion *)version {
    return [PKBundleComponentVersion bundleComponentVersionWithOnDiskCFBundle:_bundle];
}

- (NSString *)relativePath:(NSURL *)url {
    NSURL *bundle = CFBridgingRelease(CFBundleCopyBundleURL(_bundle));
    NSString *prefix = [bundle.path stringByAppendingString:@"/"];
    return [url.path hasPrefix:prefix] ? [url.path substringFromIndex:prefix.length] : url.path;
}

- (NSString *)infoPath {
    return [self relativePath:CFBridgingRelease(_CFBundleCopyInfoPlistURL(_bundle))];
}

- (NSDictionary *)infoContent {
    NSURL *url = CFBridgingRelease(_CFBundleCopyInfoPlistURL(_bundle));
    return url ? [NSDictionary dictionaryWithContentsOfURL:url] : nil;
}

- (NSString *)pathOfResource:(NSString *)name type:(NSString *)type {
    return [self relativePath:CFBridgingRelease(CFBundleCopyResourceURL(_bundle, (__bridge CFStringRef)name,
                                                                        (__bridge CFStringRef)type, nullptr))];
}

- (NSDictionary<NSString *, NSString *> *)localizedVersions {
    NSMutableDictionary *versions = [NSMutableDictionary dictionary];
    for (NSString *localization in CFBridgingRelease(CFBundleCopyBundleLocalizations(_bundle))) {
        NSURL *url = CFBridgingRelease(CFBundleCopyResourceURLForLocalization(
            _bundle, CFSTR("InfoPlist"), CFSTR("strings"), nullptr, (__bridge CFStringRef)localization));
        NSDictionary *strings = url ? [NSDictionary dictionaryWithContentsOfURL:url] : nil;
        versions[localization] = strings[@"CFBundleShortVersionString"];
    }
    return versions;
}

- (NSString *)resources {
    NSURL *url = CFBridgingRelease(CFBundleCopyResourcesDirectoryURL(_bundle));
    return url.path.stringByResolvingSymlinksInPath;
}

@end

static void find_bundles(NSString *root, NSString *directory, DiskBundle *parent, NSMutableArray *bundles) {
    NSString *path = [root stringByAppendingPathComponent:directory];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil]) {
        NSString *item = [directory stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat([root stringByAppendingPathComponent:item].fileSystemRepresentation, &info) != 0 ||
            !S_ISDIR(info.st_mode)) {
            continue;
        }
        DiskBundle *bundle = [[DiskBundle alloc] initWithPath:item in:root parent:parent];
        // A version of a framework is no bundle of its own.
        bool version = [parent.path.pathExtension isEqualToString:@"framework"] &&
                       [bundle.resources isEqualToString:parent.resources];
        if (!bundle.identifier || version) {
            bundle = nil;
        } else {
            [bundles addObject:bundle];
        }
        find_bundles(root, item, bundle ?: parent, bundles);
    }
}

@implementation ExpandedPackage {
    NSArray<DiskBundle *> *_bundles;
}

- (instancetype)initWithDirectory:(NSString *)directory {
    self = [super init];
    _directory = directory;
    NSData *info = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"PackageInfo"]];
    _info = info ? [[PKPackageInfo alloc] initWithData:info] : nil;
    if (!_info) {
        return nil;
    }
    _components = [_info componentsForPackage:nil];
    for (NSString *name in @[ @"LargeSegmentedPayload", @"Payload" ]) {
        NSString *payload = [directory stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:payload]) {
            _payload = payload;
            break;
        }
    }
    _bom = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"Bom"]];
    if (_bom) {
        // The files in AppleDouble format became extended attributes. The first file is the root.
        _files = [bom_files(_bom)
            filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^(BOMFile *file, NSDictionary *bindings) {
                (void)bindings;
                return (BOOL)(file.path.length && ![file.path.lastPathComponent hasPrefix:@"._"]);
            }]];
    }
    return self;
}

- (NSArray<DiskBundle *> *)bundles {
    if (!_bundles) {
        NSMutableArray *bundles = [NSMutableArray array];
        if (_payload) {
            find_bundles(_payload, @"", nil, bundles);
        }
        _bundles = bundles;
    }
    return _bundles;
}

@end
