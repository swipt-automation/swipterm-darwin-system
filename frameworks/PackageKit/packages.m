#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include "payload.h"
#include "storage.h"

SWIPTERM_EXPORT NSString *const PKInstallErrorDomain = @"PKInstallErrorDomain";

static BOOL fail(NSError **error, NSInteger code, NSString *description) {
    if (error) {
        *error = [NSError errorWithDomain:PKInstallErrorDomain
                                     code:code
                                 userInfo:@{NSLocalizedDescriptionKey : description}];
    }
    return NO;
}

SWIPTERM_EXPORT
@interface PKBundleComponentVersion : NSObject
@property(copy) NSString *bundleVersion;
@property(copy) NSString *shortVersionString;
@property(copy) NSString *sourceVersion;
@end

@implementation PKBundleComponentVersion

- (instancetype)initWithAttributes:(NSDictionary *)attributes forOnDiskComponent:(BOOL)onDisk {
    if ((self = [super init])) {
        _bundleVersion = [attributes[@"CFBundleVersion"] description];
        _shortVersionString = [attributes[@"CFBundleShortVersionString"] description];
        _sourceVersion = [attributes[onDisk ? @"BuildMachineOSBuild" : @"SourceVersion"] description];
    }
    return self;
}

+ (instancetype)bundleComponentVersionWithOnDiskCFBundle:(CFBundleRef)bundle {
    if (!bundle) {
        return nil;
    }
    NSDictionary *info = (__bridge NSDictionary *)CFBundleGetInfoDictionary(bundle);
    return info ? [[self alloc] initWithAttributes:info forOnDiskComponent:YES] : nil;
}

- (NSComparisonResult)compare:(PKBundleComponentVersion *)other {
    NSString *a = self.bundleVersion ?: self.shortVersionString ?: @"";
    NSString *b = other.bundleVersion ?: other.shortVersionString ?: @"";
    return [a compare:b options:NSNumericSearch];
}

@end

@interface PKBundleComponent : NSObject
@property(copy) NSString *identifier;
@property(copy) NSString *bundlePath;
@property(strong) PKBundleComponentVersion *bundleVersion;
@end
@implementation PKBundleComponent
@end

static uint64_t number(const uint8_t *p) {
    uint64_t value;
    memcpy(&value, p, sizeof(value));
    return CFSwapInt64BigToHost(value);
}

static NSString *value(NSXMLElement *element, NSString *child) {
    return [element elementsForName:child].firstObject.stringValue;
}

SWIPTERM_EXPORT
@interface PKPackage : NSObject
@property(copy) NSURL *URL;
@property(copy) NSString *packageIdentifier;
@property(copy) NSString *version;
@property(copy) NSString *prefix;
@property(copy) NSArray<PKBundleComponent *> *components;
@property(strong) NSData *archive;
@property NSRange payload;
@property(copy) NSData *billOfMaterials;
@property(copy) NSDictionary *packageInfo;
@end

@implementation PKPackage

