#include <mach-o/loader.h>
#import "productbuild.h"
#import "xml.h"

typedef NS_ENUM(NSInteger, DefinitionType) { TypeArray, TypeNumber, TypeText, TypePredicate };

static const struct {
    __unsafe_unretained NSString *key;
    DefinitionType type;
} definition_types[] = {
    {@"arch", TypeArray},
    {@"os", TypeArray},
    {@"ram", TypeNumber},
    {@"bundle", TypeArray},
    {@"all-bundles", TypeNumber},
    {@"gl-renderer", TypePredicate},
    {@"cl-device", TypePredicate},
    {@"metal-device", TypePredicate},
    {@"single-graphics-device", TypeNumber},
    {@"sysctl-requirements", TypePredicate},
};

static bool is_dictionary(id object) {
    return [object isKindOfClass:NSDictionary.class];
}

static bool is_array(id object) {
    return [object isKindOfClass:NSArray.class];
}

static bool is_text(id object) {
    return [object isKindOfClass:NSString.class];
}

static bool is_number(id object) {
    return [object isKindOfClass:NSNumber.class];
}

static NSString *unknown_key(NSDictionary *dictionary, NSArray<NSString *> *known) {
    for (NSString *key in dictionary) {
        if (![known containsObject:key]) {
            return key;
        }
    }
    return nil;
}

static NSString *read_system_versions(id versions, NSMutableDictionary *definition) {
    if (!is_array(versions) && !is_dictionary(versions)) {
        return @"OS requirement must be an array or dictionary";
    }
    if (is_dictionary(versions)) {
        versions = is_array(versions[@"macos"]) ? versions[@"macos"] : @[];
    }
    NSMutableArray<NSString *> *minimums = [NSMutableArray array];
    for (NSString *version in versions) {
        if (!is_text(version)) {
            return @"OS version must be a string";
        }
        NSString *minimum = version;
        while ([minimum hasSuffix:@"."]) {
            minimum = [minimum substringToIndex:minimum.length - 1];
        }
        if (!minimum.length) {
            return @"OS version string cannot be empty";
        }
        [minimums addObject:minimum];
    }
    if (minimums.count) {
        definition[@"os"] = minimums;
    }
    return nil;
}

static NSString *read_architectures(NSArray *architectures, NSMutableDictionary *definition) {
    if (!is_array(architectures)) {
        return @"Arch requirement must be an array";
    }
    for (id architecture in architectures) {
        if (!is_text(architecture)) {
            return @"Arch array entries must be strings";
        }
    }
    if (architectures.count) {
        definition[@"arch"] = architectures;
    }
    return nil;
}

static NSString *read_hardware(NSDictionary *hardware, NSMutableDictionary *definition) {
    if (!is_dictionary(hardware)) {
        return @"Hardware requirement must be a dictionary";
    }
    NSString *unknown = unknown_key(hardware, @[ @"MinimumRAMGB", @"MetalFeatureSets", @"MetalArgumentBuffersTier" ]);
    if (unknown) {
        return [NSString stringWithFormat:@"Unknown Hardware requirement key: %@", unknown];
    }
    id memory = hardware[@"MinimumRAMGB"], sets = hardware[@"MetalFeatureSets"];
    id tier = hardware[@"MetalArgumentBuffersTier"];
    if (memory && !is_number(memory)) {
        return @"Hardware.MinimumRAM must be a number";
    }
    definition[@"ram"] = memory;
    NSMutableArray<NSString *> *conditions = [NSMutableArray array];
    if (sets && !is_array(sets)) {
        return @"Hardware.MetalFeatureSets must be an array";
    }
    if ([sets count]) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSString *set in sets) {
            if (!is_text(set)) {
                return @"Hardware.MetalFeatureSets array entries must be strings";
            }
            [names addObject:[NSString stringWithFormat:@"'%@'", [set stringByReplacingOccurrencesOfString:@"'"
                                                                                                withString:@"\\'"]]];
        }
        [conditions addObject:[NSString stringWithFormat:@"ANY supportedFeatureSets IN {%@}",
                                                         [names componentsJoinedByString:@", "]]];
    }
    if (tier) {
        if (!is_number(tier)) {
            return @"Hardware.MetalArgumentBuffersTier must be a number";
        }
        [conditions addObject:[NSString stringWithFormat:@"argumentBuffersTier >= %@", tier]];
    }
    if (conditions.count) {
        definition[@"metal-device"] = [conditions componentsJoinedByString:@" AND "];
    }
    return nil;
}

