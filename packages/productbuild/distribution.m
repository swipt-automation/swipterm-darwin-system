#import "productbuild.h"

@implementation Distribution {
    NSXMLDocument *_document;
    NSArray<NSString *> *_packagePaths;
    NSMutableArray<ProductComponent *> *_components;
}

static NSString *attribute(NSXMLElement *element, NSString *name) {
    return [element attributeForName:name].stringValue;
}

static void set_attribute(NSXMLElement *element, NSString *name, NSString *value) {
    NSXMLNode *attribute = [element attributeForName:name];
    if (attribute) {
        attribute.stringValue = value;
    } else {
        [element addAttribute:[NSXMLNode attributeWithName:name stringValue:value]];
    }
}

static NSString *trimmed_text(NSXMLElement *element) {
    NSMutableString *text = [NSMutableString string];
    for (NSXMLNode *node in element.children) {
        if (node.kind == NSXMLTextKind) {
            [text appendString:node.stringValue];
        }
    }
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static void collect_choices(NSXMLElement *element, NSMutableSet<NSString *> *choices) {
    for (NSXMLElement *line in [element elementsForName:@"line"]) {
        NSString *choice = attribute(line, @"choice");
        if (choice) {
            [choices addObject:choice];
        }
        collect_choices(line, choices);
    }
}

// The packages of the choices in the outline for the interface.
- (NSSet<NSString *> *)selectedPackages:(NSString *)interface {
    NSMutableSet<NSString *> *choices = [NSMutableSet set], *packages = [NSMutableSet set];
    for (NSXMLElement *outline in [_document.rootElement elementsForName:@"choices-outline"]) {
        NSString *name = attribute(outline, @"ui");
        if (name == interface || [name isEqualToString:interface]) {
            collect_choices(outline, choices);
        }
    }
    for (NSXMLElement *choice in [_document.rootElement elementsForName:@"choice"]) {
        if (![choices containsObject:attribute(choice, @"id") ?: @""]) {
            continue;
        }
        for (NSXMLElement *reference in [choice elementsForName:@"pkg-ref"]) {
            NSString *identifier = attribute(reference, @"id");
            if (identifier) {
                [packages addObject:identifier];
            }
        }
    }
    return packages;
}

// Of the path in a reference, only the name matters.
- (NSString *)findPackage:(NSString *)reference {
    NSString *path = [reference hasPrefix:@"file:"] ? [reference substringFromIndex:@"file:".length]
                     : [reference hasPrefix:@"#"]   ? [reference substringFromIndex:1]
                                                    : reference;
    path = path.stringByRemovingPercentEncoding ?: path;
    NSString *current = NSFileManager.defaultManager.currentDirectoryPath;
    for (NSString *directory in [@[ current ] arrayByAddingObjectsFromArray:_packagePaths]) {
        NSString *found = [directory stringByAppendingPathComponent:path.lastPathComponent];
        if ([NSFileManager.defaultManager fileExistsAtPath:found]) {
            return found;
        }
    }
    NSString *expected = path.isAbsolutePath ? path : [current stringByAppendingPathComponent:path];
    report(@"warning: No package found for distribution URL \"%@\"",
           [NSURL fileURLWithPath:expected.stringByStandardizingPath isDirectory:NO].absoluteString);
    return nil;
}

- (void)addBundlesOfComponent:(ProductComponent *)component identifier:(NSString *)identifier {
    NSXMLElement *target = nil;
    for (NSXMLElement *reference in [_document.rootElement elementsForName:@"pkg-ref"]) {
        if ([attribute(reference, @"id") isEqualToString:identifier] && !trimmed_text(reference).length) {
            target = reference;
            break;
        }
    }
    if (!target) {
        target = [NSXMLElement elementWithName:@"pkg-ref"];
        set_attribute(target, @"id", identifier);
        [_document.rootElement addChild:target];
    }
    for (NSXMLElement *old in [target elementsForName:@"bundle-version"]) {
        [old detach];
    }
    NSXMLElement *versions = [NSXMLElement elementWithName:@"bundle-version"];
    for (NSDictionary<NSString *, NSString *> *bundle in component.bundles) {
        NSXMLElement *element = [NSXMLElement elementWithName:@"bundle"];
        for (NSString *name in [bundle.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            set_attribute(element, name, bundle[name]);
        }
        [versions addChild:element];
    }
    [target addChild:versions];
}

- (void)addPackages:(NSSet<NSString *> *)identifiers {
    for (NSXMLElement *reference in [_document.rootElement elementsForName:@"pkg-ref"]) {
        NSString *identifier = attribute(reference, @"id"), *text = trimmed_text(reference);
        if (!text.length || !identifier || ![identifiers containsObject:identifier]) {
            continue;
        }
        NSString *path = [self findPackage:text];
        if (!path) {
            continue;
        }
        PackageComponent *component = [[PackageComponent alloc] initWithPath:path location:nil];
        [_components addObject:component];
        for (NSXMLNode *node in [reference.children copy]) {
            if (node.kind == NSXMLTextKind) {
                [node detach];
            }
        }
        [reference addChild:[NSXMLNode textWithStringValue:[@"#" stringByAppendingString:component.packageName]]];
        set_attribute(reference, @"version", component.packageVersion);
        set_attribute(reference, @"installKBytes", @(component.installSize).stringValue);
        set_attribute(reference, @"updateKBytes", @"0");
        [self addBundlesOfComponent:component identifier:identifier];
    }
}

// The product has all shown files in one folder.
- (void)collectResources {
    NSMutableArray<NSString *> *resources = [NSMutableArray array];
    for (NSString *name in
         @[ @"license", @"background", @"background-darkAqua", @"welcome", @"readme", @"conclusion" ]) {
        for (NSXMLElement *element in [_document.rootElement elementsForName:name]) {
            NSString *file = attribute(element, @"file");
            if (file.length) {
                [resources addObject:file];
                set_attribute(element, @"file", file.lastPathComponent);
            }
        }
    }
    _resources = resources;
}

- (instancetype)initWithPath:(NSString *)path
                 packagePaths:(NSArray<NSString *> *)packagePaths
                    interface:(NSString *)interface {
    self = [super init];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        fail(@"Specified distribution \"%@\" not found.", path);
    }
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    _document = data ? [[NSXMLDocument alloc] initWithData:data options:NSXMLNodePreserveCDATA error:&error] : nil;
    if (!_document) {
        fail(@"Could not read \"%@\". (%@)", path, error.localizedDescription);
    }
    if (![@[ @"installer-gui-script", @"installer-script" ] containsObject:_document.rootElement.name ?: @""]) {
        fail(@"Could not read \"%@\". (This document is not a valid distribution.)", path);
    }
    _packagePaths = packagePaths;
    _components = [NSMutableArray array];
    [self addPackages:[self selectedPackages:interface]];
    [self collectResources];
    return self;
}

- (NSData *)documentWithIdentifier:(NSString *)identifier version:(NSString *)version {
    if (identifier || version) {
        NSXMLElement *product = [_document.rootElement elementsForName:@"product"].firstObject;
        if (!product) {
            product = [NSXMLElement elementWithName:@"product"];
            [_document.rootElement addChild:product];
        }
        if (identifier) {
            set_attribute(product, @"id", identifier);
        }
        if (version) {
            set_attribute(product, @"version", version);
        }
    }
    _document.version = @"1.0";
    _document.characterEncoding = @"utf-8";
    _document.standalone = YES;
    return [_document XMLDataWithOptions:NSXMLNodePrettyPrint | NSXMLNodeCompactEmptyElement];
}

@end