+ (instancetype)packageWithURL:(NSURL *)url {
    NSData *archive = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedAlways error:nil];
    const uint8_t *bytes = archive.bytes;
    if (archive.length < 28 || memcmp(bytes, "xar!\0\34\0\1", 8) != 0) {
        return nil;
    }
    uint64_t packed = number(bytes + 8), size = number(bytes + 16);
    if (!packed || packed > archive.length - 28 || !size || size > 16 * 1024 * 1024) {
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:size];
    uLongf length = size;
    if (uncompress(data.mutableBytes, &length, bytes + 28, packed) != Z_OK || length != size) {
        return nil;
    }
    NSXMLDocument *toc = [[NSXMLDocument alloc] initWithData:data options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    NSRange payload = NSMakeRange(0, 0);
    NSData *bom = nil;
    NSXMLElement *info = nil;
    NSUInteger heap = 28 + packed;
    for (NSXMLElement *file in [toc nodesForXPath:@"/xar/toc/file" error:nil]) {
        NSString *name = value(file, @"name");
        if (![@[ @"PackageInfo", @"Bom", @"Payload" ] containsObject:name]) {
            continue;
        }
        NSXMLElement *entry = [file elementsForName:@"data"].firstObject;
        uint64_t offset = value(entry, @"offset").longLongValue;
        uint64_t count = value(entry, @"length").longLongValue;
        if (offset > archive.length - heap || count > archive.length - heap - offset || count == 0) {
            return nil;
        }
        NSRange range = NSMakeRange(heap + offset, count);
        if ([name isEqual:@"Payload"]) {
            payload = range;
        } else if ([name isEqual:@"Bom"]) {
            bom = [archive subdataWithRange:range];
        } else {
            if (count > 16 * 1024 * 1024) {
                return nil;
            }
            NSXMLDocument *xml = [[NSXMLDocument alloc] initWithData:[archive subdataWithRange:range]
                                                             options:NSXMLNodeLoadExternalEntitiesNever
                                                               error:nil];
            info = xml.rootElement;
        }
    }
    NSString *identifier = [info attributeForName:@"identifier"].stringValue;
    if (!identifier.length || [identifier containsString:@"/"] || !payload.length) {
        return nil;
    }
    PKPackage *package = [self new];
    package.URL = url;
    package.archive = archive;
    package.payload = payload;
    package.billOfMaterials = bom;
    package.packageIdentifier = identifier;
    package.version = [info attributeForName:@"version"].stringValue;
    package.prefix = [info attributeForName:@"system-volume-group-install-location"].stringValue;
    if ([identifier hasPrefix:@"com.apple.pkg.CoreTypes."]) {
        package.prefix = @"/Library/Apple";
    }
    package.packageInfo = @{@"identifier" : identifier, @"version" : package.version ?: @""};
    NSMutableArray *components = [NSMutableArray array];
    for (NSXMLElement *group in [info elementsForName:@"bundle-version"]) {
        for (NSXMLElement *item in [group elementsForName:@"bundle"]) {
            NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
            for (NSXMLNode *attribute in item.attributes) {
                attributes[attribute.name] = attribute.stringValue;
            }
            PKBundleComponent *component = [PKBundleComponent new];
            component.identifier = attributes[@"id"];
            component.bundlePath = [attributes[@"path"] stringByStandardizingPath];
            component.bundleVersion = [[PKBundleComponentVersion alloc] initWithAttributes:attributes
                                                                        forOnDiskComponent:NO];
            [components addObject:component];
        }
    }
    package.components = components;
    return package;
}

+ (instancetype)packageWithPath:(NSString *)path {
    return [self packageWithURL:[NSURL fileURLWithPath:path]];
}

- (NSString *)path {
    return _URL.path;
}

- (NSString *)identifier {
    return self.packageIdentifier;
}

- (void)enumerateBundleComponentsUsingBlock:(void (^)(PKBundleComponent *, PKBundleComponent *, BOOL *))block {
    BOOL stop = NO;
    for (PKBundleComponent *component in _components) {
        block(component, nil, &stop);
        if (stop) {
            break;
        }
    }
}

- (BOOL)writePayloadTo:(int)fd error:(NSError **)error {
    __block const uint8_t *source = (const uint8_t *)_archive.bytes + _payload.location;
    payload *payload = payload_open(_payload.length, ^(void *bytes, size_t size) {
        memcpy(bytes, source, size);
        source += size;
        return true;
    });
    if (!payload) {
        return fail(error, EINVAL, @"Damaged package payload");
    }
    const uint8_t *bytes;
    ssize_t size, written = 1;
    // bsdtar reports why it stopped reading.
    while (written > 0 && (size = payload_next(payload, (const void **)&bytes)) > 0) {
        for (; size > 0 && (written = write(fd, bytes, size)) > 0; size -= written) {
            bytes += written;
        }
    }
    payload_close(payload);
    return size >= 0 || fail(error, EINVAL, @"Damaged package payload");
}

- (BOOL)extractTo:(NSString *)root error:(NSError **)error {
    NSPipe *pipe = [NSPipe pipe];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    task.arguments = @[ @"-xf", @"-", @"--no-same-owner", @"-C", root ];
    task.standardInput = pipe;
    if (![task launchAndReturnError:error]) {
        return NO;
    }
    [pipe.fileHandleForReading closeAndReturnError:nil];
    fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1);
    BOOL written = [self writePayloadTo:pipe.fileHandleForWriting.fileDescriptor error:error];
    [pipe.fileHandleForWriting closeAndReturnError:nil];
    [task waitUntilExit];
    return written && (task.terminationStatus == 0 || fail(error, EIO, @"Package extraction failed"));
}

