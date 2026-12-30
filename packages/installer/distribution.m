#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>
#include <libproc.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#import "installer.h"
#include "signature.h"

static const char choices_script[] = {
#include "choices.inc"
    , 0};

static NSString *attribute(NSXMLElement *element, NSString *name) {
    return [element attributeForName:name].stringValue;
}

static NSString *trim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

@interface Choice ()
@property(copy) NSString *identifier;
@property(copy) NSString *title;
@property(copy) NSString *summary;
@property(strong) JSValue *state;
@property(copy) NSArray<Choice *> *children;
@property(copy) NSArray<PKPackageSpecifier *> *packages;
@property(copy) NSString *restartAction;
@end

@implementation Choice

- (JSValue *)valueOf:(NSString *)name {
    return [_state invokeMethod:@"get" withArguments:@[ _identifier, name ]];
}

- (void)set:(NSString *)name to:(id)value {
    [_state invokeMethod:@"set" withArguments:@[ _identifier, name, value ]];
}

- (BOOL)isVisible {
    return [self valueOf:@"visible"].toBool;
}

- (BOOL)isEnabled {
    return [self valueOf:@"enabled"].toBool;
}

- (NSInteger)selection {
    if (!_children.count) {
        return [self valueOf:@"selected"].toBool;
    }
    NSSet *selections = [NSSet setWithArray:[_children valueForKey:@"selection"]];
    return selections.count == 1 ? [selections.anyObject integerValue] : -1;
}

- (void)select:(BOOL)selected {
    [self set:@"selected" to:@(selected)];
    for (Choice *child in _children) {
        [child select:selected];
    }
}

- (uint64_t)size {
    uint64_t size = 0;
    for (PKPackageSpecifier *specifier in _packages) {
        size += specifier.package.packageInfo.payloadInstallSize >> 10;
    }
    return size;
}

@end

static NSArray<Choice *> *flatten(NSArray<Choice *> *choices) {
    NSMutableArray *all = [NSMutableArray array];
    for (Choice *choice in choices) {
        [all addObject:choice];
        [all addObjectsFromArray:flatten(choice.children)];
    }
    return all;
}

@implementation Distribution {
    NSString *_path;
    NSString *_target;
    NSString *_language;
    xar_t _archive;
    NSXMLElement *_root;
    JSContext *_context;
    JSValue *_state;
    NSArray<NSDictionary<NSString *, NSString *> *> *_strings;
    // Of a package that is in no product.
    PKPackageSpecifier *_package;
}

- (instancetype)initWithPath:(NSString *)path target:(NSString *)target language:(NSString *)language {
    self = [super init];
    _path = path;
    _target = target;
    _language = language;
    _archive = xar_open(path.fileSystemRepresentation, READ);
    if (!_archive) {
        return nil;
    }
    NSData *data = [self contentOfMember:@"Distribution"];
    if (!data) {
        PKPackage *package = [PKPackage packageWithPath:path];
        _package = package ? [[PKPackageSpecifier alloc] initWithPackage:package] : nil;
        _title = path.lastPathComponent.stringByDeletingPathExtension;
        return _package ? self : nil;
    }
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithData:data
                                                          options:NSXMLNodeLoadExternalEntitiesNever
                                                            error:nil];
    _root = document.rootElement;
    if (![@[ @"installer-gui-script", @"installer-script" ] containsObject:_root.name ?: @""]) {
        return nil;
    }
    [self readStrings];
    [self prepareScripts];
    _title = [self localize:trim([_root elementsForName:@"title"].firstObject.stringValue)];
    NSXMLElement *outline = nil;
    for (NSXMLElement *candidate in [_root elementsForName:@"choices-outline"]) {
        outline = outline && attribute(candidate, @"ui") ? outline : candidate;
    }
    _choices = [self choicesOfLines:[outline elementsForName:@"line"]];
    return _choices ? self : nil;
}

- (void)dealloc {
    if (_archive) {
        xar_close(_archive);
    }
}

- (NSData *)contentOfMember:(NSString *)name {
    xar_file_t file = archive_find(_archive, name.fileSystemRepresentation);
    char *bytes = NULL;
    size_t size;
    return file && xar_extract_tobuffersz(_archive, file, &bytes, &size) == 0 && bytes
               ? [NSData dataWithBytesNoCopy:bytes length:size]
               : nil;
}

