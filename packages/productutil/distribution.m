#import "productutil.h"

static NSString *trim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *attribute(NSXMLElement *element, NSString *name) {
    return [element attributeForName:name].stringValue;
}

@implementation PackageReference

- (instancetype)initWithIdentifier:(NSString *)identifier elements:(NSArray<NSXMLElement *> *)elements {
    self = [super init];
    _identifier = identifier;
    NSMutableSet *bundles = [NSMutableSet set];
    for (NSXMLElement *element in elements) {
        NSString *location = trim(element.stringValue);
        if (location.length) {
            _location = [location hasPrefix:@"file:."] ? [location substringFromIndex:5] : location;
        }
        for (NSXMLElement *search in [element elementsForName:@"relocate"]) {
            if (!attribute(search, @"search-id")) {
                continue;
            }
            for (NSXMLElement *bundle in [search elementsForName:@"bundle"]) {
                NSString *located = attribute(bundle, @"id");
                if (located) {
                    [bundles addObject:located];
                }
            }
        }
    }
    _locatedBundles = bundles;
    return self;
}

- (NSString *)path {
    if (![_location hasPrefix:@"#"]) {
        return nil;
    }
    NSString *fragment = [_location substringFromIndex:1];
    return fragment.stringByRemovingPercentEncoding ?: fragment;
}

@end

@implementation Choice

- (instancetype)initWithChildren:(NSArray<Choice *> *)children
                        packages:(NSArray<PackageReference *> *)packages
                  customLocation:(NSString *)customLocation {
    self = [super init];
    _children = children;
    _packages = packages;
    _customLocation = customLocation;
    return self;
}

@end

@implementation Distribution {
    NSXMLElement *_root;
    NSMutableDictionary<NSString *, NSMutableArray<NSXMLElement *> *> *_references;
}

- (instancetype)initWithData:(NSData *)data {
    NSXMLDocument *document = data ? [[NSXMLDocument alloc] initWithData:data
                                                                 options:NSXMLNodeLoadExternalEntitiesNever
                                                                   error:nil]
                                   : nil;
    NSXMLElement *root = document.rootElement;
    if (![@[ @"installer-gui-script", @"installer-script" ] containsObject:root.name ?: @""] ||
        attribute(root, @"minSpecVersion").doubleValue > 4.1) {
        return nil;
    }
    self = [super init];
    _root = root;
    _references = [NSMutableDictionary dictionary];
    for (NSXMLElement *element in root.children) {
        if ([element.name isEqualToString:@"pkg-ref"]) {
            [self addReference:element];
        } else if ([element.name isEqualToString:@"choice"]) {
            for (NSXMLElement *reference in [element elementsForName:@"pkg-ref"]) {
                [self addReference:reference];
            }
        }
    }
    _choices = [self choiceForInterface:@"AppStore"] ?: [self choiceForInterface:nil];
    return self;
}

- (void)addReference:(NSXMLElement *)element {
    NSString *identifier = attribute(element, @"id");
    if (!identifier) {
        return;
    }
    if (!_references[identifier]) {
        _references[identifier] = [NSMutableArray array];
    }
    [_references[identifier] addObject:element];
}

- (NSArray<NSXMLElement *> *)choiceElements:(NSString *)identifier {
    NSMutableArray *elements = [NSMutableArray array];
    for (NSXMLElement *element in [_root elementsForName:@"choice"]) {
        if (identifier && [attribute(element, @"id") isEqualToString:identifier]) {
            [elements addObject:element];
        }
    }
    return elements;
}

- (Choice *)choiceForInterface:(NSString *)interface {
    for (NSXMLElement *outline in [_root elementsForName:@"choices-outline"]) {
        NSString *name = attribute(outline, @"ui");
        if (interface ? [name isEqualToString:interface] : !name) {
            return [self choiceWithReference:outline elements:@[]];
        }
    }
    return nil;
}

// An outline, or a line of one, contains lines for its children.
- (Choice *)choiceWithReference:(NSXMLElement *)reference elements:(NSArray<NSXMLElement *> *)elements {
    NSMutableArray<Choice *> *children = [NSMutableArray array];
    for (NSXMLElement *line in [reference elementsForName:@"line"]) {
        NSArray *choice = [self choiceElements:attribute(line, @"choice")];
        if (!choice.count) {
            return nil;
        }
        Choice *child = [self choiceWithReference:line elements:choice];
        if (child) {
            [children addObject:child];
        }
    }
    NSMutableOrderedSet<NSString *> *identifiers = [NSMutableOrderedSet orderedSet];
    NSString *location = nil;
    for (NSXMLElement *element in elements) {
        location = attribute(element, @"customLocation") ?: location;
        for (NSXMLElement *package in [element elementsForName:@"pkg-ref"]) {
            NSString *identifier = attribute(package, @"id");
            if (identifier) {
                [identifiers addObject:identifier];
            }
        }
    }
    NSMutableArray<PackageReference *> *packages = [NSMutableArray array];
    for (NSString *identifier in identifiers) {
        [packages addObject:[[PackageReference alloc] initWithIdentifier:identifier elements:_references[identifier]]];
    }
    return [[Choice alloc] initWithChildren:children packages:packages customLocation:location];
}

- (NSXMLElement *)elementAtPath:(NSString *)path {
    NSXMLElement *element = _root;
    for (NSString *name in [path componentsSeparatedByString:@"/"]) {
        element = [element elementsForName:name].lastObject;
    }
    return element;
}

- (NSDictionary<NSString *, NSString *> *)attributesOfElements:(NSString *)name {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    for (NSXMLElement *element in [_root elementsForName:name]) {
        for (NSXMLNode *node in element.attributes) {
            attributes[node.name] = node.stringValue;
        }
    }
    return attributes;
}

- (NSString *)attribute:(NSString *)name ofElement:(NSString *)path {
    return attribute([self elementAtPath:path], name);
}

- (NSString *)title {
    return [self elementAtPath:@"title"].stringValue;
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)systemVersions {
    NSMutableArray *versions = [NSMutableArray array];
    NSXMLElement *allowed = [self elementAtPath:@"volume-check/allowed-os-versions"];
    for (NSXMLElement *element in [allowed elementsForName:@"os-version"]) {
        NSMutableDictionary *version = [NSMutableDictionary dictionary];
        // A version without a lower limit has no other either.
        if ((version[@"min"] = attribute(element, @"min"))) {
            version[@"before"] = attribute(element, @"before");
        }
        [versions addObject:version];
    }
    return versions;
}

@end
