#import "productutil.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/xattr.h>

// The files of a package that need attention, by the kind of problem.
typedef NSDictionary<NSString *, NSMutableArray<NSString *> *> *path_lists;

static NSArray<NSString *> *image_sizes(NSURL *url, NSString **type) {
    NSMutableArray *sizes = [NSMutableArray array];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
    if (!source) {
        return sizes;
    }
    if (type) {
        *type = (__bridge NSString *)CGImageSourceGetType(source);
    }
    for (size_t index = 0; index < CGImageSourceGetCount(source); ++index) {
        NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, nullptr));
        NSNumber *width = properties[(__bridge NSString *)kCGImagePropertyPixelWidth];
        NSNumber *height = properties[(__bridge NSString *)kCGImagePropertyPixelHeight];
        if (width && height) {
            [sizes addObject:[NSString stringWithFormat:@"%dx%d", width.intValue, height.intValue]];
        }
    }
    CFRelease(source);
    return sizes;
}

static NSArray<NSString *> *attribute_names(const char *path) {
    NSMutableArray *names = [NSMutableArray array];
    ssize_t size = listxattr(path, nullptr, 0, XATTR_NOFOLLOW);
    if (size <= 0) {
        return names;
    }
    NSMutableData *list = [NSMutableData dataWithLength:(NSUInteger)size];
    size = listxattr(path, list.mutableBytes, list.length, XATTR_NOFOLLOW);
    for (const char *name = list.bytes, *end = name + MAX(size, 0); name < end; name += strlen(name) + 1) {
        [names addObject:@(name)];
    }
    return names;
}

static bool has_acl(const char *path) {
    acl_t acl = acl_get_link_np(path, ACL_TYPE_EXTENDED);
    if (!acl) {
        return false;
    }
    acl_entry_t entry;
    bool found = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry) == 0;
    acl_free(acl);
    return found;
}

// Whether a link leads out of the directory that its path is relative to.
static bool escapes(NSString *link, NSString *target) {
    if (target.isAbsolutePath) {
        return true;
    }
    NSInteger depth = (NSInteger)link.pathComponents.count - 1;
    for (NSString *name in target.pathComponents) {
        if ([name isEqualToString:@".."]) {
            if (--depth < 0) {
                return true;
            }
        } else if (![name isEqualToString:@"."]) {
            ++depth;
        }
    }
    return false;
}

// Code

static NSMutableDictionary *signed_code(NSString *path, NSString **executable) {
    SecStaticCodeRef code;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code)) {
        return nil;
    }
    CFDictionaryRef information = nullptr;
    if (SecStaticCodeCheckValidityWithErrors(code, kSecCSDefaultFlags, nullptr, nullptr) == errSecSuccess) {
        SecCodeCopySigningInformation(code, kSecCSSigningInformation | kSecCSRequirementInformation, &information);
    }
    CFRelease(code);
    NSDictionary *signature = CFBridgingRelease(information);
    if (!signature[(__bridge NSString *)kSecCodeInfoIdentifier]) {
        return nil;
    }
    *executable = ((NSURL *)signature[(__bridge NSString *)kSecCodeInfoMainExecutable]).path;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSArray *certificates = signature[(__bridge NSString *)kSecCodeInfoCertificates];
    if (certificates.count) {
        NSMutableArray *chain = [NSMutableArray array];
        for (id certificate in certificates) {
            [chain addObject:CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)certificate))];
        }
        result[@"certificate-chain"] = chain;
    }
    // The property list follows the header of a signature blob.
    NSData *entitlements = signature[(__bridge NSString *)kSecCodeInfoEntitlements];
    if (entitlements) {
        enum { HEADER_SIZE = 8 };
        id content = entitlements.length < HEADER_SIZE
                         ? nil
                         : [NSPropertyListSerialization
                               propertyListWithData:[entitlements subdataWithRange:NSMakeRange(HEADER_SIZE,
                                                                                               entitlements.length -
                                                                                                   HEADER_SIZE)]
                                            options:NSPropertyListImmutable
                                             format:nil
                                              error:nil];
        result[content ? @"entitlements" : @"entitlements-blob"] = content ?: entitlements;
    }
    return result;
}

