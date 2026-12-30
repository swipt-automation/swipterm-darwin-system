#import "PackageKit.h"
#import "pkgbuild.h"

static NSString *const path_key = @"RootRelativeBundlePath", *const children_key = @"ChildBundles",
                *const action_key = @"BundleOverwriteAction";

@implementation PackagedBundle

+ (instancetype)bundleAtPath:(NSString *)path root:(NSString *)root {
    NSString *file = [root stringByAppendingPathComponent:path];
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:file error:nil];
    NSBundle *bundle =
        [attributes.fileType isEqualToString:NSFileTypeDirectory] ? [NSBundle bundleWithPath:file] : nil;
    if (!path.pathExtension.length || !bundle.bundleIdentifier) {
        return nil;
    }
    PackagedBundle *component = [self new];
    PKBundleComponentVersion *version = [PKBundleComponentVersion bundleComponentVersionWithOnDiskBundle:bundle];
    component->_path = path;
    component->_identifier = bundle.bundleIdentifier;
    component->_versionAttributes = version.attributeDictionary;
    component->_shortVersion = version.shortVersionString;
    component->_children = [NSMutableArray array];
    component->_settings = [@{@"BundleIsVersionChecked" : @YES, action_key : @"upgrade"} mutableCopy];
    if ([@[ @"app", @"wdgt" ] containsObject:path.pathExtension]) {
        component->_settings[@"BundleHasStrictIdentifier"] = @YES;
    }
    return component;
}

- (NSArray<PackagedBundle *> *)all {
    NSMutableArray *components = [NSMutableArray arrayWithObject:self];
    for (PackagedBundle *child in _children) {
        [components addObjectsFromArray:child.all];
    }
    return components;
}

- (NSDictionary *)propertyList {
    NSMutableDictionary *list = [_settings mutableCopy];
    list[path_key] = _path;
    if (_children.count) {
        list[children_key] = [_children valueForKey:@"propertyList"];
    }
    return list;
}

@end

// A bundle in another comes with it and is not installed on its own.
static void add_child(PackagedBundle *parent, PackagedBundle *child) {
    [child.settings removeAllObjects];
    child.settings[action_key] = @"";
    [parent.children addObject:child];
}

static void find_components(NSString *root, NSString *directory, PackagedBundle *parent, NSMutableArray *found,
                            path_filter exclude) {
    NSArray<NSString *> *names =
        [NSFileManager.defaultManager contentsOfDirectoryAtPath:[root stringByAppendingPathComponent:directory]
                                                          error:nil];
    for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSDictionary *attributes =
            [NSFileManager.defaultManager attributesOfItemAtPath:[root stringByAppendingPathComponent:path] error:nil];
        if (![attributes.fileType isEqualToString:NSFileTypeDirectory] || exclude(path.fileSystemRepresentation)) {
            continue;
        }
        PackagedBundle *component = [PackagedBundle bundleAtPath:path root:root];
        if (component && parent) {
            add_child(parent, component);
        } else if (component) {
            [found addObject:component];
        }
        find_components(root, path, component ?: parent, found, exclude);
    }
}

NSArray<PackagedBundle *> *infer_components(NSString *root, path_filter exclude) {
    NSMutableArray *components = [NSMutableArray array];
    find_components(root, @"", nil, components, exclude);
    return components;
}

static bool is_list(id list) {
    if (![list isKindOfClass:NSArray.class]) {
        return false;
    }
    for (id item in list) {
        if (![item isKindOfClass:NSDictionary.class]) {
            return false;
        }
    }
    return true;
}

static NSDictionary *settings_of(NSDictionary *item) {
    NSMutableDictionary *settings = [item mutableCopy];
    [settings removeObjectsForKeys:@[ path_key, children_key ]];
    return settings;
}

static void collect_settings(NSArray *list, NSMutableDictionary *settings) {
    for (NSDictionary *item in is_list(list) ? list : @[]) {
        settings[item[path_key] ?: @""] = settings_of(item);
        collect_settings(item[children_key], settings);
    }
}

void apply_settings(NSArray<PackagedBundle *> *components, NSArray *list) {
    NSMutableDictionary<NSString *, NSDictionary *> *settings = [NSMutableDictionary dictionary];
    collect_settings(list, settings);
    for (PackagedBundle *component in [components valueForKeyPath:@"@unionOfArrays.all"]) {
        if (settings[component.path]) {
            [component.settings setDictionary:settings[component.path]];
        }
    }
}

static void add_listed(NSArray *list, NSString *root, NSMutableArray<PackagedBundle *> *components, PackagedBundle *parent) {
    if (!is_list(list)) {
        fail(@"Component property list is not an array of dictionaries.");
    }
    for (NSDictionary *item in list) {
        NSString *path = item[path_key];
        if (![path isKindOfClass:NSString.class]) {
            fail(@"Component property list dictionary is missing %@ key: %@", path_key, item);
        }
        BOOL is_directory;
        NSString *file = [root stringByAppendingPathComponent:path];
        if (![NSFileManager.defaultManager fileExistsAtPath:file isDirectory:&is_directory] || !is_directory) {
            fail(@"The component at \"%@\" does not exist or is not a directory.", path);
        }
        PackagedBundle *component = [PackagedBundle bundleAtPath:path root:root];
        if (!component) {
            fail(@"The component at \"%@\" is not a bundle.", path);
        }
        [component.settings setDictionary:settings_of(item)];
        [parent ? parent.children : components addObject:component];
        if (item[children_key]) {
            add_listed(item[children_key], root, components, component);
        }
    }
}

NSArray<PackagedBundle *> *read_components(NSString *path, NSString *root) {
    NSArray *list = [NSArray arrayWithContentsOfFile:path];
    if (!list) {
        fail(@"Cannot read component property list at \"%@\".", path);
    }
    NSMutableArray *components = [NSMutableArray array];
    add_listed(list, root, components, nil);
    return components;
}