// The postinstall script of the package has devicectl unpack the developer disk images.
- (BOOL)unpackDeveloperDiskImagesIn:(NSString *)root
                         mountPoint:(NSString *)volume
                             images:(NSMutableSet<NSString *> *)images
                              error:(NSError **)error {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *candidates = [root stringByAppendingPathComponent:@"Library/Developer/CoreDevice/CandidateDDIs"];
    for (NSString *name in [manager contentsOfDirectoryAtPath:candidates error:nil]) {
        if (![name hasSuffix:@"_DDI.dmg"]) {
            continue;
        }
        NSString *source = [candidates stringByAppendingPathComponent:name];
        NSString *image = [[root stringByAppendingPathComponent:@"Library/Developer/DeveloperDiskImages"]
            stringByAppendingPathComponent:name.stringByDeletingPathExtension];
        if (![manager createDirectoryAtPath:image withIntermediateDirectories:YES attributes:nil error:error] ||
            !storage_request(@{@"operation" : @"attach", @"source" : source}, nil, error)) {
            return NO;
        }
        BOOL copied =
            storage_request(@{@"operation" : @"mount", @"source" : source, @"mount" : volume}, nil, error) != nil;
        for (NSString *item in @[ @"version.plist", @"Restore" ]) {
            copied = copied && [manager copyItemAtPath:[volume stringByAppendingPathComponent:item]
                                                toPath:[image stringByAppendingPathComponent:item]
                                                 error:error];
        }
        storage_request(@{@"operation" : @"eject", @"source" : source, @"unmount" : @YES, @"force" : @YES}, nil, nil);
        if (!copied) {
            return NO;
        }
        [images addObject:image];
    }
    return YES;
}

// Moves the content of `source` into `target`. Directories are shared with other packages, but what `bundles` lists is
// replaced as a whole so that nothing of an older version survives. What a move replaces ends up in `source`.
- (BOOL)moveContentOf:(NSString *)source
                 into:(NSString *)target
              bundles:(NSSet<NSString *> *)bundles
                moved:(NSMutableArray<void (^)(void)> *)undo
                error:(NSError **)error {
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:source error:error];
    if (!names) {
        return NO;
    }
    for (NSString *name in names) {
        NSString *from = [source stringByAppendingPathComponent:name],
                 *to = [target stringByAppendingPathComponent:name];
        struct stat incoming, existing;
        if (lstat(from.fileSystemRepresentation, &incoming)) {
            return fail(error, errno, from);
        }
        BOOL exists = !lstat(to.fileSystemRepresentation, &existing);
        if (exists && S_ISDIR(incoming.st_mode) && S_ISDIR(existing.st_mode) && ![bundles containsObject:from]) {
            if (![self moveContentOf:from into:to bundles:bundles moved:undo error:error]) {
                return NO;
            }
            continue;
        }
        unsigned int flags = exists ? RENAME_SWAP : RENAME_EXCL;
        if (renamex_np(from.fileSystemRepresentation, to.fileSystemRepresentation, flags)) {
            return fail(error, errno, to);
        }
        [undo addObject:^{ renamex_np(to.fileSystemRepresentation, from.fileSystemRepresentation, flags); }];
    }
    return YES;
}

- (BOOL)writeReceiptOnVolume:(NSString *)volume prefix:(NSString *)prefix error:(NSError **)error {
    NSString *directory = [volume stringByAppendingPathComponent:@"private/var/db/receipts"];
    NSString *path = [directory stringByAppendingPathComponent:_packageIdentifier];
    NSData *receipt = [NSPropertyListSerialization dataWithPropertyList:@{
        @"InstallDate" : NSDate.date,
        @"InstallPrefixPath" : prefix,
        @"InstallProcessName" : NSProcessInfo.processInfo.processName,
        @"PackageFileName" : _URL.lastPathComponent,
        @"PackageIdentifier" : _packageIdentifier,
        @"PackageVersion" : _version ?: @"0",
    }
                                                                 format:NSPropertyListBinaryFormat_v1_0
                                                                options:0
                                                                  error:error];
    return receipt &&
           [NSFileManager.defaultManager createDirectoryAtPath:directory
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:error] &&
           (!_billOfMaterials || [_billOfMaterials writeToFile:[path stringByAppendingPathExtension:@"bom"]
                                                       options:NSDataWritingAtomic
                                                         error:error]) &&
           [receipt writeToFile:[path stringByAppendingPathExtension:@"plist"] options:NSDataWritingAtomic error:error];
}