// Returns the signatures of the code in a package by path, and optionally the executable files without one.
static NSDictionary<NSString *, NSDictionary *> *signed_files(ExpandedPackage *package,
                                                              NSMutableArray<NSString *> *unsigned_files) {
    // A bundle and its main executable have the same signature.
    NSMutableDictionary<NSString *, NSDictionary *> *signatures = [NSMutableDictionary dictionary];
    NSString *root = [package.payload.stringByResolvingSymlinksInPath stringByAppendingString:@"/"];
    for (BOMFile *file in package.files) {
        NSString *path = [root stringByAppendingString:file.path], *executable = nil;
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0 || !(S_ISREG(info.st_mode) || S_ISDIR(info.st_mode))) {
            continue;
        }
        NSMutableDictionary *signature = signed_code(path, &executable);
        if (signature) {
            executable = executable.stringByResolvingSymlinksInPath;
            NSString *key = S_ISDIR(info.st_mode) && [executable hasPrefix:root]
                                ? [executable substringFromIndex:root.length]
                                : file.path;
            signature[@"path"] = file.path;
            signatures[key.lowercaseString] = signature;
        } else if (S_ISREG(info.st_mode) && (info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH))) {
            [unsigned_files addObject:file.path];
        }
    }
    NSMutableDictionary<NSString *, NSDictionary *> *result = [NSMutableDictionary dictionary];
    for (NSDictionary *signature in signatures.allValues) {
        result[signature[@"path"]] = signature;
    }
    return result;
}

static NSArray *sorted_values(NSDictionary<NSString *, id> *dictionary) {
    NSMutableArray *values = [NSMutableArray array];
    for (NSString *key in [dictionary.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [values addObject:dictionary[key]];
    }
    return values;
}

// Files

static path_lists nonstandard_paths(ExpandedPackage *package) {
    NSMutableDictionary *lists = [NSMutableDictionary dictionary];
    for (NSString *kind in @[
             @"issetugid", @"non-root-wheel", @"non-root-writable", @"root-only-readable", @"ds-store",
             @"resource-fork", @"finder-info", @"ext-attr", @"acl", @"wayward-symlinks"
         ]) {
        lists[kind] = [NSMutableArray array];
    }
    path_lists paths = lists;
    for (BOMFile *file in package.files) {
        NSString *path = file.path;
        if (file.mode & (S_ISUID | S_ISGID)) {
            [paths[@"issetugid"] addObject:path];
        }
        if (file.uid != 0 || file.gid != 0) {
            [paths[@"non-root-wheel"] addObject:path];
        } else if (file.mode & (S_IWGRP | S_IWOTH)) {
            [paths[@"non-root-writable"] addObject:path];
        }
        // Reading a directory also takes the permission to search it.
        mode_t others = S_ISDIR(file.mode) ? S_IROTH | S_IXOTH : S_IROTH, group = (mode_t)(others << 3);
        if ((file.uid == 0 && (file.mode & group) != group) || (file.gid == 0 && (file.mode & others) != others)) {
            [paths[@"root-only-readable"] addObject:path];
        }
        if ([path.lastPathComponent isEqualToString:@".DS_Store"]) {
            [paths[@"ds-store"] addObject:path];
        }
        const char *item = [package.payload stringByAppendingPathComponent:path].fileSystemRepresentation;
        NSMutableArray<NSString *> *attributes = [attribute_names(item) mutableCopy];
        if ([attributes containsObject:@XATTR_RESOURCEFORK_NAME]) {
            [paths[@"resource-fork"] addObject:path];
        }
        if ([attributes containsObject:@XATTR_FINDERINFO_NAME]) {
            [paths[@"finder-info"] addObject:path];
        }
        [attributes removeObjectsInArray:@[ @XATTR_RESOURCEFORK_NAME, @XATTR_FINDERINFO_NAME ]];
        if (attributes.count) {
            [paths[@"ext-attr"] addObject:path];
        }
        if (has_acl(item)) {
            [paths[@"acl"] addObject:path];
        }
        if (S_ISLNK(file.mode) && file.linkTarget && escapes(path, file.linkTarget)) {
            [paths[@"wayward-symlinks"]
                addObject:[NSString stringWithFormat:@"%@ -> %@", path, file.linkTarget]];
        }
    }
    return paths;
}

static NSString *describe_content(NSString *path) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/file"];
    task.arguments = @[ @"--brief", @"--", path ];
    NSPipe *output = [NSPipe pipe];
    task.standardOutput = output;
    if (![task launchAndReturnError:nil]) {
        return nil;
    }
    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
}

