#include <sys/param.h>
#import "PackageKit.h"
#import "component.h"
#import "package_writer.h"
#import "xml.h"

// The release of the tools of Apple whose packages these are like.
static NSString *const generator = @"InstallCmds-883";

// The version of macOS that joins the segments of large files.
static NSString *const segments_version = @"12.0";

static void report_segments(void) {
    report(@"A minimum system version of macOS %@ is being set on the package in order to support large payloads.",
           segments_version);
}

static NSString *absolute_path(NSString *path) {
    return path.isAbsolutePath
               ? path
               : [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path]
                     .stringByStandardizingPath;
}

@implementation ProductComponent

- (NSString *)addToArchive:(xar_t)archive {
    (void)archive;
    return nil;
}

@end

// A package that this process writes.
typedef struct {
    NSString *payload_name;
    NSString *payload;
    NSString *bom;
    uint64_t file_count;
    XMLElement *info;
} package_files;

static XMLElement *package_info(NSString *identifier, NSString *version) {
    XMLElement *package = [XMLElement named:@"pkg-info"];
    NSDictionary *system =
        [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];
    NSString *build = system[@"ProductBuildVersion"];
    [package set:@"overwrite-permissions" to:@"true"];
    [package set:@"relocatable" to:@"false"];
    [package set:@"identifier" to:identifier];
    [package set:@"postinstall-action" to:@"none"];
    [package set:@"version" to:version];
    [package set:@"format-version" to:@2];
    [package set:@"generator-version"
              to:build ? [generator stringByAppendingFormat:@" (%@)", build] : generator];
    return package;
}

// Lists the bundles, of which the installer handles only the outermost ones as a whole.
static void add_bundles(XMLElement *package, NSArray<NSDictionary<NSString *, NSString *> *> *bundles) {
    NSMutableArray<NSDictionary *> *outermost = [NSMutableArray array];
    for (NSDictionary *bundle in bundles) {
        NSMutableDictionary *attributes = [bundle mutableCopy];
        attributes[@"path"] = [@"./" stringByAppendingString:bundle[@"path"]];
        [[package add:@"bundle"] setAttributes:attributes];
        bool nested = false;
        for (NSDictionary *other in bundles) {
            nested = nested || [bundle[@"path"] hasPrefix:[other[@"path"] stringByAppendingString:@"/"]];
        }
        if (!nested) {
            [outermost addObject:bundle];
        }
    }
    for (NSString *directive in @[ @"bundle-version", @"upgrade-bundle" ]) {
        XMLElement *element = [package add:directive];
        for (NSDictionary *bundle in outermost) {
            [[element add:@"bundle"] set:@"id" to:bundle[@"id"]];
        }
    }
    [package add:@"update-bundle"];
    [package add:@"atomic-update-bundle"];
    XMLElement *strict = [package add:@"strict-identifier"];
    for (NSDictionary *bundle in outermost) {
        if ([@[ @"app", @"wdgt" ] containsObject:[bundle[@"path"] pathExtension]]) {
            [[strict add:@"bundle"] set:@"id" to:bundle[@"id"]];
        }
    }
    [package add:@"relocate"];
}

static NSString *add_package_files(xar_t archive, NSString *name, const package_files *files) {
    xar_file_t folder = add_folder(archive, NULL, name);
    add_file(archive, folder, @"Bom", files->bom);
    add_uncompressed(archive, folder, files->payload_name, files->payload);
    add_data(archive, folder, @"PackageInfo", files->info.document);
    return nil;
}

@implementation BundleComponent {
    NSString *_parent;
    package_files _files;
    uint64_t _size;
}

- (instancetype)initWithPath:(NSString *)path location:(NSString *)location {
    self = [super init];
    _path = absolute_path(path);
    _parent = _path.stringByDeletingLastPathComponent;
    _location = location;
    _bundle = [NSBundle bundleWithPath:path];
    _identifier = _bundle.bundleIdentifier;
    NSDictionary *info = _bundle.infoDictionary;
    _name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    _packageName = [_identifier stringByAppendingPathExtension:@"pkg"];
    PKBundleComponentVersion *version = [PKBundleComponentVersion bundleComponentVersionWithOnDiskBundle:_bundle];
    NSMutableDictionary *attributes = [version.attributeDictionary mutableCopy];
    attributes[@"id"] = _identifier;
    attributes[@"path"] = _path.lastPathComponent;
    _bundles = @[ attributes ];
    _packageVersion = version.shortVersionString ?: @"0";
    return self;
}

- (void)writeContentsWithEncoding:(payload_encoding)encoding segments:(bool)segments {
    _files.payload_name = segments ? @"LargeSegmentedPayload" : @"Payload";
    _files.payload = temporary_path([_identifier stringByAppendingString:@".payload"]);
    _files.bom = temporary_path([_identifier stringByAppendingString:@".bom"]);
    packing options = {
        .root = _parent.fileSystemRepresentation,
        .item = _path.lastPathComponent.fileSystemRepresentation,
        .encoding = encoding,
        .segments = segments,
        .attributes = true,
        .visit =
            ^(const char *path, const struct stat *info, bool attributes) {
                if (path[0] != '\0' && !attributes) {
                    ++self->_files.file_count;
                    self->_size += (uint64_t)info->st_size;
                }
            },
    };
    NSString *reason = write_contents(&options, _files.payload, _files.bom);
    if (reason) {
        fail(@"Can't write temporary package to \"%@\" (%@).\n", temporary_path(_packageName), reason);
    }
    _installSize = _size / 1024;
}