static NSString *read_capabilities(id capabilities, bool architectures_known, NSMutableDictionary *definition) {
    if (!is_array(capabilities) && !is_dictionary(capabilities)) {
        return @"RequiredDeviceCapabilities must be an array or dictionary";
    }
    NSMutableArray<NSString *> *architectures = [NSMutableArray array];
    for (NSString *architecture in @[ @"arm64", @"x86_64" ]) {
        id required = is_dictionary(capabilities) ? capabilities[architecture] : nil;
        if (is_array(capabilities) ? [capabilities containsObject:architecture]
                                   : is_number(required) && [required boolValue]) {
            [architectures addObject:architecture];
        }
    }
    if (architectures.count && !architectures_known) {
        definition[@"arch"] = architectures;
    }
    return nil;
}

static NSString *read_eligibility(NSDictionary *eligibility) {
    if (!is_dictionary(eligibility)) {
        return @"Eligibility requirement must be a dictionary";
    }
    for (id key in eligibility) {
        if (!is_number(eligibility[key])) {
            return @"Eligibility entries must be string:boolean or number:number pairs";
        }
    }
    return nil;
}

// Turns the requirements that a bundle declares into the form that they have in a product definition. Returns the
// reason of a failure.
static NSString *read_requirements(NSDictionary *requirements, NSMutableDictionary *definition) {
    if (!is_dictionary(requirements)) {
        return @"LSCompatibilityRequirements must be a dictionary";
    }
    NSString *unknown = unknown_key(
        requirements, @[ @"OS", @"Architectures", @"Hardware", @"RequiredDeviceCapabilities", @"Eligibility" ]);
    if (unknown) {
        return [NSString stringWithFormat:@"Unknown LSCompatibilityRequirements key: %@", unknown];
    }
    id versions = requirements[@"OS"], architectures = requirements[@"Architectures"];
    id hardware = requirements[@"Hardware"], capabilities = requirements[@"RequiredDeviceCapabilities"];
    id eligibility = requirements[@"Eligibility"];
    NSString *reason = versions ? read_system_versions(versions, definition) : nil;
    reason = reason ?: architectures ? read_architectures(architectures, definition) : nil;
    reason = reason ?: hardware ? read_hardware(hardware, definition) : nil;
    reason = reason ?: capabilities ? read_capabilities(capabilities, architectures, definition) : nil;
    return reason ?: eligibility ? read_eligibility(eligibility) : nil;
}

static NSComparisonResult compare_versions(NSString *left, NSString *right) {
    return [left compare:right options:NSNumericSearch];
}

@implementation Product {
    NSMutableArray<ProductComponent *> *_components;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_localizations;
    // The bundle that the product is about, if any.
    BundleComponent *_primary;
    bool _segments;
    // The requirements with the keys of a product definition.
    NSMutableDictionary *_requirements;
    NSArray<NSDictionary<NSString *, NSString *> *> *_systemVersionRanges;
}

- (instancetype)init {
    self = [super init];
    _components = [NSMutableArray array];
    _localizations = [NSMutableDictionary dictionary];
    _requirements = [NSMutableDictionary dictionary];
    return self;
}