#pragma mark Texts

- (void)readStrings {
    NSMutableArray<NSString *> *localizations = [NSMutableArray array];
    xar_iter_t iterator = xar_iter_new();
    for (xar_file_t file = xar_file_first(_archive, iterator); file; file = xar_file_next(iterator)) {
        char *member = xar_get_path(file);
        NSString *path = @(member);
        free(member);
        if ([path hasPrefix:@"Resources/"] && [path hasSuffix:@".lproj/Localizable.strings"]) {
            [localizations addObject:path.stringByDeletingLastPathComponent.lastPathComponent
                                         .stringByDeletingPathExtension];
        }
    }
    xar_iter_free(iterator);
    NSMutableArray *strings = [NSMutableArray array];
    NSArray *preferences =
        _language ? [@[ _language ] arrayByAddingObjectsFromArray:NSLocale.preferredLanguages]
                  : NSLocale.preferredLanguages;
    NSArray *preferred = [NSBundle preferredLocalizationsFromArray:localizations forPreferences:preferences];
    for (NSString *localization in [preferred arrayByAddingObjectsFromArray:@[ @"en", @"English", @"Base" ]]) {
        NSData *data = [self contentOfMember:[NSString stringWithFormat:@"Resources/%@.lproj/Localizable.strings",
                                                                        localization]];
        id texts = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil]
                        : nil;
        if ([texts isKindOfClass:NSDictionary.class]) {
            [strings addObject:texts];
        }
    }
    _strings = strings;
}

- (NSString *)localize:(NSString *)text {
    for (NSDictionary<NSString *, NSString *> *texts in text ? _strings : @[]) {
        if (texts[text]) {
            return texts[text];
        }
    }
    return text;
}

#pragma mark Scripts

static id sysctl_value(NSString *name) {
    char value[1024];
    size_t size = sizeof(value) - 1;
    int mib[CTL_MAXNAME];
    size_t length = CTL_MAXNAME;
    if (sysctlnametomib(name.UTF8String, mib, &length) != 0 || sysctl(mib, (u_int)length, value, &size, NULL, 0) != 0) {
        return nil;
    }
    value[size] = 0;
    int kinds[CTL_MAXNAME + 2] = {0, 4};
    memcpy(kinds + 2, mib, length * sizeof(int));
    struct {
        uint32_t kind;
        char format[64];
    } type = {};
    size_t type_size = sizeof(type);
    sysctl(kinds, (u_int)length + 2, &type, &type_size, NULL, 0);
    if ((type.kind & CTLTYPE) == CTLTYPE_STRING) {
        return @(value);
    }
    return size == sizeof(int64_t) ? @(*(int64_t *)value) : size == sizeof(int32_t) ? @(*(int32_t *)value) : nil;
}

static NSNumber *compare_versions(NSString *a, NSString *b) {
    NSArray<NSString *> *left = [a componentsSeparatedByString:@"."], *right = [b componentsSeparatedByString:@"."];
    for (NSUInteger index = 0; index < MAX(left.count, right.count); ++index) {
        long long x = index < left.count ? left[index].longLongValue : 0;
        long long y = index < right.count ? right[index].longLongValue : 0;
        if (x != y) {
            return x < y ? @-1 : @1;
        }
    }
    return @0;
}

static NSDictionary *system_version(NSString *volume) {
    return [NSDictionary
               dictionaryWithContentsOfFile:[volume stringByAppendingPathComponent:
                                                        @"System/Library/CoreServices/SystemVersion.plist"]]
               ?: @{};
}

static NSArray<NSDictionary *> *running_applications(void) {
    int needed = proc_listallpids(NULL, 0);
    if (needed <= 0) {
        return @[];
    }
    size_t capacity = (size_t)needed + 64;
    pid_t *pids = calloc(capacity, sizeof(pid_t));
    if (!pids) {
        return @[];
    }
    int count = proc_listallpids(pids, (int)(capacity * sizeof(pid_t)));
    NSMutableArray<NSDictionary *> *apps = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    char buffer[PROC_PIDPATHINFO_MAXSIZE];
    for (int index = 0; index < count; ++index) {
        if (pids[index] <= 0 || proc_pidpath(pids[index], buffer, sizeof(buffer)) <= 0) {
            continue;
        }
        NSString *execPath = @(buffer);
        NSRange range = [execPath rangeOfString:@".app/Contents/MacOS/"];
        if (range.location == NSNotFound) {
            continue;
        }
        NSString *bundlePath = [execPath substringToIndex:range.location + 4];
        NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
        NSString *identifier = bundle.bundleIdentifier;
        if (!identifier || [seen containsObject:bundlePath]) {
            continue;
        }
        [seen addObject:bundlePath];
        [apps addObject:@{
            @"pid" : @(pids[index]),
            @"path" : bundlePath,
            @"bundleIdentifier" : identifier,
        }];
    }
    free(pids);
    return apps;
}