- (void)writePackageWithEncoding:(payload_encoding)encoding
                        segments:(bool)segments
            minimumSystemVersion:(NSString *)version {
    report(@"Adding component at %@", _path);
    if (!_location) {
        report(@"Inferred install-location of %@", _parent);
    }
    if (segments) {
        report_segments();
    }
    struct stat info;
    if (lstat(_path.fileSystemRepresentation, &info) != 0 || !S_ISDIR(info.st_mode)) {
        fail(@"Can't write temporary package to \"%@\" (Path \"%@\" is not a valid bundle component (using destination "
             @"path \"%@\")).\n",
             temporary_path(_packageName), _path, _parent);
    }
    [self writeContentsWithEncoding:encoding segments:segments];

    XMLElement *package = package_info(_identifier, _packageVersion);
    [package set:@"install-location" to:_location ?: _parent];
    [package set:@"auth" to:@"root"];
    [package set:@"preserve-xattr" to:@"true"];
    [package set:@"minimumSystemVersion" to:version ?: segments ? segments_version : nil];
    XMLElement *payload = [package add:@"payload"];
    [payload set:@"large-segmented" to:segments ? @"true" : nil];
    [payload set:@"numberOfFiles" to:@(_files.file_count)];
    [payload set:@"installKBytes" to:@(_installSize)];
    add_bundles(package, _bundles);
    _files.info = package;
}

- (NSString *)addToArchive:(xar_t)archive {
    return add_package_files(archive, _packageName, &_files);
}

@end

// The information of a bundle can be in any of these places, whose directories are no bundles of their own.
static bool is_part_of_bundle(NSString *path) {
    return [@[ @"Contents", @"Resources" ] containsObject:path.lastPathComponent] ||
           [path.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:@"Versions"];
}

@implementation RootComponent {
    NSString *_path;
    NSString *_contentType;
    package_files _files;
}

- (instancetype)initWithPath:(NSString *)path location:(NSString *)location contentType:(NSString *)type {
    self = [super init];
    _path = absolute_path(path);
    _identifier = _path.lastPathComponent;
    _packageName = [_identifier stringByAppendingPathExtension:@"pkg"];
    _packageVersion = @"0";
    _location = location;
    _contentType = type;
    return self;
}

- (void)findBundles {
    NSMutableArray *bundles = [NSMutableArray array];
    NSDirectoryEnumerator<NSString *> *items = [NSFileManager.defaultManager enumeratorAtPath:_path];
    for (NSString *item in items) {
        if (![items.fileAttributes[NSFileType] isEqual:NSFileTypeDirectory] || is_part_of_bundle(item)) {
            continue;
        }
        NSBundle *bundle = [NSBundle bundleWithPath:[_path stringByAppendingPathComponent:item]];
        if (!bundle.bundleIdentifier) {
            continue;
        }
        report(@"Adding component at %@", item);
        PKBundleComponentVersion *version = [PKBundleComponentVersion bundleComponentVersionWithOnDiskBundle:bundle];
        NSMutableDictionary *attributes = [version.attributeDictionary mutableCopy];
        attributes[@"id"] = bundle.bundleIdentifier;
        attributes[@"path"] = item;
        [bundles addObject:attributes];
    }
    _bundles = bundles;
}

- (void)writePackageWithSegments:(bool)segments {
    if (segments) {
        report_segments();
    }
    [self findBundles];
    _files.payload_name = segments ? @"LargeSegmentedPayload" : @"Payload";
    _files.payload = temporary_path([_identifier stringByAppendingString:@".payload"]);
    _files.bom = temporary_path([_identifier stringByAppendingString:@".bom"]);
    __block uint64_t count = 0, size = 0;
    packing options = {
        .root = _path.fileSystemRepresentation,
        .encoding = ENCODING_GZIP,
        .segments = segments,
        .attributes = true,
        .visit =
            ^(const char *path, const struct stat *info, bool attributes) {
                (void)path;
                ++count;
                // Directories and links take up a block.
                size += attributes                  ? 0
                        : S_ISREG(info->st_mode) ? roundup((uint64_t)info->st_size, 512)
                                                  : 512;
            },
    };
    NSString *reason = write_contents(&options, _files.payload, _files.bom);
    if (reason) {
        fail(@"Can't write temporary package to \"%@\" (%@).\n", temporary_path(_packageName), reason);
    }
    _installSize = size / 1024;

    XMLElement *package = package_info(_identifier, _packageVersion);
    [package set:@"install-location" to:_location];
    [package set:@"content-type" to:_contentType];
    [package set:@"auth" to:@"root"];
    [package set:@"minimumSystemVersion" to:segments ? segments_version : nil];
    XMLElement *payload = [package add:@"payload"];
    [payload set:@"large-segmented" to:segments ? @"true" : nil];
    [payload set:@"numberOfFiles" to:@(count)];
    [payload set:@"installKBytes" to:@(_installSize)];
    add_bundles(package, _bundles);
    _files.info = package;
}

- (NSString *)addToArchive:(xar_t)archive {
    return add_package_files(archive, _packageName, &_files);
}

@end