- (NSString *)applyRequirements:(NSDictionary *)definition {
    for (size_t index = 0; index < sizeof(definition_types) / sizeof(*definition_types); ++index) {
        NSString *key = definition_types[index].key;
        id value = definition[key];
        if (!value) {
            continue;
        }
        DefinitionType type = definition_types[index].type;
        if (!(type == TypeArray ? is_array(value) : type == TypeNumber ? is_number(value) : is_text(value))) {
            return [NSString stringWithFormat:@"Unexpected value for key %@", key];
        }
        if (type == TypePredicate) {
            @try {
                value = [NSPredicate predicateWithFormat:value argumentArray:nil].predicateFormat;
            } @catch (NSException *) {
                return [NSString stringWithFormat:@"Invalid predicate string for key %@", key];
            }
        }
        _requirements[key] = value;
    }
    return nil;
}

- (void)addTextsOfComponent:(BundleComponent *)component {
    for (NSString *localization in component.bundle.localizations) {
        NSString *path = [component.bundle pathForResource:@"InfoPlist"
                                                    ofType:@"strings"
                                               inDirectory:nil
                                           forLocalization:localization];
        NSDictionary *strings = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
        if (!strings) {
            continue;
        }
        NSMutableDictionary *texts = _localizations[localization] ?: [NSMutableDictionary dictionary];
        _localizations[localization] = texts;
        if (component.name) {
            [texts setValue:strings[@"CFBundleDisplayName"] ?: strings[@"CFBundleName"] forKey:component.name];
        }
        for (NSString *key in @[
                 @"RequiredBundlesDescription", @"RequiredGraphicsHardwareDescription",
                 @"RequiredHardwarePropertiesDescription"
             ]) {
            [texts setValue:strings[key] ?: texts[key] forKey:key];
        }
    }
}

- (BundleComponent *)addComponentAtPath:(NSString *)path location:(NSString *)location {
    BOOL directory;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] || !directory) {
        fail(@"The component at \"%@\" does not exist or is not a directory.", path);
    }
    BundleComponent *component = [[BundleComponent alloc] initWithPath:path location:location];
    if (!component.identifier) {
        fail(@"The component at \"%@\" is not a bundle.", path);
    }
    for (ProductComponent *other in _components) {
        if ([other.identifier isEqualToString:component.identifier]) {
            fail(@"The bundle at \"%@\" has bundle identifier \"%@\", which is not unique for this product.", path,
                 component.identifier);
        }
    }
    id requirements = component.bundle.infoDictionary[@"LSCompatibilityRequirements"];
    if (requirements) {
        NSMutableDictionary *definition = [NSMutableDictionary dictionary];
        NSString *reason = read_requirements(requirements, definition) ?: [self applyRequirements:definition];
        if (reason) {
            fail(@"The bundle at \"%@\" with bundle identifier \"%@\", failed to synthesize its requirements. (%@)",
                 path, component.identifier, reason);
        }
    }
    [self addTextsOfComponent:component];
    [_components addObject:component];
    if (!_primary || [_primary.path hasPrefix:component.path]) {
        _primary = component;
    }
    return component;
}

- (void)addComponent:(ProductComponent *)component {
    for (ProductComponent *other in _components) {
        if ([other.identifier isEqualToString:component.identifier]) {
            report(@"warning: multiple packages with identifier \"%@\"", component.identifier);
            break;
        }
    }
    [_components addObject:component];
}

- (void)requireSegments {
    _segments = true;
}

- (void)applyDefinition:(NSDictionary *)definition {
    NSString *reason = [self applyRequirements:definition];
    if (reason) {
        fail(@"%@", reason);
    }
    NSDictionary *locations = definition[@"install-location"];
    if (locations && !is_dictionary(locations)) {
        fail(@"Unexpected value for key install-location");
    }
    if (definition[@"home"] && !is_number(definition[@"home"])) {
        fail(@"Unexpected value for key home");
    }
    [_requirements setValue:locations forKey:@"install-location"];
    [_requirements setValue:definition[@"home"] forKey:@"home"];
}

// The first release of the system that can check a requirement on the hardware.
- (NSString *)oldestCapableSystemVersion {
    return _requirements[@"metal-device"]          ? @"10.14.4"
           : _requirements[@"sysctl-requirements"] ? @"10.10"
           : _requirements[@"cl-device"]           ? @"10.7"
           : _requirements[@"gl-renderer"]         ? @"10.6.8"
                                                   : nil;
}