static id plist_at_path(NSString *path) {
    NSData *data = path.length ? [NSData dataWithContentsOfFile:path] : nil;
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
}

static id or_null(id value) {
    return value ?: NSNull.null;
}

static NSNumber *run_command(NSString *path, NSArray *arguments) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = [arguments valueForKey:@"description"];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) {
        return @127;
    }
    [task waitUntilExit];
    return @(task.terminationStatus);
}

static NSArray *current_arguments(NSUInteger first) {
    NSArray<JSValue *> *arguments = JSContext.currentArguments;
    return arguments.count > first
               ? [[arguments subarrayWithRange:NSMakeRange(first, arguments.count - first)] valueForKey:@"toString"]
               : @[];
}

- (void)prepareScripts {
    _context = [JSContext new];
    _context.exceptionHandler = ^(JSContext *context, JSValue *exception) {
        context.exception = nil;
        NSLog(@"%@", exception);
    };
    NSFileManager *files = NSFileManager.defaultManager;
    __weak Distribution *weak = self;
    BOOL runs_commands = NO;
    for (NSXMLElement *options in [_root elementsForName:@"options"]) {
        runs_commands = runs_commands || [@[ @"yes", @"true" ] containsObject:attribute(options, @"allow-external-scripts") ?: @""];
    }
    id (^localized)(NSString *) = ^id(NSString *key) { return or_null([weak localize:key]); };
    id (^formatted)(NSString *) = ^id(NSString *key) {
        NSMutableString *text = [([weak localize:key] ?: @"") mutableCopy];
        NSUInteger number = 1;
        for (NSString *argument in current_arguments(1)) {
            NSString *position = [NSString stringWithFormat:@"%%%lu$@", (unsigned long)number++];
            NSRange range = [text rangeOfString:position];
            range = range.length ? range : [text rangeOfString:@"%@"];
            if (range.length) {
                [text replaceCharactersInRange:range withString:argument];
            }
        }
        return text;
    };
    NSNumber * (^run)(NSString *) = ^(NSString *path) {
        return runs_commands && path.isAbsolutePath ? run_command(path, current_arguments(1)) : @127;
    };
    _context[@"system"] = @{
        @"applications" : @{
            @"fromIdentifier" : ^id(NSString *identifier) {
                for (NSDictionary *app in running_applications()) {
                    if ([app[@"bundleIdentifier"] isEqualToString:identifier]) {
                        return app;
                    }
                }
                return NSNull.null;
            },
            @"fromPID" : ^id(NSNumber *pid) {
                for (NSDictionary *app in running_applications()) {
                    if ([app[@"pid"] isEqualToNumber:pid]) {
                        return app;
                    }
                }
                return NSNull.null;
            },
            @"all" : ^{ return running_applications(); },
        },
        @"compareVersions" : ^(NSString *a, NSString *b) { return compare_versions(a, b); },
        @"env" : NSProcessInfo.processInfo.environment,
        @"files" : @{
            @"fileExistsAtPath" : ^(NSString *path) { return @([files fileExistsAtPath:path]); },
            @"plistAtPath" : ^{ return or_null(plist_at_path(current_arguments(0).firstObject)); },
            @"bundleAtPath" : ^{
                NSString *path = current_arguments(0).firstObject;
                return or_null([NSBundle bundleWithPath:path ?: @""].infoDictionary);
            },
        },
        @"localizedString" : localized,
        @"localizedStringWithFormat" : formatted,
        @"localizedStandardString" : localized,
        @"localizedStandardStringWithFormat" : formatted,
        @"log" : ^(NSString *message) { NSLog(@"%@", message); },
        @"run" : run,
        @"runOnce" : run,
        @"sysctl" : ^(NSString *name) { return or_null(sysctl_value(name)); },
        @"users" : @{@"desktopSessionsCount" : @1},
        @"version" : system_version(@"/"),
    };
    _context[@"system"][@"gestalt"] = ^{ return NSNull.null; };
    for (NSXMLElement *script in [_root elementsForName:@"script"]) {
        [_context evaluateScript:script.stringValue];
    }
}

