#import "productutil.h"
#include <sys/stat.h>

NSDictionary *product_error(NSString *code, NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *description = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    return @{@"code" : code, @"description" : description};
}

// The names that Foundation has for the types of files.
static NSString *file_type(mode_t mode) {
    switch (mode & S_IFMT) {
    case S_IFREG:
        return NSFileTypeRegular;
    case S_IFDIR:
        return NSFileTypeDirectory;
    case S_IFLNK:
        return NSFileTypeSymbolicLink;
    case S_IFCHR:
        return NSFileTypeCharacterSpecial;
    case S_IFBLK:
        return NSFileTypeBlockSpecial;
    default:
        return NSFileTypeUnknown;
    }
}

static NSString *version_text(PKBundleComponentVersion *version) {
    NSDictionary *attributes = version.attributeDictionary;
    NSMutableArray *values = [NSMutableArray array];
    for (NSString *key in [attributes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [values addObject:[NSString stringWithFormat:@"%@=\"%@\"", key, attributes[key]]];
    }
    return [values componentsJoinedByString:@", "];
}

@interface PackageCheck : NSObject
@end

@implementation PackageCheck {
    ExpandedPackage *_package;
    checked_attributes _attributes;
    NSMutableArray<NSDictionary *> *_errors;
}

- (instancetype)initWithPackage:(ExpandedPackage *)package
                     attributes:(checked_attributes)attributes
                         errors:(NSMutableArray<NSDictionary *> *)errors {
    self = [super init];
    _package = package;
    _attributes = attributes;
    _errors = errors;
    return self;
}

- (void)add:(NSString *)code
           path:(NSString *)path
      attribute:(NSString *)attribute
    description:(NSString *)format, ... NS_FORMAT_FUNCTION(4, 5) {
    va_list arguments;
    va_start(arguments, format);
    NSString *description = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSString *identifier = _package.info.identifier;
    NSMutableDictionary *error = [NSMutableDictionary dictionary];
    error[@"code"] = [@"PKPackageCheckError" stringByAppendingString:code];
    error[@"description"] =
        identifier ? [NSString stringWithFormat:@"Package \"%@\": %@", identifier, description] : description;
    error[@"file-path"] = path;
    error[@"attr-name"] = attribute;
    [_errors addObject:error];
}

- (void)run {
    if (self.checksPayload) {
        [self checkFiles];
        [self checkBundles];
    }
    [self checkScripts];
}

// The payload of a package can be outside of it, and an atomic update has only the files that changed.
- (bool)checksPayload {
    if (_package.info.payloadExternalRoot) {
        return false;
    }
    for (PKComponent *component in _package.components) {
        if ([component isKindOfClass:PKBundleComponent.class] &&
            ((PKBundleComponent *)component).overwriteAction == PKOverwriteActionAtomicUpdate) {
            return false;
        }
    }
    return true;
}

- (void)checkFiles {
    if (!_package.bom && !_package.payload) {
        return;
    }
    if (!_package.bom || !_package.payload) {
        [self add:@"BadArchive"
                   path:nil
              attribute:nil
            description:_package.bom ? @"Package has Bom but no Payload" : @"Package has Payload but no Bom"];
        return;
    }
    if (!_package.files) {
        [self add:@"BadArchive"
                   path:nil
              attribute:nil
            description:@"BOM inside package is not valid as a PKBOM could not be created from it."];
        return;
    }
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    for (BOMFile *file in _package.files) {
        struct stat info;
        if (lstat([_package.payload stringByAppendingPathComponent:file.path].fileSystemRepresentation, &info) != 0) {
            [self add:@"PayloadMissingBomFile"
                       path:file.path
                  attribute:nil
                description:@"Path \"%@\" in Bom is missing from Payload", file.path];
            continue;
        }
        [paths addObject:file.path.precomposedStringWithCanonicalMapping];
        [self compareFile:file to:&info];
    }
    for (NSString *path in [NSFileManager.defaultManager enumeratorAtPath:_package.payload]) {
        if (![paths containsObject:path.precomposedStringWithCanonicalMapping]) {
            [self add:@"BomMissingPayloadFile"
                       path:path
                  attribute:nil
                description:@"Path \"%@\" in Payload is missing from Bom", path];
        }
    }
}

- (void)compareFile:(BOMFile *)file to:(const struct stat *)info {
    if (S_ISLNK(file.mode) && S_ISLNK(info->st_mode)) {
        NSString *target = [NSFileManager.defaultManager
            destinationOfSymbolicLinkAtPath:[_package.payload stringByAppendingPathComponent:file.path]
                                      error:nil];
        if (![target isEqualToString:file.linkTarget]) {
            [self add:@"BomAttributeMismatch"
                       path:file.path
                  attribute:@"PKFileSymbolicLinkDestination"
                description:@"Path \"%@\" has symlink destination %@ in Bom, %@ in Payload", file.path,
                            file.linkTarget, target];
        }
        return;
    }
    const struct {
        bool checked;
        NSString *name;
        id expected, found;
    } attributes[] = {
        {true, NSFileType, file_type(file.mode), file_type(info->st_mode)},
        {_attributes.owner, NSFileOwnerAccountID, @(file.uid), @(info->st_uid)},
        {_attributes.owner, NSFileGroupOwnerAccountID, @(file.gid), @(info->st_gid)},
        {_attributes.permissions, NSFilePosixPermissions, @(file.mode & ALLPERMS), @(info->st_mode & ALLPERMS)},
    };
    for (size_t index = 0; index < sizeof(attributes) / sizeof(*attributes); ++index) {
        if (attributes[index].checked && ![attributes[index].expected isEqual:attributes[index].found]) {
            [self add:@"BomAttributeMismatch"
                       path:file.path
                  attribute:attributes[index].name
                description:@"Path \"%@\" has %@ value %@ in Bom, %@ in Payload", file.path, attributes[index].name,
                            attributes[index].expected, attributes[index].found];
        }
    }
}

- (void)checkBundles {
    NSMutableDictionary<NSString *, DiskBundle *> *undeclared = [NSMutableDictionary dictionary];
    for (DiskBundle *bundle in _package.bundles) {
        undeclared[bundle.path] = bundle;
    }
    NSMutableDictionary<NSString *, PKBundleComponent *> *declared = [NSMutableDictionary dictionary];
    for (PKBundleComponent *component in _package.components) {
        if (![component isKindOfClass:PKBundleComponent.class]) {
            continue;
        }
        NSString *path = component.bundlePath;
        if (declared[path]) {
            [self add:@"PackageInfoConflictingBundles"
                       path:path
                  attribute:nil
                description:@"Bundle at \"%@\" declared twice in PackageInfo (with identifiers \"%@\" and \"%@\")",
                            path, component.identifier, declared[path].identifier];
            continue;
        }
        declared[path] = component;
        DiskBundle *bundle = undeclared[path] ?: undeclared[[self resolvedPath:path] ?: @""];
        if (bundle) {
            [self compareBundle:component to:bundle];
            [undeclared removeObjectForKey:bundle.path];
        } else {
            [self checkIncompleteBundle:component];
        }
    }
    for (DiskBundle *bundle in undeclared.allValues) {
        DiskBundle *top = bundle;
        while (top.parent) {
            top = top.parent;
        }
        // An upgrade replaces a bundle with all that is in it.
        if (top != bundle && declared[top.path].overwriteAction == PKOverwriteActionUpgrade) {
            continue;
        }
        [self add:top == bundle ? @"PackageInfoMissingTopLevelBundle" : @"PackageInfoMissingBundle"
                   path:bundle.path
              attribute:nil
            description:@"Bundle at \"%@\" in Payload not declared in PackageInfo", bundle.path];
    }
}

- (NSString *)resolvedPath:(NSString *)path {
    char root[PATH_MAX], resolved[PATH_MAX];
    if (!_package.payload || !realpath(_package.payload.fileSystemRepresentation, root) ||
        !realpath([_package.payload stringByAppendingPathComponent:path].fileSystemRepresentation, resolved)) {
        return nil;
    }
    size_t length = strlen(root);
    return strncmp(resolved, root, length) == 0 && resolved[length] == '/' ? @(resolved + length + 1) : nil;
}

- (void)checkIncompleteBundle:(PKBundleComponent *)component {
    BOOL directory = NO;
    NSString *path = component.bundlePath;
    bool exists = _package.payload &&
                  [NSFileManager.defaultManager fileExistsAtPath:[_package.payload stringByAppendingPathComponent:path]
                                                     isDirectory:&directory];
    if (!exists || !directory) {
        [self add:@"PayloadMissingBundle"
                   path:path
              attribute:nil
            description:@"Bundle at \"%@\" declared in PackageInfo is missing from Payload", path];
    } else if (component.overwriteAction == PKOverwriteActionUpgrade) {
        [self add:@"PayloadInvalidUpgradeBundle"
                   path:path
              attribute:nil
            description:@"An incomplete bundle at \"%@\" in Payload is declared as an upgrade in PackageInfo; an "
                        @"upgrade bundle must be complete.",
                        path];
    }
}

- (void)compareBundle:(PKBundleComponent *)component to:(DiskBundle *)bundle {
    if (![bundle.identifier isEqualToString:component.identifier]) {
        [self add:@"PackageInfoIncorrectBundleIdentifier"
                   path:bundle.path
              attribute:nil
            description:@"Bundle at \"%@\" has identifier \"%@\" in PackageInfo, but \"%@\" in Payload", bundle.path,
                        component.identifier, bundle.identifier];
    }
    PKBundleComponentVersion *version = bundle.version;
    if ([version compare:component.bundleVersion] != NSOrderedSame) {
        [self add:@"PackageInfoIncorrectBundleVersion"
                   path:bundle.path
              attribute:nil
            description:@"Bundle at \"%@\" has version %@ in PackageInfo, but %@ in Payload", bundle.path,
                        version_text(component.bundleVersion), version_text(version)];
        return;
    }
    NSDictionary *info = bundle.info, *attributes = version.attributeDictionary;
    for (NSString *key in attributes) {
        if (info[key] && ![info[key] isEqual:attributes[key]]) {
            [self add:@"InconsistentVersionPlist"
                       path:bundle.path
                  attribute:nil
                description:@"Bundle at \"%@\" has inconsistent %@ values: \"%@\" in Info.plist, \"%@\" in "
                            @"version.plist. If a key is present in both version.plist and Info.plist, the values must match exactly.",
                            bundle.path, key, info[key], attributes[key]];
        }
    }
}

- (void)checkScripts {
    NSString *directory = [_package.directory stringByAppendingPathComponent:@"Scripts"];
    bool used = false;
    for (PKComponent *component in _package.components) {
        for (NSString *type in @[ @"preinstall", @"postinstall" ]) {
            PKScript *script = component.scripts[type];
            if (!script) {
                continue;
            }
            used = true;
            NSString *path = [directory stringByAppendingPathComponent:script.path];
            struct stat info;
            if (stat(path.fileSystemRepresentation, &info) != 0) {
                [self add:@"PackageInfoMissingScript"
                           path:script.path
                      attribute:nil
                    description:@"Script \"%@\" referenced by component \"%@\" not found", script.path,
                                component.identifier];
            } else {
                [self checkScript:path mode:info.st_mode];
            }
        }
    }
    if (!used && [NSFileManager.defaultManager fileExistsAtPath:directory]) {
        [self add:@"ScriptArchiveUnused"
                   path:nil
              attribute:nil
            description:@"Scripts archive is present but unused (no script references in PackageInfo)"];
    }
}

- (void)checkScript:(NSString *)path mode:(mode_t)mode {
    NSString *name = path.lastPathComponent;
    if (!(mode & S_IXUSR)) {
        [self add:@"ScriptBadPermissions"
                   path:path
              attribute:nil
            description:@"Script \"%@\" does not have executable bit set", name];
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    NSArray *architectures = CFBridgingRelease(CFBundleCopyExecutableArchitecturesForURL((__bridge CFURLRef)url));
    if (architectures.count) {
        return;
    }
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text) {
        [self add:@"ScriptNotExecutableOrText"
                   path:path
              attribute:nil
            description:@"Script \"%@\" is not a Mach-O executable and cannot be read as text", name];
        return;
    }
    if (![text hasPrefix:@"#!"]) {
        [self add:@"ScriptNoInterpreter"
                   path:path
              attribute:nil
            description:@"Script \"%@\" is missing the interpreter (#!) header", name];
        return;
    }
    NSScanner *scanner = [NSScanner scannerWithString:[text substringFromIndex:2]];
    scanner.charactersToBeSkipped = nil;
    [scanner scanCharactersFromSet:NSCharacterSet.whitespaceCharacterSet intoString:nil];
    NSString *interpreter;
    if (![scanner scanUpToCharactersFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet intoString:&interpreter]) {
        [self add:@"ScriptNoInterpreter"
                   path:path
              attribute:nil
            description:@"Script \"%@\" is missing the interpreter path in its #! header", name];
    } else if (![NSFileManager.defaultManager fileExistsAtPath:interpreter]) {
        [self add:@"ScriptBadInterpreter"
                   path:path
              attribute:nil
            description:@"Script \"%@\" references non-existant interpreter \"%@\" in its #! header", name,
                        interpreter];
    }
}

@end

static void check_reference(PackageReference *reference, NSString *directory, checked_attributes attributes,
                            NSMutableArray *errors) {
    if (!reference.location) {
        [errors addObject:product_error(@"PKProductCheckErrorPackageURLMissing", @"No package URL for pkg-ref \"%@\"",
                                        reference.identifier)];
        return;
    }
    if (!reference.path) {
        [errors addObject:product_error(@"PKProductCheckErrorPackageURLExternal",
                                        @"External package URL \"%@\" for pkg-ref \"%@\" is not allowed (expected "
                                        @"#name.pkg form)",
                                        reference.location, reference.identifier)];
        return;
    }
    NSString *path = [directory stringByAppendingPathComponent:reference.path];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        [errors addObject:product_error(@"PKProductCheckErrorInternalPackageURLNotFound",
                                        @"For package URL \"%@\" for pkg-ref \"%@\", no package found in product at "
                                        @"\"%@\"",
                                        reference.location, reference.identifier, reference.path)];
        return;
    }
    ExpandedPackage *package = [[ExpandedPackage alloc] initWithDirectory:path];
    if (!package) {
        [errors addObject:product_error(@"PKPackageCheckErrorBadArchive", @"Bad or missing PackageInfo in \"%@\"",
                                        path)];
        return;
    }
    [[[PackageCheck alloc] initWithPackage:package attributes:attributes errors:errors] run];
}