- (BOOL)installOnVolume:(NSString *)volume prefix:(NSString *)prefix error:(NSError **)error {
    NSFileManager *manager = NSFileManager.defaultManager;
    // As on macOS, a package is assembled next to what it installs and then moved into place.
    NSString *sandbox =
        [NSString stringWithFormat:@"%@/Library/InstallerSandboxes/.PKInstallSandboxManager/%@.activeSandbox",
                                   [volume isEqual:@"/"] ? @"" : volume, NSUUID.UUID.UUIDString];
    NSString *root = [sandbox stringByAppendingPathComponent:@"Root"];
    NSString *mountPoint = [sandbox stringByAppendingPathComponent:@"Volume"];
    NSString *target = [volume stringByAppendingPathComponent:prefix];
    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    for (PKBundleComponent *component in _components) {
        [bundles addObject:[root stringByAppendingPathComponent:component.bundlePath].stringByStandardizingPath];
    }
    NSMutableArray<void (^)(void)> *undo = [NSMutableArray array];
    BOOL installed =
        [manager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:error] &&
        [manager createDirectoryAtPath:mountPoint withIntermediateDirectories:NO attributes:nil error:error] &&
        [manager createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:error] &&
        [self extractTo:root error:error] &&
        [self unpackDeveloperDiskImagesIn:root mountPoint:mountPoint images:bundles error:error] &&
        [self moveContentOf:root into:target bundles:bundles moved:undo error:error] &&
        [self writeReceiptOnVolume:volume prefix:prefix error:error];
    if (!installed) {
        for (void (^restore)(void) in undo.reverseObjectEnumerator) {
            restore();
        }
    }
    [manager removeItemAtPath:sandbox error:nil];
    return installed;
}

@end

SWIPTERM_EXPORT
@interface PKPackageSpecifier : NSObject
@property(strong) PKPackage *package;
@property(copy) NSString *prefixPath;
@end
@implementation PKPackageSpecifier

- (instancetype)initWithPackage:(PKPackage *)package {
    if ((self = [super init])) {
        _package = package;
    }
    return self;
}

@end

SWIPTERM_EXPORT
@interface PKInstallRequest : NSObject
@property(copy) NSArray<PKPackageSpecifier *> *packages;
@property(copy) NSString *destination;
@property NSInteger minimumRequiredTrustLevel;
@property void *authorization;
@end
@implementation PKInstallRequest

+ (instancetype)requestWithPackages:(NSArray *)packages destination:(id)destination {
    PKInstallRequest *request = [self new];
    request.packages = packages;
    request.destination = [destination isKindOfClass:NSURL.class] ? [destination path] : destination;
    return request;
}

- (BOOL)authorizeForRight:(const char *)right allowingInteraction:(BOOL)interaction {
    (void)right;
    (void)interaction;
    return YES;
}

- (BOOL)performPreflightCheckReturningError:(NSError **)error {
    if (!_packages.count || !_destination.isAbsolutePath) {
        return fail(error, EINVAL, @"Invalid installation destination");
    }
    for (PKPackageSpecifier *item in _packages) {
        if (!item.package.payload.length || [item.prefixPath.pathComponents containsObject:@".."]) {
            return fail(error, EINVAL, @"Invalid package or prefix");
        }
    }
    return YES;
}

// xip verifies the archive that the packages of Xcode come in.
- (BOOL)evaluateTrustReturningError:(NSError **)error {
    (void)error;
    return YES;
}

@end

@protocol PackageDelegate
- (void)installClientDidBegin:(id)client;
- (void)installClient:(id)client
         currentState:(NSInteger)state
              package:(id)package
             progress:(double)progress
        timeRemaining:(double)remaining;
- (void)installClient:(id)client didFailWithError:(NSError *)error;
- (void)installClientDidFinish:(id)client;
@end

SWIPTERM_EXPORT
@interface PKInstallClient : NSObject
@property(strong) PKInstallRequest *request;
@property(weak) id<NSObject, PackageDelegate> delegate;
@end
@implementation PKInstallClient

- (instancetype)initWithRequest:(PKInstallRequest *)request
                       delegate:(id)delegate
                        options:(NSUInteger)options
                          error:(NSError **)error {
    (void)options;
    if (![request performPreflightCheckReturningError:error] || ![request evaluateTrustReturningError:error]) {
        return nil;
    }
    if ((self = [super init])) {
        _request = request;
        _delegate = delegate;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [self install]; });
    }
    return self;
}

- (void)install {
    id<NSObject, PackageDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(installClientDidBegin:)]) {
        [delegate installClientDidBegin:self];
    }
    NSUInteger count = 0;
    for (PKPackageSpecifier *item in _request.packages) {
        NSError *error = nil;
        if (![item.package installOnVolume:_request.destination prefix:item.package.prefix ?: item.prefixPath ?: @"/" error:&error]) {
            [delegate installClient:self didFailWithError:error];
            return;
        }
        ++count;
        if ([delegate respondsToSelector:@selector(installClient:currentState:package:progress:timeRemaining:)]) {
            [delegate installClient:self
                       currentState:1
                            package:item.package
                           progress:(double)count / _request.packages.count
                      timeRemaining:0];
        }
    }
    [delegate installClientDidFinish:self];
}

@end