- (NSDictionary *)targetForScripts {
    NSString *target = _target;
    struct statfs volume = {};
    statfs(target.fileSystemRepresentation, &volume);
    return @{
        @"mountpoint" : target,
        @"availableKilobytes" : @(volume.f_bavail * volume.f_bsize >> 10),
        @"systemVersion" : system_version(target),
        @"receiptForIdentifier" : ^(NSString *identifier) {
            PKReceipt *receipt = [PKReceipt receiptWithIdentifier:identifier volume:target];
            return receipt ? @{
                @"IFPkgIdentifier" : receipt.packageIdentifier,
                @"version" : receipt.packageVersion ?: @"",
                @"CFBundleShortVersionString" : receipt.packageVersion ?: @"",
            }
                           : (id)NSNull.null;
        },
    };
}

#pragma mark Choices

- (NSArray<NSXMLElement *> *)elements:(NSString *)name withIdentifier:(NSString *)identifier {
    NSMutableArray *elements = [NSMutableArray array];
    for (NSXMLElement *element in [_root elementsForName:name]) {
        if ([attribute(element, @"id") isEqualToString:identifier]) {
            [elements addObject:element];
        }
    }
    return elements;
}

- (PKPackageSpecifier *)packageWithIdentifier:(NSString *)identifier
                                     elements:(NSArray<NSXMLElement *> *)elements
                                       choice:(Choice *)choice {
    NSString *location = nil;
    for (NSXMLElement *element in [[self elements:@"pkg-ref" withIdentifier:identifier]
             arrayByAddingObjectsFromArray:elements]) {
        NSString *text = trim(element.stringValue);
        location = text.length ? text : location;
        NSString *active = attribute(element, @"active");
        if (active && ![_context evaluateScript:active].toBool) {
            return nil;
        }
        NSString *action = attribute(element, @"onConclusion");
        if (action.length && [action caseInsensitiveCompare:@"none"] != NSOrderedSame) {
            choice.restartAction = action;
        }
    }
    if (!location) {
        return nil;
    }
    location = [location hasPrefix:@"file:"] ? [location substringFromIndex:5] : location;
    location = [location hasPrefix:@"./"] ? [location substringFromIndex:2] : location;
    NSString *name = [location hasPrefix:@"#"] ? [location substringFromIndex:1] : location;
    NSURLComponents *url = [NSURLComponents componentsWithURL:[NSURL fileURLWithPath:_path]
                                      resolvingAgainstBaseURL:NO];
    url.fragment = name.stringByRemovingPercentEncoding ?: name;
    PKPackage *package = [PKPackage packageWithURL:url.URL];
    if (!package && ![location hasPrefix:@"#"]) {
        // Next to the product.
        package = [PKPackage packageWithPath:[_path.stringByDeletingLastPathComponent
                                                 stringByAppendingPathComponent:url.fragment]];
    }
    if (!package) {
        fprintf(stderr, "installer: Error - the package path specified was invalid: '%s'.\n", location.UTF8String);
        exit(1);
    }
    PKPackageSpecifier *specifier = [[PKPackageSpecifier alloc] initWithPackage:package];
    specifier.options = PKInstallPackageIgnoreDistributionCheck;
    return specifier;
}

- (NSArray<Choice *> *)choicesOfLines:(NSArray<NSXMLElement *> *)lines {
    NSMutableArray<NSDictionary *> *definitions = [NSMutableArray array];
    NSArray<Choice *> *choices = [self readLines:lines definitions:definitions];
    _state = [[_context evaluateScript:@(choices_script)]
        callWithArguments:@[ definitions, [self targetForScripts] ]];
    for (Choice *choice in flatten(choices)) {
        choice.state = _state;
    }
    // Which packages are active can depend on the choices.
    for (Choice *choice in flatten(choices)) {
        NSMutableArray *packages = [NSMutableArray array];
        for (NSXMLElement *element in [self elements:@"choice" withIdentifier:choice.identifier]) {
            for (NSXMLElement *reference in [element elementsForName:@"pkg-ref"]) {
                PKPackageSpecifier *package = [self packageWithIdentifier:attribute(reference, @"id") ?: @""
                                                                 elements:@[ reference ]
                                                                   choice:choice];
                if (package) {
                    [packages addObject:package];
                }
            }
        }
        choice.packages = packages;
    }
    return choices;
}

