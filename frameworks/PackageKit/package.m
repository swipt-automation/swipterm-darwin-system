#import "PackageKit.h"

NSString *relative_path(NSString *path) {
    if ([path isEqualToString:@"."] || [path hasPrefix:@"./"]) {
        path = [path substringFromIndex:1];
    }
    return [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
}

@implementation PKScript
@end

@implementation PKComponent

- (instancetype)initWithIdentifier:(NSString *)identifier {
    if ((self = [super init])) {
        _identifier = [identifier copy];
        _scripts = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ <id=%@>", super.description, _identifier];
}

@end

@implementation PKBundleComponent

- (instancetype)initWithIdentifier:(NSString *)identifier
                 versionAttributes:(NSDictionary *)attributes
                        bundlePath:(NSString *)path {
    if ((self = [super initWithIdentifier:identifier])) {
        _bundlePath = [path copy];
        _bundleVersion = [[PKBundleComponentVersion alloc] initWithAttributes:attributes forOnDiskComponent:NO];
    }
    return self;
}

- (NSString *)bundleName {
    return _bundlePath.lastPathComponent;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ <path=%@, version=%@>", super.description, _bundlePath, _bundleVersion];
}

@end

static NSString *bundle_identifier(NSDictionary<NSString *, NSString *> *attributes) {
    return attributes[@"CFBundleIdentifier"] ?: attributes[@"id"];
}

static NSDictionary<NSString *, NSString *> *element_attributes(NSXMLElement *element) {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    for (NSXMLNode *attribute in element.attributes) {
        attributes[attribute.name] = attribute.stringValue;
    }
    return attributes;
}

@implementation PKPackageInfo {
    NSXMLElement *_root;
}

- (instancetype)initWithData:(NSData *)data {
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithData:data
                                                          options:NSXMLNodeLoadExternalEntitiesNever
                                                            error:nil];
    if (![document.rootElement.name isEqualToString:@"pkg-info"]) {
        return nil;
    }
    if ((self = [super init])) {
        _root = document.rootElement;
    }
    return self;
}

- (NSString *)valueOfAttribute:(NSString *)name {
    return [_root attributeForName:name].stringValue;
}

- (NSXMLElement *)lastElement:(NSString *)name {
    return [_root elementsForName:name].lastObject;
}

- (NSString *)identifier {
    return [self valueOfAttribute:@"identifier"];
}

- (NSString *)version {
    return [self valueOfAttribute:@"version"];
}

- (NSNumber *)formatVersion {
    return @([self valueOfAttribute:@"format-version"].intValue);
}

- (int)authLevel {
    return [@{@"admin" : @1, @"root" : @2}[[self valueOfAttribute:@"auth"] ?: @""] intValue];
}

- (NSString *)installLocation {
    return [self valueOfAttribute:@"install-location"];
}

- (NSString *)systemVolumeGroupInstallLocation {
    return [self valueOfAttribute:@"system-volume-group-install-location"];
}

- (NSString *)minimumSystemVersion {
    return [self valueOfAttribute:@"minimumSystemVersion"];
}

- (NSString *)contentType {
    return [self valueOfAttribute:@"content-type"];
}

- (BOOL)requiresDistributionCheck {
    return [self valueOfAttribute:@"requires-distribution-check"].boolValue;
}

- (uint64_t)payloadInstallSize {
    return (uint64_t)[[self lastElement:@"payload"] attributeForName:@"installKBytes"].stringValue.longLongValue << 10;
}

- (NSArray<NSString *> *)groups {
    return [[[self lastElement:@"groups"] elementsForName:@"group"] valueForKey:@"stringValue"] ?: @[];
}

- (NSString *)generatorVersion {
    return [self valueOfAttribute:@"generator-version"];
}

- (NSNumber *)useHFSPlusCompression {
    NSString *value = [self valueOfAttribute:@"useHFSPlusCompression"];
    return value ? @(value.boolValue) : nil;
}

- (BOOL)preserveExtAttrs {
    return [self valueOfAttribute:@"preserve-xattr"].boolValue;
}

- (BOOL)preserveACLs {
    return [self valueOfAttribute:@"preserve-acl"].boolValue;
}

- (NSString *)payloadExternalRoot {
    return [[self lastElement:@"payload"] attributeForName:@"external-root"].stringValue;
}

- (NSString *)looseComponentIdentifier {
    return [@"UnbundledPathsForPackage-" stringByAppendingString:self.identifier];
}

// Several elements can describe one bundle. A bundle in another one has a path relative to it.
- (void)collectBundleElements:(NSArray<NSXMLElement *> *)elements
                       within:(NSString *)parent
                       byPath:(NSMutableDictionary<NSString *, NSMutableDictionary *> *)byPath
                 byIdentifier:(NSMutableDictionary<NSString *, NSMutableDictionary *> *)byIdentifier {
    for (NSXMLElement *element in elements) {
        NSMutableDictionary *attributes = [element_attributes(element) mutableCopy];
        NSString *resolvedPath = nil;
        if (attributes[@"path"]) {
            NSString *path = relative_path(attributes[@"path"]);
            resolvedPath = parent ? [parent stringByAppendingPathComponent:path] : path;
            attributes[@"path"] = resolvedPath;
        }
        NSString *identifier = bundle_identifier(attributes);
        if (resolvedPath) {
            if (byPath[resolvedPath]) {
                [byPath[resolvedPath] addEntriesFromDictionary:attributes];
            } else {
                byPath[resolvedPath] = attributes;
            }
        } else if (identifier && ![identifier isEqualToString:@"*"]) {
            if (byIdentifier[identifier]) {
                [byIdentifier[identifier] addEntriesFromDictionary:attributes];
            } else {
                byIdentifier[identifier] = attributes;
            }
        }
        [self collectBundleElements:[element elementsForName:@"bundle"]
                             within:resolvedPath ?: parent
                             byPath:byPath
                       byIdentifier:byIdentifier];
    }
}

- (void)applyDirectiveElements:(NSArray<NSXMLElement *> *)elements
                        within:(NSString *)parent
                  toComponents:(NSArray<PKBundleComponent *> *)components
                        action:(void (^)(PKBundleComponent *component))action {
    for (NSXMLElement *element in elements) {
        NSDictionary<NSString *, NSString *> *attributes = element_attributes(element);
        NSString *identifier = bundle_identifier(attributes);
        NSString *resolvedPath = nil;
        if (attributes[@"path"]) {
            NSString *path = relative_path(attributes[@"path"]);
            resolvedPath = parent ? [parent stringByAppendingPathComponent:path] : path;
        }
        if ([identifier isEqualToString:@"*"]) {
            for (PKBundleComponent *component in components) {
                action(component);
            }
        } else {
            for (PKBundleComponent *component in components) {
                BOOL matches = resolvedPath ? [component.bundlePath isEqualToString:resolvedPath]
                                            : (identifier && [component.identifier isEqualToString:identifier]);
                if (matches) {
                    action(component);
                }
            }
        }
        [self applyDirectiveElements:[element elementsForName:@"bundle"]
                              within:resolvedPath ?: parent
                        toComponents:components
                              action:action];
    }
}

- (void)applyDirective:(NSString *)name
          toComponents:(NSArray<PKBundleComponent *> *)components
                action:(void (^)(PKBundleComponent *component))action {
    [self applyDirectiveElements:[[self lastElement:name] elementsForName:@"bundle"]
                          within:nil
                    toComponents:components
                          action:action];
}

- (NSArray<PKComponent *> *)componentsForPackage:(PKPackage *)package {
    NSMutableArray<NSXMLElement *> *elements = [[_root elementsForName:@"bundle"] mutableCopy];
    for (NSString *directive in @[
             @"bundle-version", @"relocate", @"strict-identifier", @"upgrade-bundle", @"update-bundle",
             @"atomic-update-bundle"
         ]) {
        [elements addObjectsFromArray:[[self lastElement:directive] elementsForName:@"bundle"]];
    }
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byPath = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byIdentifier = [NSMutableDictionary dictionary];
    [self collectBundleElements:elements within:nil byPath:byPath byIdentifier:byIdentifier];

    NSMutableArray<PKBundleComponent *> *bundleComponents = [NSMutableArray array];
    [byPath enumerateKeysAndObjectsUsingBlock:^(NSString *path, NSDictionary *attributes, BOOL *stop) {
        (void)stop;
        NSString *identifier = bundle_identifier(attributes);
        if (!identifier) {
            return;
        }
        NSMutableDictionary *merged = [NSMutableDictionary dictionary];
        if (byIdentifier[identifier]) {
            [merged addEntriesFromDictionary:byIdentifier[identifier]];
        }
        [merged addEntriesFromDictionary:attributes];
        [bundleComponents addObject:[[PKBundleComponent alloc] initWithIdentifier:identifier
                                                                versionAttributes:merged
                                                                       bundlePath:path]];
    }];
    [self applyDirective:@"bundle-version"
            toComponents:bundleComponents
                  action:^(PKBundleComponent *component) { component.versionChecked = YES; }];
    [self applyDirective:@"relocate"
            toComponents:bundleComponents
                  action:^(PKBundleComponent *component) { component.relocatable = YES; }];
    [self applyDirective:@"strict-identifier"
            toComponents:bundleComponents
                  action:^(PKBundleComponent *component) { component.strictIdentifier = YES; }];
    [self applyDirective:@"upgrade-bundle"
            toComponents:bundleComponents
                  action:^(PKBundleComponent *component) { component.overwriteAction = PKOverwriteActionUpgrade; }];
    [self applyDirective:@"update-bundle"
            toComponents:bundleComponents
                  action:^(PKBundleComponent *component) { component.overwriteAction = PKOverwriteActionUpdate; }];
    [self applyDirective:@"atomic-update-bundle"
            toComponents:bundleComponents
                  action:^(PKBundleComponent *component) {
                      component.overwriteAction = PKOverwriteActionAtomicUpdate;
                  }];

    NSMutableArray<PKComponent *> *components = [bundleComponents mutableCopy];
    PKComponent *looseComponent = [[PKComponent alloc] initWithIdentifier:self.looseComponentIdentifier];
    [components addObject:looseComponent];
    for (NSXMLElement *element in [self lastElement:@"scripts"].children) {
        NSDictionary<NSString *, NSString *> *attributes =
            element.kind == NSXMLElementKind ? element_attributes(element) : nil;
        if (attributes[@"file"].length) {
            PKScript *script = [PKScript new];
            script.path = attributes[@"file"];
            script.timeout = attributes[@"timeout"].integerValue;
            NSString *identifier = attributes[@"component-id"];
            if (identifier.length) {
                for (PKComponent *component in components) {
                    if ([component.identifier isEqualToString:identifier]) {
                        component.scripts[element.name] = script;
                    }
                }
            } else {
                looseComponent.scripts[element.name] = script;
            }
        }
    }
    for (PKComponent *component in components) {
        component.package = package;
    }
    return components;
}

- (NSArray<NSString *> *)retainedPaths {
    NSMutableArray *paths = [NSMutableArray array];
    for (NSXMLElement *element in [[self lastElement:@"dont-obsolete"] elementsForName:@"file"]) {
        NSString *path = [element attributeForName:@"path"].stringValue;
        if (path) {
            [paths addObject:relative_path(path)];
        }
    }
    return paths;
}

@end

@implementation PKPackage {
    NSURL *_url;
    // Where the package is in the archive, which can hold several.
    NSString *_directory;
    NSArray<PKComponent *> *_components;
    PKComponent *_looseComponent;
}

+ (instancetype)packageWithPath:(NSString *)path {
    return [self packageWithPath:path options:nil];
}

+ (instancetype)packageWithPath:(NSString *)path options:(NSDictionary *)options {
    return [self packageWithURL:[NSURL fileURLWithPath:path.stringByStandardizingPath] options:options];
}

+ (instancetype)packageWithURL:(NSURL *)url {
    return [self packageWithURL:url options:nil];
}

+ (instancetype)packageWithURL:(NSURL *)url options:(NSDictionary *)options {
    return [[self alloc] initWithURL:url options:options];
}

- (instancetype)initWithURL:(NSURL *)url options:(NSDictionary *)options {
    (void)options;
    if ((self = [super init])) {
        _url = [url copy];
        _directory = url.fragment.stringByRemovingPercentEncoding ?: @"";
        _fileURL = [NSURL fileURLWithPath:url.path];
        _archive = xar_open(_fileURL.fileSystemRepresentation, READ);
        NSData *info = _archive ? [self contentOfMember:@"PackageInfo"] : nil;
        _packageInfo = info ? [[PKPackageInfo alloc] initWithData:info] : nil;
        if (!_packageInfo.identifier.length || _packageInfo.formatVersion.intValue > 2) {
            return nil;
        }
        _components = [_packageInfo componentsForPackage:self];
        _looseComponent = [self componentForIdentifier:_packageInfo.looseComponentIdentifier];
    }
    return self;
}

- (void)dealloc {
    if (_archive) {
        xar_close(_archive);
    }
}

- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    return self;
}

