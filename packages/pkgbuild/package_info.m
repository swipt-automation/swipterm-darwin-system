#include <sys/stat.h>
#import "pkgbuild.h"

enum { SCRIPT_TIMEOUT = 600 };

static void add_bundles(XMLElement *package, NSString *name, NSArray<PackagedBundle *> *components,
                        bool (^matches)(NSDictionary *settings)) {
    XMLElement *list = [package add:name];
    for (PackagedBundle *component in components) {
        if (matches(component.settings)) {
            [[list add:@"bundle"] set:@"id" to:component.identifier];
        }
    }
}

static void add_script(XMLElement *scripts, NSString *name, NSString *path, NSString *directory, PackagedBundle *component) {
    NSString *file = [directory stringByAppendingPathComponent:path];
    struct stat info;
    if (stat(file.fileSystemRepresentation, &info) != 0 || !S_ISREG(info.st_mode)) {
        if (component) {
            fail(@"The file “%@” couldn’t be opened.", path);
        }
        return;
    }
    NSNumber *timeout = component.settings[@"BundleInstallScriptTimeout"];
    if (timeout) {
        report(@"Adding \"%@\" script with %llu second custom timeout.", path, timeout.unsignedLongLongValue);
    } else if (!component) {
        report(@"Adding top-level %@ script", name);
    }
    XMLElement *script = [scripts add:name];
    [script set:@"file" to:[@"./" stringByAppendingString:path]];
    [script set:@"component-id" to:component.identifier];
    [script set:@"timeout" to:timeout ?: @(SCRIPT_TIMEOUT)];
}

static void add_scripts(XMLElement *package, NSArray<PackagedBundle *> *components, NSString *directory) {
    XMLElement *scripts = [XMLElement named:@"scripts"];
    for (NSString *name in @[ @"preinstall", @"postinstall" ]) {
        NSString *key =
            [name isEqualToString:@"preinstall"] ? @"BundlePreInstallScriptPath" : @"BundlePostInstallScriptPath";
        for (PackagedBundle *component in components) {
            if (component.settings[key]) {
                add_script(scripts, name, component.settings[key], directory, component);
            }
        }
        add_script(scripts, name, name, directory, nil);
    }
    if (scripts.children.count) {
        [package.children addObject:scripts];
    }
}

static void add_previous_names(XMLElement *package, NSArray<PackagedBundle *> *components) {
    XMLElement *names = [XMLElement named:@"previous-bundle-name"];
    for (PackagedBundle *component in components) {
        for (NSString *name in component.settings[@"BundlePreviousNames"]) {
            XMLElement *bundle = [names add:@"bundle"];
            [bundle set:@"id" to:component.identifier];
            [bundle set:@"name" to:name];
        }
    }
    if (names.children.count) {
        [package.children addObject:names];
    }
}

XMLElement *package_info(const package_properties *properties, NSArray<PackagedBundle *> *components, NSNumber *file_count,
                         uint64_t size, NSString *scripts) {
    XMLElement *package = [XMLElement named:@"pkg-info"];
    NSDictionary *system =
        [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];
    NSDictionary *template = properties->template;
    [package set:@"overwrite-permissions" to:template[@"overwrite-permissions"] ?: @"true"];
    [package set:@"relocatable" to:template[@"relocatable"] ?: @"false"];
    [package set:@"identifier" to:properties->identifier];
    [package set:@"postinstall-action" to:template[@"postinstall-action"] ?: @"none"];
    [package set:@"version" to:properties->version ?: @"0"];
    [package set:@"format-version" to:@2];
    NSString *build = system[@"ProductBuildVersion"];
    [package set:@"generator-version"
              to:build ? [NSString stringWithFormat:@"InstallCmds-883 (%@)", build] : @"InstallCmds-883"];
    [package set:@"install-location" to:properties->location];
    [package set:@"auth" to:properties->authorization ?: template[@"auth"] ?: @"root"];
    [package set:@"preserve-xattr" to:properties->preserves_attributes ? @"true" : template[@"preserve-xattr"]];
    [package set:@"minimumSystemVersion" to:properties->minimum_version];
    if (file_count) {
        XMLElement *payload = [package add:@"payload"];
        [payload set:@"large-segmented" to:properties->large_payload ? @"true" : nil];
        [payload set:@"numberOfFiles" to:file_count];
        [payload set:@"installKBytes" to:@(size / 1024)];
    }
    for (PackagedBundle *component in components) {
        XMLElement *bundle = [package add:@"bundle"];
        [bundle set:@"path" to:[@"./" stringByAppendingString:component.path]];
        [bundle set:@"id" to:component.identifier];
        [bundle setAttributes:component.versionAttributes];
    }
    add_bundles(package, @"bundle-version", components,
                ^bool(NSDictionary *settings) { return [settings[@"BundleIsVersionChecked"] boolValue]; });
    for (NSString *action in @[ @"upgrade", @"update", @"atomic-update" ]) {
        add_bundles(package, [action stringByAppendingString:@"-bundle"], components, ^bool(NSDictionary *settings) {
            return [settings[@"BundleOverwriteAction"] isEqual:action];
        });
    }
    add_bundles(package, @"strict-identifier", components,
                ^bool(NSDictionary *settings) { return [settings[@"BundleHasStrictIdentifier"] boolValue]; });
    add_bundles(package, @"relocate", components,
                ^bool(NSDictionary *settings) { return [settings[@"BundleIsRelocatable"] boolValue]; });
    add_previous_names(package, components);
    if (scripts) {
        add_scripts(package, components, scripts);
    }
    return package;
}