- (NSArray<Choice *> *)readLines:(NSArray<NSXMLElement *> *)lines
                     definitions:(NSMutableArray<NSDictionary *> *)definitions {
    NSMutableArray<Choice *> *choices = [NSMutableArray array];
    for (NSXMLElement *line in lines) {
        NSString *identifier = attribute(line, @"choice");
        NSArray<NSXMLElement *> *elements = [self elements:@"choice" withIdentifier:identifier ?: @""];
        if (!elements.count) {
            continue;
        }
        NSMutableDictionary *definition = [@{@"id" : identifier} mutableCopy];
        for (NSXMLElement *element in elements) {
            for (NSXMLNode *node in element.attributes) {
                definition[node.name] = node.stringValue;
            }
        }
        definition[@"title"] = [self localize:definition[@"title"]];
        definition[@"packages"] = @[];
        [definitions addObject:definition];
        Choice *choice = [Choice new];
        choice.identifier = identifier;
        choice.title = definition[@"title"];
        choice.summary = [self localize:definition[@"description"]];
        choice.children = [self readLines:[line elementsForName:@"line"] definitions:definitions];
        [choices addObject:choice];
    }
    return choices;
}

- (BOOL)applyChanges:(NSArray *)changes {
    NSArray<Choice *> *all = flatten(_choices);
    for (id change in changes) {
        BOOL toggles = [change isKindOfClass:NSString.class];
        if (!toggles && ![change isKindOfClass:NSDictionary.class]) {
            return NO;
        }
        NSString *identifier = toggles ? change : change[@"choiceIdentifier"];
        for (Choice *choice in all) {
            if (![choice.identifier isEqual:identifier]) {
                continue;
            }
            NSString *name = toggles ? @"selected" : change[@"choiceAttribute"];
            id value = toggles ? @(choice.selection != 1) : change[@"attributeSetting"];
            if ([name isEqual:@"selected"]) {
                [choice select:[value boolValue]];
            } else if ([@[ @"visible", @"enabled", @"customLocation" ] containsObject:name] && value) {
                [choice set:name to:value];
            }
        }
    }
    return YES;
}

- (NSArray<PKPackageSpecifier *> *)selectedPackages {
    if (_package) {
        return @[ _package ];
    }
    NSMutableArray<PKPackageSpecifier *> *packages = [NSMutableArray array];
    for (Choice *choice in flatten(_choices)) {
        // Only choices without children show the selection of their own packages.
        if (choice.children.count ? ![choice valueOf:@"selected"].toBool : choice.selection != 1) {
            continue;
        }
        JSValue *location = [choice valueOf:@"customLocation"];
        for (PKPackageSpecifier *package in choice.packages) {
            if (location.isString) {
                package.prefixPath = location.toString;
            }
            if (![packages containsObject:package]) {
                [packages addObject:package];
            }
        }
    }
    return packages;
}

- (NSString *)restartAction {
    NSArray *actions = @[ @"RecommendRestart", @"RequireLogout", @"RequireRestart", @"RequireShutdown" ];
    NSString *strongest = nil;
    for (Choice *choice in flatten(_choices)) {
        NSUInteger index = [actions indexOfObject:choice.restartAction ?: @""];
        if (index != NSNotFound && (!strongest || index > [actions indexOfObject:strongest])) {
            strongest = actions[index];
        }
    }
    return strongest ?: @"None";
}

#pragma mark Checks

- (BOOL)domain:(NSString *)name allowed:(BOOL)allowed {
    NSString *value = attribute([_root elementsForName:@"domains"].lastObject, name);
    return value ? value.boolValue : allowed;
}

- (BOOL)allowsAnyVolume {
    return [self domain:@"enable_anywhere" allowed:YES];
}

- (BOOL)allowsHome {
    return [self domain:@"enable_currentUserHome" allowed:NO];
}