static NSArray<NSDictionary *> *list_files(ExpandedPackage *package) {
    NSDictionary<NSString *, NSDictionary *> *signatures = signed_files(package, nil);
    NSMutableArray *result = [NSMutableArray array];
    for (BOMFile *item in package.files) {
        NSString *path = [package.payload stringByAppendingPathComponent:item.path];
        NSMutableDictionary *file = [NSMutableDictionary dictionary];
        [result addObject:file];
        file[@"path"] = item.path;
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0) {
            file[@"missing"] = @YES;
            continue;
        }
        file[@"type"] = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileType;
        if (S_ISREG(info.st_mode)) {
            file[@"size"] = @(info.st_size);
            file[@"file-command-output"] = describe_content(path);
        } else if (S_ISLNK(info.st_mode)) {
            file[@"symlink-target"] = [NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:path error:nil];
        }
        file[@"userID"] = @(item.uid);
        file[@"groupID"] = @(item.gid);
        file[@"permissions"] = [NSString stringWithFormat:@"0%o", item.mode & ALLPERMS];
        NSURL *url = [NSURL fileURLWithPath:path];
        NSString *type;
        [url getResourceValue:&type forKey:NSURLTypeIdentifierKey error:nil];
        if (type && ![type hasPrefix:@"dyn."]) {
            file[@"uti"] = type;
            if ([[UTType typeWithIdentifier:type] conformsToType:UTTypeImage]) {
                file[@"image-sizes"] = image_sizes(url, nil);
            }
        }
        [file addEntriesFromDictionary:signatures[item.path] ?: @{}];
        for (NSString *name in attribute_names(path.fileSystemRepresentation)) {
            NSString *kind = [name isEqualToString:@XATTR_RESOURCEFORK_NAME] ? @"has-resource-fork"
                             : [name isEqualToString:@XATTR_FINDERINFO_NAME] ? @"has-finder-info"
                                                                             : @"has-ext-attr";
            file[kind] = @YES;
        }
        if (has_acl(path.fileSystemRepresentation)) {
            file[@"has-acl"] = @YES;
        }
    }
    return result;
}

// Bundles

static NSDictionary *summarize_icon(DiskBundle *bundle, NSString *root) {
    NSString *name = bundle.infoContent[@"CFBundleIconFile"];
    NSString *path = [name isKindOfClass:NSString.class] && name.length
                         ? [bundle pathOfResource:name type:name.pathExtension.length ? nil : @"icns"]
                         : nil;
    if (!path) {
        return nil;
    }
    NSMutableDictionary *icon = [NSMutableDictionary dictionary];
    icon[@"path"] = path;
    NSString *type;
    NSString *file = [[root stringByAppendingPathComponent:bundle.path] stringByAppendingPathComponent:path];
    icon[@"sizes"] = image_sizes([NSURL fileURLWithPath:file], &type);
    icon[@"uti"] = type;
    return icon;
}

// A property list with a null character has no text form.
static bool is_encodable(NSDictionary *content) {
    NSData *text = [NSPropertyListSerialization dataWithPropertyList:content
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    return text && !memchr(text.bytes, '\0', text.length);
}

static NSMutableDictionary *summarize_bundle(NSString *path, NSString *identifier, PKBundleComponentVersion *version,
                                             PKBundleComponent *component, bool located, ExpandedPackage *package,
                                             NSMutableArray *errors) {
    static NSString *const semantics[] = {
        [PKOverwriteActionMerge] = @"undefined",
        [PKOverwriteActionUpgrade] = @"upgrade",
        [PKOverwriteActionUpdate] = @"update",
        [PKOverwriteActionAtomicUpdate] = @"atomic-update",
    };
    NSMutableDictionary *result = [version.attributeDictionary mutableCopy];
    result[@"bundle-identifier"] = identifier;
    result[@"bundle-path"] = path;
    result[@"relocatable"] = @(component.relocatable);
    result[@"downgrade-check"] = @(component.versionChecked);
    result[@"strict-identifier"] = @(component.strictIdentifier);
    result[@"overwrite-semantics"] = semantics[component.overwriteAction];
    result[@"uses-locator"] = @(located);
    result[@"undeclared"] = component ? @NO : @YES;
    DiskBundle *bundle = package.payload ? [[DiskBundle alloc] initWithPath:path in:package.payload parent:nil] : nil;
    if (!bundle.infoPath) {
        return result;
    }
    NSDictionary *content = bundle.infoContent;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"path"] = bundle.infoPath;
    info[@"content"] = content;
    result[@"Info.plist"] = info;
    result[@"icon"] = summarize_icon(bundle, package.payload);
    if (content && !is_encodable(content)) {
        [errors addObject:product_error(@"BadInfoPlistEncoding",
                                        @"Info.plist for bundle identifier \"%@\" at path \"%@\" is not valid UTF-8.",
                                        identifier, [path stringByAppendingPathComponent:bundle.infoPath])];
    }
    return result;
}