- (bool)requiresGraphics {
    return _requirements[@"metal-device"] || _requirements[@"cl-device"] || _requirements[@"gl-renderer"];
}

- (NSArray<NSString *> *)minimumSystemVersions {
    NSMutableOrderedSet<NSString *> *versions =
        [NSMutableOrderedSet orderedSetWithArray:_requirements[@"os"] ?: @[]];
    NSDictionary *info = _primary.bundle.infoDictionary;
    NSString *minimum = info[@"LSMinimumSystemVersion"];
    if (!minimum) {
        minimum = [[info[@"LSMinimumSystemVersionByArchitecture"] allValues]
                      sortedArrayUsingComparator:^(NSString *left, NSString *right) {
                          return compare_versions(left, right);
                      }]
                      .lastObject;
    }
    if (minimum) {
        [versions addObject:minimum];
    }
    NSString *oldest = [self oldestCapableSystemVersion];
    if (oldest) {
        bool replaces = [oldest isEqualToString:@"10.6.8"];
        for (NSString *version in versions.array) {
            if (compare_versions(version, oldest) == NSOrderedAscending) {
                [versions removeObject:version];
                if (replaces && compare_versions(version, @"10.6") != NSOrderedAscending) {
                    [versions addObject:oldest];
                }
            }
        }
    }
    if (_segments) {
        static NSString *const oldest_with_segments = @"12.0.0";
        for (NSString *version in versions.array) {
            if (compare_versions(version, oldest_with_segments) == NSOrderedAscending) {
                [versions removeObject:version];
            }
        }
        if (!versions.count) {
            [versions addObject:oldest_with_segments];
        }
    }
    return [versions.array sortedArrayUsingComparator:^(NSString *left, NSString *right) {
        return compare_versions(left, right);
    }];
}

- (NSString *)hostArchitectures {
    NSArray<NSString *> *architectures = _requirements[@"arch"];
    if (!architectures) {
        NSArray<NSNumber *> *executable = _primary.bundle.executableArchitectures;
        NSMutableSet<NSString *> *names = [NSMutableSet set];
        if ([executable containsObject:@(CPU_TYPE_X86_64)]) {
            [names addObject:@"x86_64"];
        }
        if ([executable containsObject:@(CPU_TYPE_ARM64)]) {
            [names addObject:@"arm64"];
        }
        architectures = names.allObjects;
    }
    return [architectures.count ? architectures : @[ @"x86_64", @"arm64" ] componentsJoinedByString:@","];
}

- (NSString *)descriptionKey:(NSString *)key {
    for (NSString *localization in _localizations) {
        if (_localizations[localization][key]) {
            return key;
        }
    }
    return nil;
}

// Every release up to the next one satisfies a minimum other than the greatest.
- (NSArray<NSDictionary<NSString *, NSString *> *> *)systemVersionRanges:(NSArray<NSString *> *)minimums {
    NSMutableArray *ranges = [NSMutableArray arrayWithObject:@{@"min" : minimums.lastObject}];
    for (NSString *minimum in [minimums subarrayWithRange:NSMakeRange(0, minimums.count - 1)]) {
        NSArray<NSString *> *numbers = [minimum componentsSeparatedByString:@"."];
        if (numbers.count < 2) {
            report(@"warning: Ignoring invalid minimum OS version \"%@\"", minimum);
            continue;
        }
        NSString *next = [NSString stringWithFormat:@"%@.%d", numbers[0], numbers[1].intValue + 1];
        [ranges addObject:@{@"min" : minimum, @"before" : next}];
    }
    return ranges;
}

- (void)addSystemVersions:(XMLElement *)check {
    XMLElement *allowed = [check add:@"allowed-os-versions"];
    for (NSDictionary *range in _systemVersionRanges) {
        XMLElement *version = [allowed add:@"os-version"];
        [version set:@"min" to:range[@"min"]];
        [version set:@"before" to:range[@"before"]];
    }
}