- (BOOL)allowsSystem {
    return [self domain:@"enable_localSystem" allowed:YES];
}

- (NSString *)failureOf:(NSString *)check {
    for (NSXMLElement *element in [_root elementsForName:check]) {
        NSString *script = attribute(element, @"script");
        JSValue *reason = script ? [_state invokeMethod:@"check" withArguments:@[ script ]] : nil;
        if (reason && !reason.isNull) {
            return reason.toString;
        }
    }
    return nil;
}

- (NSString *)installationFailure {
    uint64_t memsize = 0;
    size_t size = sizeof(memsize);
    sysctlbyname("hw.memsize", &memsize, &size, NULL, 0);
    for (NSXMLElement *check in [_root elementsForName:@"installation-check"]) {
        for (NSXMLElement *ram in [check elementsForName:@"ram"]) {
            NSString *minGB = attribute(ram, @"min-gb");
            if (minGB.length && (double)memsize < minGB.doubleValue * (1024.0 * 1024.0 * 1024.0)) {
                return [NSString stringWithFormat:@"This software requires at least %@ GB of memory.", minGB];
            }
        }
    }
    return [self failureOf:@"installation-check"];
}

- (BOOL)bundleElementSatisfied:(NSXMLElement *)element {
    NSString *identifier = attribute(element, @"id");
    NSString *path = attribute(element, @"path");
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (path.length) {
        [candidates addObject:[_target stringByAppendingPathComponent:path]];
    }
    if (identifier.length && [attribute(element, @"search") boolValue] && [_target isEqualToString:@"/"]) {
        NSArray<NSURL *> *urls =
            CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)identifier, NULL));
        for (NSURL *url in urls) {
            if (url.path.length && ![candidates containsObject:url.path]) {
                [candidates addObject:url.path];
            }
        }
    }
    for (NSString *candidate in candidates) {
        NSBundle *bundle = [NSBundle bundleWithPath:candidate];
        if (!bundle) {
            continue;
        }
        if (identifier.length && ![bundle.bundleIdentifier isEqualToString:identifier]) {
            continue;
        }
        NSDictionary *info = bundle.infoDictionary;
        BOOL versionOK = YES;
        for (NSString *key in @[ @"CFBundleShortVersionString", @"CFBundleVersion", @"SourceVersion" ]) {
            NSString *required = attribute(element, key);
            if (!required.length) {
                continue;
            }
            NSString *actual = info[key];
            if (![actual isKindOfClass:NSString.class] || compare_versions(actual, required).intValue < 0) {
                versionOK = NO;
                break;
            }
        }
        if (versionOK) {
            return YES;
        }
    }
    return NO;
}

- (NSString *)volumeFailure {
    NSString *version = system_version(_target)[@"ProductVersion"];
    BOOL limited = NO, allowed = NO;
    for (NSXMLElement *check in [_root elementsForName:@"volume-check"]) {
        for (NSXMLElement *list in [check elementsForName:@"allowed-os-versions"]) {
            for (NSXMLElement *element in [list elementsForName:@"os-version"]) {
                NSString *minimum = attribute(element, @"min"), *before = attribute(element, @"before");
                limited = YES;
                allowed = allowed || ((!minimum || compare_versions(version ?: @"0", minimum).intValue >= 0) &&
                                      (!before || compare_versions(version ?: @"0", before).intValue < 0));
            }
        }
        for (NSXMLElement *required in [check elementsForName:@"required-bundles"]) {
            NSArray<NSXMLElement *> *bundles = [required elementsForName:@"bundle"];
            if (!bundles.count) {
                continue;
            }
            NSString *allAttr = attribute(required, @"all");
            BOOL requireAll = allAttr ? allAttr.boolValue : YES;
            BOOL satisfied = requireAll;
            for (NSXMLElement *bundle in bundles) {
                BOOL present = [self bundleElementSatisfied:bundle];
                if (requireAll && !present) {
                    satisfied = NO;
                    break;
                }
                if (!requireAll && present) {
                    satisfied = YES;
                    break;
                }
            }
            if (!satisfied) {
                NSString *description = attribute(required, @"description");
                return description.length ? ([self localize:description] ?: @"") : @"";
            }
        }
    }
    if (limited && !allowed) {
        return @"";
    }
    return [self failureOf:@"volume-check"];
}

@end