static bool is_inside(NSString *path, NSString *directory) {
    return [path isEqualToString:directory] || [path hasPrefix:[directory stringByAppendingString:@"/"]];
}

static void summarize_bundles(ExpandedPackage *package, PackageReference *reference, NSMutableDictionary *summary,
                              NSMutableArray *errors) {
    NSMutableDictionary<NSString *, PKBundleComponent *> *declared = [NSMutableDictionary dictionary];
    for (PKBundleComponent *component in package.components) {
        if ([component isKindOfClass:PKBundleComponent.class]) {
            declared[component.bundlePath] = component;
        }
    }
    NSMutableDictionary<NSString *, NSMutableDictionary *> *bundles = [NSMutableDictionary dictionary];
    for (NSString *path in declared) {
        PKBundleComponent *component = declared[path];
        bundles[path] = summarize_bundle(path, component.identifier, component.bundleVersion, component,
                                         [reference.locatedBundles containsObject:component.identifier], package,
                                         errors);
    }
    for (DiskBundle *bundle in package.bundles) {
        if (!bundles[bundle.path]) {
            bundles[bundle.path] =
                summarize_bundle(bundle.path, bundle.identifier, bundle.version, nil,
                                 [reference.locatedBundles containsObject:bundle.identifier], package, errors);
        }
    }

    NSMutableOrderedSet<NSString *> *unbundled = [NSMutableOrderedSet orderedSet];
    for (BOMFile *file in package.files) {
        bool bundled = false;
        for (NSString *path in declared) {
            bundled |= is_inside(file.path, path);
        }
        if (!bundled) {
            [unbundled addObject:file.path];
        }
    }
    NSMutableArray *top = [NSMutableArray array];
    for (NSString *path in [bundles.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSMutableDictionary *parent = nil;
        for (NSString *directory = path.stringByDeletingLastPathComponent; !parent && directory.length;
             directory = directory.stringByDeletingLastPathComponent) {
            parent = bundles[directory];
            if (!parent) {
                [unbundled removeObject:directory];
            }
        }
        if (parent && !parent[@"bundles"]) {
            parent[@"bundles"] = [NSMutableArray array];
        }
        [parent ? parent[@"bundles"] : top addObject:bundles[path]];
    }
    summary[@"bundles"] = top;
    summary[@"unbundled-paths"] = [unbundled.array sortedArrayUsingSelector:@selector(compare:)];
}

// Packages

static NSDictionary *summarize_package(PackageReference *reference, NSString *location, NSString *directory,
                                       uint64_t *size, NSMutableArray *errors) {
    NSMutableDictionary *summary = [NSMutableDictionary dictionary];
    if (!reference.path) {
        return summary;
    }
    NSString *path = [directory stringByAppendingPathComponent:reference.path];
    for (NSString *name in @[ @"LargeSegmentedPayload", @"Payload" ]) {
        if ([NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingPathComponent:name]]) {
            summary[@"payload-path"] = [reference.path stringByAppendingPathComponent:name];
            break;
        }
    }
    ExpandedPackage *package = [[ExpandedPackage alloc] initWithDirectory:path];
    PKPackageInfo *info = package.info;
    if (!info.identifier) {
        return summary;
    }
    *size += info.payloadInstallSize;
    summary[@"package-identifier"] = info.identifier;
    summary[@"package-version"] = info.version;
    summary[@"package-generator"] = info.generatorVersion;
    summary[@"package-content-type"] = info.contentType;
    summary[@"install-path"] = location ?: info.installLocation ?: @"/";
    summary[@"filesystem-compression"] = info.useHFSPlusCompression;
    summary[@"preserve-xattr-acl"] = info.preserveExtAttrs || info.preserveACLs ? @YES : @NO;
    NSString *directoryOfScripts = [reference.path stringByAppendingPathComponent:@"Scripts"];
    NSMutableArray *scripts = [NSMutableArray array];
    for (PKComponent *component in package.components) {
        for (NSString *type in @[ @"preinstall", @"postinstall" ]) {
            NSString *script = component.scripts[type].path;
            if (script) {
                [scripts addObject:[directoryOfScripts stringByAppendingPathComponent:script]];
            }
        }
    }
    summary[@"package-scripts"] = scripts;
    if ([info.contentType isEqualToString:@"in-app"]) {
        NSDictionary *content = [NSDictionary
            dictionaryWithContentsOfFile:[package.payload stringByAppendingPathComponent:@"ContentInfo.plist"]];
        summary[@"in-app-content"] = content ? @{@"ContentInfo.plist" : content} : @{};
        summary[@"files"] = list_files(package);
        return summary;
    }
    summarize_bundles(package, reference, summary, errors);
    summary[@"nonstandard-paths"] = nonstandard_paths(package);
    NSMutableArray *unsigned_files = [NSMutableArray array];
    summary[@"signed-code-data"] = sorted_values(signed_files(package, unsigned_files));
    summary[@"unsigned-execute-paths"] = [unsigned_files sortedArrayUsingSelector:@selector(compare:)];
    return summary;
}