- (BOOL)isEqual:(id)other {
    return [other isKindOfClass:PKPackage.class] && [((PKPackage *)other)->_url isEqual:_url];
}

- (NSUInteger)hash {
    return _url.hash;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ <id=%@, version=%@, url=%@>", super.description, self.packageIdentifier,
                                      self.packageVersion, _url];
}

- (NSString *)packageIdentifier {
    return _packageInfo.identifier;
}

- (NSString *)packageVersion {
    return _packageInfo.version;
}

- (NSArray<PKComponent *> *)components {
    return _components;
}

- (PKComponent *)componentForIdentifier:(NSString *)identifier {
    for (PKComponent *component in _components) {
        if ([component.identifier isEqualToString:identifier]) {
            return component;
        }
    }
    return nil;
}

- (PKComponent *)looseComponent {
    return _looseComponent;
}

- (void)enumerateBundleComponentsUsingBlock:(void (^)(PKBundleComponent *, PKBundleComponent *, BOOL *))block {
    NSMutableArray<PKBundleComponent *> *bundles = [NSMutableArray array];
    for (PKComponent *component in _components) {
        if ([component isKindOfClass:PKBundleComponent.class]) {
            [bundles addObject:(PKBundleComponent *)component];
        }
    }
    [bundles sortUsingComparator:^(PKBundleComponent *first, PKBundleComponent *second) {
        return [first.bundlePath compare:second.bundlePath];
    }];
    NSMutableDictionary<NSString *, PKBundleComponent *> *enumerated = [NSMutableDictionary dictionary];
    for (PKBundleComponent *component in bundles) {
        PKBundleComponent *parent = nil;
        NSString *path = component.bundlePath.stringByDeletingLastPathComponent;
        while (!parent && path.length) {
            parent = enumerated[path];
            path = path.stringByDeletingLastPathComponent;
        }
        BOOL stop = NO;
        block(component, parent, &stop);
        if (stop) {
            break;
        }
        enumerated[component.bundlePath] = component;
    }
}

- (xar_file_t)findMember:(NSString *)name {
    return archive_find(_archive, [_directory stringByAppendingPathComponent:name].fileSystemRepresentation);
}

- (NSData *)contentOfMember:(NSString *)name {
    xar_file_t file = [self findMember:name];
    char *bytes = NULL;
    size_t size;
    if (!file || xar_extract_tobuffersz(_archive, file, &bytes, &size) != 0 || !bytes) {
        return nil;
    }
    return [NSData dataWithBytesNoCopy:bytes length:size];
}

- (NSData *)BOMData {
    return [self contentOfMember:@"Bom"];
}

- (payload *)openMember:(NSString *)name {
    xar_file_t file = [self findMember:name];
    return file ? payload_open(_archive, file) : NULL;
}

- (uint64_t)sizeOfMember:(NSString *)name {
    xar_file_t file = [self findMember:name];
    const char *size;
    return file && xar_prop_get(file, "data/size", &size) == 0 && size ? strtoull(size, NULL, 10) : 0;
}

@end