static void check_choice(Choice *choice, NSString *directory, checked_attributes attributes, NSMutableArray *errors) {
    for (PackageReference *reference in choice.packages) {
        check_reference(reference, directory, attributes, errors);
    }
    for (Choice *child in choice.children) {
        check_choice(child, directory, attributes, errors);
    }
}

static void find_applications(Choice *choice, NSString *directory, NSMutableArray<DiskBundle *> *applications) {
    for (Choice *child in choice.children) {
        find_applications(child, directory, applications);
    }
    for (PackageReference *reference in choice.packages) {
        if (!reference.path) {
            continue;
        }
        NSString *path = [directory stringByAppendingPathComponent:reference.path];
        for (DiskBundle *bundle in [[ExpandedPackage alloc] initWithDirectory:path].bundles) {
            if (!bundle.parent && bundle.path.pathExtension.length) {
                [applications addObject:bundle];
            }
        }
    }
}

// The App Store shows the version of the application that the product is named after.
static void check_localizations(NSString *directory, Distribution *distribution, NSMutableArray *errors) {
    NSMutableArray<DiskBundle *> *applications = [NSMutableArray array];
    find_applications(distribution.choices, directory, applications);
    NSString *identifier = [distribution attribute:@"id" ofElement:@"product"];
    DiskBundle *application = applications.firstObject;
    for (DiskBundle *bundle in applications) {
        if ([bundle.identifier isEqualToString:identifier]) {
            application = bundle;
            break;
        }
    }
    NSString *version = application.infoContent[@"CFBundleShortVersionString"];
    NSDictionary<NSString *, NSString *> *versions = application.localizedVersions;
    for (NSString *localization in versions) {
        if (version && ![versions[localization] isEqual:version]) {
            [errors addObject:product_error(@"InvalidVersionStringLocalization",
                                            @"CFBundleShortVersionString is localized for %@ as \"%@\", which differs "
                                            @"from Info.plist value of \"%@\". CFBundleShortVersionString must not be "
                                            @"localized, or must match Info.plist for all localizations.",
                                            localization, versions[localization], version)];
        }
    }
}

NSArray<NSDictionary *> *check_product(NSString *directory, Distribution *distribution, checked_attributes attributes) {
    if (!distribution.choices) {
        return @[ product_error(@"PKProductCheckErrorMissingChoicesOutline",
                                @"No choices defined for AppStore or default UI") ];
    }
    NSMutableArray *errors = [NSMutableArray array];
    check_choice(distribution.choices, directory, attributes, errors);
    check_localizations(directory, distribution, errors);
    return errors;
}