static NSArray<NSDictionary *> *summarize_choice(Choice *choice, NSString *directory, uint64_t *size,
                                                 NSMutableArray *errors) {
    NSMutableArray *packages = [NSMutableArray array];
    for (Choice *child in choice.children) {
        [packages addObjectsFromArray:summarize_choice(child, directory, size, errors)];
    }
    for (PackageReference *reference in choice.packages) {
        [packages addObject:summarize_package(reference, choice.customLocation, directory, size, errors)];
    }
    return packages;
}

// Without a value, the installer runs scripts.
static bool is_enabled(NSString *value, bool standard) {
    return value ? [value caseInsensitiveCompare:@"false"] != NSOrderedSame : standard;
}

NSArray<NSDictionary *> *summarize_product(NSString *directory, Distribution *distribution, NSDictionary **summary) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    *summary = result;
    NSDictionary<NSString *, NSString *> *options = [distribution attributesOfElements:@"options"];
    NSString *scripts = options[@"require-scripts"];
    result[@"distribution-javascript"] = !scripts || scripts.boolValue ? @YES : @NO;
    result[@"auto-launch"] = @(options[@"launch"].boolValue);
    NSMutableArray *domains = [NSMutableArray array];
    if (is_enabled([distribution attribute:@"enable_localSystem" ofElement:@"domains"], true)) {
        [domains addObject:@"system"];
    }
    if (is_enabled([distribution attribute:@"enable_currentUserHome" ofElement:@"domains"], false)) {
        [domains addObject:@"home"];
    }
    result[@"install-domains"] = domains;
    NSMutableDictionary *requirements = [NSMutableDictionary dictionary];
    if (options[@"hostArchitectures"].length) {
        requirements[@"arch"] = [options[@"hostArchitectures"] componentsSeparatedByString:@","];
    }
    if (distribution.systemVersions.count) {
        requirements[@"os-version"] = distribution.systemVersions;
    }
    NSString *memory = [distribution attribute:@"min-gb" ofElement:@"installation-check/ram"];
    if (memory) {
        requirements[@"min-ram-gb"] = @(memory.floatValue);
    }
    result[@"requirements"] = requirements;
    result[@"title-key"] = distribution.title;
    result[@"product-identifier"] = [distribution attribute:@"id" ofElement:@"product"];
    result[@"product-version"] = [distribution attribute:@"version" ofElement:@"product"];

    NSMutableArray *errors = [NSMutableArray array];
    uint64_t size = 0;
    result[@"packages"] = @[];
    if (distribution.choices) {
        result[@"packages"] = summarize_choice(distribution.choices, directory, &size, errors);
        result[@"install-bytes"] = @(size);
    }
    return errors;
}