- (void)addRequiredBundles:(XMLElement *)check {
    XMLElement *required = [check add:@"required-bundles"];
    NSNumber *all = _requirements[@"all-bundles"];
    [required set:@"all" to:!all || all.boolValue ? @"true" : @"false"];
    [required set:@"description" to:[self descriptionKey:@"RequiredBundlesDescription"]];
    for (NSDictionary *bundle in _requirements[@"bundle"]) {
        NSString *identifier = bundle[@"id"], *path = bundle[@"path"];
        if (!identifier || !path) {
            fail(@"Incomplete required bundle specification for identifier \"%@\" and path \"%@\".", identifier, path);
        }
        XMLElement *element = [required add:@"bundle"];
        for (NSString *key in @[ @"CFBundleShortVersionString", @"CFBundleVersion", @"SourceVersion" ]) {
            [element set:key to:bundle[key]];
        }
        [element set:@"id" to:identifier];
        [element set:@"path" to:path];
        [element set:@"search" to:[bundle[@"search"] boolValue] ? @"true" : @"false"];
    }
}

- (void)addInstallationCheck:(XMLElement *)distribution {
    float memory = [_requirements[@"ram"] floatValue];
    NSString *hardware = _requirements[@"sysctl-requirements"];
    if (memory <= 0 && ![self requiresGraphics] && !hardware) {
        return;
    }
    XMLElement *check = [distribution add:@"installation-check"];
    if (memory > 0) {
        [[check add:@"ram"] set:@"min-gb" to:[NSString stringWithFormat:@"%.2f", (double)memory]];
    }
    if ([self requiresGraphics]) {
        XMLElement *graphics = [check add:@"required-graphics"];
        [graphics set:@"single-device"
                   to:[_requirements[@"single-graphics-device"] boolValue] ? @"true" : nil];
        [graphics set:@"description" to:[self descriptionKey:@"RequiredGraphicsHardwareDescription"]];
        for (NSString *key in @[ @"gl-renderer", @"cl-device", @"metal-device" ]) {
            if (_requirements[key]) {
                [graphics add:[@"required-" stringByAppendingString:key]].source = _requirements[key];
            }
        }
    }
    if (hardware) {
        XMLElement *properties = [check add:@"hardware-properties"];
        [properties set:@"description" to:[self descriptionKey:@"RequiredHardwarePropertiesDescription"]];
        [properties add:@"sysctl-requirements"].source = hardware;
    }
}

- (void)addChoices:(XMLElement *)distribution interface:(NSString *)interface included:(bool)included {
    XMLElement *outline = [distribution add:@"choices-outline"];
    [outline set:@"ui" to:interface];
    XMLElement *line = [outline add:@"line"];
    [line set:@"choice" to:interface ?: @"default"];
    XMLElement *choice = [distribution add:@"choice"];
    [choice set:@"id" to:interface ?: @"default"];
    [choice set:@"title" to:_primary.name];
    [choice set:@"versStr" to:_primary.bundle.infoDictionary[@"CFBundleShortVersionString"]];
    for (ProductComponent *component in _components) {
        NSString *identifier =
            interface ? [NSString stringWithFormat:@"%@-%@", interface, component.identifier] : component.identifier;
        [[line add:@"line"] set:@"choice" to:identifier];
        choice = [distribution add:@"choice"];
        [choice set:@"id" to:identifier];
        [choice set:@"title"
                 to:[component isKindOfClass:BundleComponent.class] ? ((BundleComponent *)component).name : nil];
        [choice set:@"visible" to:@"false"];
        [choice set:@"customLocation"
                 to:_requirements[@"install-location"][component.packageName] ?: component.location];
        [[choice add:@"pkg-ref"] set:@"id" to:identifier];
        XMLElement *package = [distribution add:@"pkg-ref"];
        [package set:@"id" to:identifier];
        [package set:@"version" to:component.packageVersion];
        [package set:@"onConclusion" to:@"none"];
        package.text = component.packageName;
        if (included) {
            [package set:@"packageIdentifier" to:interface ? component.identifier : nil];
            [package set:@"installKBytes" to:@(component.installSize)];
            [package set:@"updateKBytes" to:@0];
            package.text = [@"#" stringByAppendingString:component.packageName];
        }
    }
}

