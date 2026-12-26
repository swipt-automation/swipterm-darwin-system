#import "PackageKit.h"
#import "package_writer.h"
#import "productbuild.h"
#import "xml.h"

// The release of the tools of Apple whose packages these are like.
static NSString *const generator = @"InstallCmds-883";

@implementation BundleComponent {
    NSString *_parent;
    uint64_t _fileCount;
    uint64_t _size;
}

- (instancetype)initWithPath:(NSString *)path location:(NSString *)location {
    self = [super init];
    _path = path.isAbsolutePath
                ? path
                : [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path]
                      .stringByStandardizingPath;
    _parent = _path.stringByDeletingLastPathComponent;
    _location = location;
    _bundle = [NSBundle bundleWithPath:path];
    _identifier = _bundle.bundleIdentifier;
    NSDictionary *info = _bundle.infoDictionary;
    _name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    _packageName = [_identifier stringByAppendingPathExtension:@"pkg"];
    PKBundleComponentVersion *version = [PKBundleComponentVersion bundleComponentVersionWithOnDiskBundle:_bundle];
    _versionAttributes = version.attributeDictionary;
    _packageVersion = version.shortVersionString ?: @"0";
    return self;
}

- (uint64_t)installSize {
    return _size / 1024;
}

- (void)writeContentsWithEncoding:(payload_encoding)encoding {
    _payloadPath = temporary_path([_identifier stringByAppendingString:@".payload"]);
    _bomPath = temporary_path([_identifier stringByAppendingString:@".bom"]);
    packing options = {
        .root = _parent.fileSystemRepresentation,
        .item = _path.lastPathComponent.fileSystemRepresentation,
        .encoding = encoding,
        .attributes = true,
        .visit =
            ^(const char *path, const struct stat *info, bool attributes) {
                if (path[0] != '\0' && !attributes) {
                    ++self->_fileCount;
                    self->_size += (uint64_t)info->st_size;
                }
            },
    };
    NSString *reason = write_contents(&options, _payloadPath, _bomPath);
    if (reason) {
        fail(@"Can't write temporary package to \"%@\" (%@).\n", temporary_path(_packageName), reason);
    }
}

- (void)writePackageWithEncoding:(payload_encoding)encoding minimumSystemVersion:(NSString *)version {
    report(@"Adding component at %@", _path);
    if (!_location) {
        report(@"Inferred install-location of %@", _parent);
    }
    struct stat info;
    if (lstat(_path.fileSystemRepresentation, &info) != 0 || !S_ISDIR(info.st_mode)) {
        fail(@"Can't write temporary package to \"%@\" (Path \"%@\" is not a valid bundle component (using destination "
             @"path \"%@\")).\n",
             temporary_path(_packageName), _path, _parent);
    }
    [self writeContentsWithEncoding:encoding];

    XMLElement *package = [XMLElement named:@"pkg-info"];
    NSDictionary *system =
        [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];
    NSString *build = system[@"ProductBuildVersion"];
    [package set:@"overwrite-permissions" to:@"true"];
    [package set:@"relocatable" to:@"false"];
    [package set:@"identifier" to:_identifier];
    [package set:@"postinstall-action" to:@"none"];
    [package set:@"version" to:_packageVersion];
    [package set:@"format-version" to:@2];
    [package set:@"generator-version"
              to:build ? [generator stringByAppendingFormat:@" (%@)", build] : generator];
    [package set:@"install-location" to:_location ?: _parent];
    [package set:@"auth" to:@"root"];
    [package set:@"preserve-xattr" to:@"true"];
    [package set:@"minimumSystemVersion" to:version];
    XMLElement *payload = [package add:@"payload"];
    [payload set:@"numberOfFiles" to:@(_fileCount)];
    [payload set:@"installKBytes" to:@(self.installSize)];

    NSMutableDictionary *attributes = [_versionAttributes mutableCopy];
    attributes[@"id"] = _identifier;
    attributes[@"path"] = [@"./" stringByAppendingString:_path.lastPathComponent];
    [[package add:@"bundle"] setAttributes:attributes];
    [[[package add:@"bundle-version"] add:@"bundle"] set:@"id" to:_identifier];
    [[[package add:@"upgrade-bundle"] add:@"bundle"] set:@"id" to:_identifier];
    [package add:@"update-bundle"];
    [package add:@"atomic-update-bundle"];
    XMLElement *strict = [package add:@"strict-identifier"];
    if ([@[ @"app", @"wdgt" ] containsObject:_path.pathExtension]) {
        [[strict add:@"bundle"] set:@"id" to:_identifier];
    }
    [package add:@"relocate"];
    _packageInfo = package.document;
}

@end