- (NSData *)distributionForInterface:(NSString *)interface
                          identifier:(NSString *)identifier
                             version:(NSString *)version {
    return [self distributionForInterface:interface identifier:identifier version:version included:true];
}

- (NSData *)synthesizedDistributionForInterface:(NSString *)interface {
    return [self distributionForInterface:interface identifier:nil version:nil included:false];
}

- (NSData *)distributionForInterface:(NSString *)interface
                          identifier:(NSString *)identifier
                             version:(NSString *)version
                            included:(bool)included {
    XMLElement *distribution = [XMLElement named:@"installer-gui-script"];
    NSArray<NSString *> *minimums = self.minimumSystemVersions;
    bool requires_bundles = [_requirements[@"bundle"] count];
    // Without a minimum, a check of the graphics hardware implies one.
    bool implied = !minimums.count && [self requiresGraphics];
    bool version2 = minimums.count || implied || requires_bundles || [_requirements[@"ram"] floatValue] > 0;
    [distribution set:@"minSpecVersion" to:version2 ? @2 : @1];
    for (ProductComponent *component in _components) {
        XMLElement *package = [distribution add:@"pkg-ref"];
        [package set:@"id" to:interface ? [NSString stringWithFormat:@"%@-%@", interface, component.identifier]
                                        : component.identifier];
        if (!included) {
            continue;
        }
        XMLElement *versions = [package add:@"bundle-version"];
        for (NSDictionary *bundle in component.bundles) {
            [[versions add:@"bundle"] setAttributes:bundle];
        }
    }
    if (_primary) {
        XMLElement *product = [distribution add:@"product"];
        [product set:@"id" to:identifier ?: _primary.identifier];
        [product set:@"version" to:version ?: _primary.bundle.infoDictionary[@"CFBundleShortVersionString"]];
    }
    if (_primary.name) {
        [distribution add:@"title"].text = _primary.name;
    }
    XMLElement *options = [distribution add:@"options"];
    [options set:@"customize" to:@"never"];
    [options set:@"require-scripts" to:@"false"];
    [options set:@"hostArchitectures" to:[self hostArchitectures]];
    if ([_requirements[@"home"] boolValue]) {
        XMLElement *domains = [distribution add:@"domains"];
        [domains set:@"enable_localSystem" to:@"true"];
        [domains set:@"enable_anywhere" to:@"true"];
        [domains set:@"enable_currentUserHome" to:@"true"];
    }
    XMLElement *volume_check = minimums.count || requires_bundles ? [distribution add:@"volume-check"] : nil;
    if (minimums.count) {
        _systemVersionRanges = [self systemVersionRanges:minimums];
        [self addSystemVersions:volume_check];
    }
    if (requires_bundles) {
        [self addRequiredBundles:volume_check];
    }
    [self addInstallationCheck:distribution];
    [self addChoices:distribution interface:interface included:included];
    if (implied) {
        _systemVersionRanges = @[ @{@"min" : [self oldestCapableSystemVersion]} ];
        [self addSystemVersions:volume_check ?: [distribution add:@"volume-check"]];
    }
    if (!_primary && (identifier || version)) {
        XMLElement *product = [distribution add:@"product"];
        [product set:@"id" to:identifier];
        [product set:@"version" to:version];
    }
    return distribution.document;
}

- (NSString *)supportedSystemVersions {
    NSMutableString *text = [NSMutableString string];
    NSArray *ranges = [_systemVersionRanges sortedArrayUsingComparator:^(NSDictionary *left, NSDictionary *right) {
        return compare_versions(left[@"min"], right[@"min"]);
    }];
    for (NSDictionary *range in ranges) {
        [text appendFormat:@" [Min: %@, Before: %@]", range[@"min"], range[@"before"] ?: @"None"];
    }
    return text.length ? text : nil;
}

@end
