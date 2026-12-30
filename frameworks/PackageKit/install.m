#import "PackageKit.h"
#include <removefile.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#import <CoreServices/CoreServices.h>
#import "bom.h"
#include "shove.h"

// What clients of installd see of an installation.
enum {
    STATE_PREPARING = 3,
    STATE_EXTRACTING = 4,
    STATE_RUNNING_PREINSTALL_SCRIPTS = 8,
    STATE_REMOVING_OBSOLETE_FILES = 9,
    STATE_MOVING_FILES = 16,
    STATE_RUNNING_POSTINSTALL_SCRIPTS = 18,
    STATE_REGISTERING_APPLICATIONS = 19,
    STATE_WRITING_RECEIPTS = 21,
};

static const NSTimeInterval apple_script_timeout = 300;

@interface PackageInstallation : NSObject
@property(strong) PKPackageSpecifier *specifier;
@property(strong) PKPackage *package;
// Where the package goes.
@property(copy) NSString *target;
// Where its files wait until they move there.
@property(copy) NSString *root;
@property(copy) NSString *scripts;
@property(copy) NSArray<PKBundleComponent *> *installedBundles;
@property(copy) NSArray<NSString *> *skippedPaths;
// The bundles on disk that new ones replace as a whole.
@property(copy) NSArray<NSString *> *replacedPaths;
@end

@implementation PackageInstallation

- (BOOL)skipsPath:(NSString *)path {
    for (NSString *skipped in _skippedPaths) {
        if ([path hasPrefix:skipped] &&
            (path.length == skipped.length || [path characterAtIndex:skipped.length] == '/')) {
            return YES;
        }
    }
    return NO;
}

@end

static BOOL file_exists(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0;
}

static BOOL is_newer(NSBundle *bundle, PKBundleComponent *component) {
    return [[PKBundleComponentVersion bundleComponentVersionWithOnDiskBundle:bundle]
               compare:component.bundleVersion] == NSOrderedDescending;
}

static NSError *posix_error(int code, NSString *path) {
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:@{NSFilePathErrorKey : path}];
}

static BOOL create_directory(NSString *path, mode_t mode, NSError **error) {
    return [NSFileManager.defaultManager createDirectoryAtPath:path
                                   withIntermediateDirectories:YES
                                                    attributes:@{NSFilePosixPermissions : @(mode)}
                                                         error:error];
}

@implementation PKInstallOperation {
    PKInstallRequest *_request;
    NSString *_token;
    NSString *_destination;
    NSString *_sandbox;
    NSArray<PackageInstallation *> *_installations;
    NSFileHandle *_log;
}

- (instancetype)initWithRequest:(PKInstallRequest *)request token:(NSString *)token {
    if ((self = [super init])) {
        _request = request;
        _token = [token copy];
        _destination = request.destinationPath.stringByStandardizingPath;
    }
    return self;
}

- (void)enter:(int)state package:(PKPackage *)package {
    @synchronized(self) {
        _state = state;
        _package = package;
    }
}

- (BOOL)run:(NSError **)error {
    if (geteuid() != 0) {
        if (error) {
            *error = install_error(PKInstallErrorAuthorizationRequired, nil, nil);
        }
        return NO;
    }
    if (![_request performPreflightCheckReturningError:error]) {
        return NO;
    }
    [self enter:STATE_PREPARING package:nil];
    NSString *sandboxes =
        [_destination stringByAppendingPathComponent:@"Library/InstallerSandboxes/.PKInstallSandboxManager"];
    if (!create_directory(sandboxes, 0755, error)) {
        return NO;
    }
    // One installation at a time. A sandbox that exists while this one has the lock was left by a crash.
    int lock = open(sandboxes.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    flock(lock, LOCK_EX);
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:sandboxes error:nil]) {
        [NSFileManager.defaultManager removeItemAtPath:[sandboxes stringByAppendingPathComponent:name] error:nil];
    }
    BOOL installed = [self installIn:[sandboxes stringByAppendingPathComponent:
                                                    [NSUUID.UUID.UUIDString stringByAppendingPathExtension:
                                                                                @"activeSandbox"]]
                               error:error];
    [NSFileManager.defaultManager removeItemAtPath:_sandbox error:nil];
    close(lock);
    return installed;
}

- (BOOL)installIn:(NSString *)sandbox error:(NSError **)error {
    _sandbox = sandbox;
    [self openLog];
    if (!create_directory(sandbox, 0700, error)) {
        return NO;
    }
    // Extracting into a directory takes a path without symbolic links.
    char resolved[PATH_MAX];
    if (realpath(sandbox.fileSystemRepresentation, resolved)) {
        _sandbox = @(resolved);
    }
    [self analyze];
    if (![self extract:error] || ![self resolveRootLinks:error] || ![self runScripts:@"preflight" error:error] ||
        ![self runScripts:@"preinstall" error:error] || ![self removeObsoleteFiles:error] ||
        ![self moveFiles:error] || ![self runScripts:@"postinstall" error:error] ||
        ![self runScripts:@"postflight" error:error] || ![self writeReceipts:error]) {
        return NO;
    }
    [self registerApplications];
    return YES;
}

#pragma mark Log

- (void)openLog {
    int fd = open("/private/var/log/install.log", O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    _log = fd < 0 ? NSFileHandle.fileHandleWithNullDevice
                  : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
}

- (void)log:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSString *line = [NSString stringWithFormat:@"%@ %@[%d]: PackageKit: %@\n", NSDate.date,
                                                NSProcessInfo.processInfo.processName, getpid(), message];
    [_log writeData:[line dataUsingEncoding:NSUTF8StringEncoding] error:nil];
}

#pragma mark Analysis

- (void)analyze {
    NSMutableArray *installations = [NSMutableArray array];
    for (PKPackageSpecifier *specifier in _request.packageSpecifiers) {
        PackageInstallation *installation = [PackageInstallation new];
        installation.specifier = specifier;
        installation.package = specifier.package;
        installation.target = [_destination stringByAppendingPathComponent:specifier.resolvedPrefixPath];
        installation.root = [[_sandbox stringByAppendingPathComponent:@"Root"]
            stringByAppendingPathComponent:specifier.resolvedPrefixPath];
        installation.scripts =
            [_sandbox stringByAppendingPathComponent:[NSString stringWithFormat:@"Scripts/%@.%lu",
                                                                                specifier.package.packageIdentifier,
                                                                                (unsigned long)installations.count]];
        [self analyzeBundlesOf:installation];
        [installations addObject:installation];
    }
    _installations = installations;
}

- (void)analyzeBundlesOf:(PackageInstallation *)installation {
    NSMutableArray<PKBundleComponent *> *installed = [NSMutableArray array];
    NSMutableArray<NSString *> *skipped = [NSMutableArray array], *replaced = [NSMutableArray array];
    NSMutableSet<PKBundleComponent *> *skippedBundles = [NSMutableSet set], *replacedBundles = [NSMutableSet set];
    [installation.package enumerateBundleComponentsUsingBlock:^(PKBundleComponent *component,
                                                                PKBundleComponent *parent, BOOL *stop) {
        (void)stop;
        NSString *path = [installation.target stringByAppendingPathComponent:component.bundlePath];
        BOOL exists = file_exists(path);
        NSBundle *existing = exists ? [NSBundle bundleWithPath:path] : nil;
        BOOL sameIdentifier = [existing.bundleIdentifier isEqual:component.identifier];
        BOOL onlyUpdates = component.overwriteAction == PKOverwriteActionUpdate ||
                           component.overwriteAction == PKOverwriteActionAtomicUpdate;
        BOOL withinReplaced = parent && [replacedBundles containsObject:parent];
        // A bundle in one that is replaced as a whole cannot stay.
        BOOL skip = (parent && [skippedBundles containsObject:parent]) || (onlyUpdates && !exists) ||
                    (existing && (sameIdentifier || !component.strictIdentifier) && component.versionChecked &&
                     !withinReplaced && is_newer(existing, component));
        if (skip) {
            [self log:@"Skipping component %@ because the one at %@ is newer or missing", component.identifier, path];
            [skippedBundles addObject:component];
            [skipped addObject:component.bundlePath];
            return;
        }
        [installed addObject:component];
        BOOL replaces = component.overwriteAction == PKOverwriteActionUpgrade ||
                        component.overwriteAction == PKOverwriteActionAtomicUpdate;
        if (replaces || withinReplaced) {
            [replacedBundles addObject:component];
        }
        if (replaces && !parent && sameIdentifier) {
            [replaced addObject:path];
        }
    }];
    installation.installedBundles = installed;
    installation.skippedPaths = skipped;
    installation.replacedPaths = replaced;
}

#pragma mark Extraction

static NSString *payload_member(PKPackage *package) {
    return [package sizeOfMember:@"LargeSegmentedPayload"] ? @"LargeSegmentedPayload" : @"Payload";
}

- (BOOL)extract:(NSError **)error {
    uint64_t total = 1;
    for (PackageInstallation *installation in _installations) {
        total += [installation.package sizeOfMember:payload_member(installation.package)];
    }
    __block uint64_t extracted = 0;
    for (PackageInstallation *installation in _installations) {
        PKPackage *package = installation.package;
        [self enter:STATE_EXTRACTING package:package];
        [self log:@"Extracting %@ (%@)", package.packageIdentifier, package.fileURL.path];
        uint64_t before = extracted;
        extraction files = {
            .preserve_owner = true,
            .includes = ^bool(const char *path) { return ![installation skipsPath:@(path)]; },
            .progress =
                ^(uint64_t size) {
                    extracted = before + size;
                    self->_progress = 80.0 * (double)extracted / (double)total;
                },
        };
        if (![self extractMember:payload_member(package)
                              of:package
                              to:installation.root
                            mode:0755
                         options:files
                           error:error] ||
            ![self extractMember:@"Scripts"
                              of:package
                              to:installation.scripts
                            mode:0700
                         options:(extraction){}
                           error:error]) {
            return NO;
        }
    }
    return YES;
}

- (BOOL)extractMember:(NSString *)name
                   of:(PKPackage *)package
                   to:(NSString *)directory
                 mode:(mode_t)mode
              options:(extraction)options
                error:(NSError **)error {
    NSError *issue;
    if (!create_directory(directory, mode, &issue)) {
        if (error) {
            *error = install_error(PKInstallErrorExtractionFailed, package, @{NSUnderlyingErrorKey : issue});
        }
        return NO;
    }
    if (![package sizeOfMember:name]) {
        return YES;
    }
    payload *content = [package openMember:name];
    options.directory = directory.fileSystemRepresentation;
    char *reason = content ? payload_extract(content, &options) : strdup("The archive is damaged");
    if (!reason) {
        return YES;
    }
    [self log:@"Extracting %@ of %@ failed: %s", name, package.packageIdentifier, reason];
    if (error) {
        *error = install_error(PKInstallErrorExtractionFailed, package,
                               @{NSLocalizedFailureReasonErrorKey : @(reason)});
    }
    free(reason);
    return NO;
}

// Packages can have files in the directories of the volume that are symbolic links into /private.
- (BOOL)resolveRootLinks:(NSError **)error {
    NSString *root = [_sandbox stringByAppendingPathComponent:@"Root"];
    for (NSString *name in @[ @"tmp", @"var", @"etc" ]) {
        NSString *source = [root stringByAppendingPathComponent:name];
        NSString *link = [_destination stringByAppendingPathComponent:name];
        NSString *target = [[root stringByAppendingPathComponent:@"private"] stringByAppendingPathComponent:name];
        struct stat existing, incoming;
        if (lstat(link.fileSystemRepresentation, &existing) || !S_ISLNK(existing.st_mode) ||
            lstat(source.fileSystemRepresentation, &incoming) || !S_ISDIR(incoming.st_mode)) {
            continue;
        }
        if (!create_directory(target, 0755, error) || ![self merge:source into:target error:error] ||
            rmdir(source.fileSystemRepresentation)) {
            return NO;
        }
    }
    return YES;
}

#pragma mark Scripts

- (BOOL)runScripts:(NSString *)type error:(NSError **)error {
    BOOL before = [type hasPrefix:@"pre"];
    PKInstallPackageOptions skip =
        before ? PKInstallPackageSkipPreinstallScripts : PKInstallPackageSkipPostinstallScripts;
    _progress = before ? 80 : 90;
    for (PackageInstallation *installation in _installations) {
        if ([installation.specifier hasInstallPackageOptions:skip]) {
            continue;
        }
        [self enter:before ? STATE_RUNNING_PREINSTALL_SCRIPTS : STATE_RUNNING_POSTINSTALL_SCRIPTS
            package:installation.package];
        PKScript *script = installation.package.looseComponent.scripts[type];
        if (script && ![self runScript:script target:installation.target of:installation error:error]) {
            return NO;
        }
        for (PKBundleComponent *component in installation.installedBundles) {
            script = component.scripts[type];
            NSString *target = [installation.target stringByAppendingPathComponent:component.bundlePath];
            if (script && ![self runScript:script target:target of:installation error:error]) {
                return NO;
            }
        }
    }
    return YES;
}

- (BOOL)runScript:(PKScript *)script
           target:(NSString *)target
               of:(PackageInstallation *)installation
            error:(NSError **)error {
    PKPackage *package = installation.package;
    NSString *path = [installation.scripts stringByAppendingPathComponent:relative_path(script.path)];
    NSString *temporary = [_sandbox stringByAppendingPathComponent:@"Temporary"];
    create_directory(temporary, 0700, nil);

    NSDictionary<NSString *, NSString *> *inherited = NSProcessInfo.processInfo.environment;
    NSMutableDictionary<NSString *, NSString *> *environment = [NSMutableDictionary dictionary];
    for (NSString *name in @[ @"COMMAND_MODE", @"HOME", @"USER", @"LANG", @"PYTHONNOUSERSITE", @"COMMAND_LINE_INSTALL" ]) {
        environment[name] = inherited[name];
    }
    [environment addEntriesFromDictionary:@{
        @"PATH" : @"/bin:/sbin:/usr/bin:/usr/sbin:/usr/libexec",
        @"TMPDIR" : temporary,
        @"INSTALLER_TEMP" : temporary,
        @"INSTALLER_SECURE_TEMP" : temporary,
        @"SHARED_INSTALLER_TEMP" : temporary,
        @"INSTALLER_PAYLOAD_DIR" : installation.root,
        @"SCRIPT_NAME" : path.lastPathComponent,
        @"PACKAGE_PATH" : package.fileURL.path,
        @"INSTALL_PKG_SESSION_ID" : package.packageIdentifier,
        @"DSTVOLUME" : _destination,
        @"DSTROOT" : target,
    }];

    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = @[ package.fileURL.path, target, _destination, @"/" ];
    task.environment = environment;
    task.currentDirectoryURL = [NSURL fileURLWithPath:installation.scripts isDirectory:YES];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = _log;
    task.standardError = _log;
    [self log:@"Executing script \"%@\" of %@", script.path, package.packageIdentifier];
    NSError *issue;
    if ([task launchAndReturnError:&issue]) {
        NSTimeInterval timeout =
            script.timeout ?: (_request.containsAppleSoftwareOnly ? apple_script_timeout : 0);
        dispatch_block_t expire = dispatch_block_create(0, ^{ kill(task.processIdentifier, SIGKILL); });
        if (timeout) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), expire);
        }
        [task waitUntilExit];
        dispatch_block_cancel(expire);
        if (task.terminationReason == NSTaskTerminationReasonExit && task.terminationStatus == 0) {
            return YES;
        }
        issue = [NSError errorWithDomain:NSPOSIXErrorDomain
                                    code:task.terminationStatus
                                userInfo:@{
                                    NSLocalizedFailureReasonErrorKey : [NSString
                                        stringWithFormat:task.terminationReason == NSTaskTerminationReasonExit
                                                             ? @"%@ exited with status %d."
                                                             : @"%@ was stopped by signal %d.",
                                                         script.path, task.terminationStatus],
                                }];
    }
    [self log:@"Script \"%@\" of %@ failed: %@", script.path, package.packageIdentifier, issue];
    if (error) {
        *error = install_error(PKInstallErrorScriptFailed, package, @{NSUnderlyingErrorKey : issue});
    }
    return NO;
}

#pragma mark Files

- (BOOL)removeObsoleteFiles:(NSError **)error {
    NSString *trash = [_sandbox stringByAppendingPathComponent:@"Trash"];
    if (!create_directory(trash, 0700, error)) {
        return NO;
    }
    NSUInteger count = 0;
    for (PackageInstallation *installation in _installations) {
        [self enter:STATE_REMOVING_OBSOLETE_FILES package:installation.package];
        for (NSString *path in installation.replacedPaths) {
            NSString *target = [trash stringByAppendingPathComponent:@(count++).stringValue];
            if (!move_file(path.fileSystemRepresentation, target.fileSystemRepresentation) && errno != ENOENT) {
                return [self failToMove:path code:errno error:error];
            }
        }
        [self removeFilesOfOlderPackageOf:installation];
    }
    return YES;
}

- (void)removeFilesOfOlderPackageOf:(PackageInstallation *)installation {
    PKPackage *package = installation.package;
    BOOL hasBundles = NO;
    for (PKComponent *component in package.components) {
        if ([component isKindOfClass:PKBundleComponent.class]) {
            hasBundles = YES;
            if (((PKBundleComponent *)component).overwriteAction != PKOverwriteActionMerge) {
                return;
            }
        }
    }
    PKReceipt *receipt = hasBundles ? [PKReceipt receiptWithIdentifier:package.packageIdentifier volume:_destination] : nil;
    NSArray<BOMFile *> *files = receipt.BOMData ? bom_files(receipt.BOMData) : nil;
    NSArray<BOMFile *> *newFiles = files && package.BOMData ? bom_files(package.BOMData) : nil;
    if (!newFiles) {
        return;
    }
    NSMutableSet<NSString *> *kept = [NSMutableSet set];
    for (BOMFile *file in newFiles) {
        [kept addObject:[installation.target stringByAppendingPathComponent:file.path]];
    }
    NSString *target = [_destination stringByAppendingPathComponent:relative_path(receipt.installPrefixPath ?: @"")];
    for (BOMFile *file in files.reverseObjectEnumerator) {
        NSString *path = [target stringByAppendingPathComponent:file.path];
        if ([kept containsObject:path] || [self package:package retains:file.path] ||
            [installation skipsPath:file.path]) {
            continue;
        }
        if (file.type != BOMFileTypeDirectory) {
            unlink(path.fileSystemRepresentation);
        } else if (rmdir(path.fileSystemRepresentation) && errno == ENOTEMPTY &&
                   [[NSFileManager.defaultManager contentsOfDirectoryAtPath:path
                                                                      error:nil] isEqual:@[ @".DS_Store" ]]) {
            removefile(path.fileSystemRepresentation, NULL, REMOVEFILE_RECURSIVE);
        }
    }
}

- (BOOL)package:(PKPackage *)package retains:(NSString *)path {
    for (NSString *retained in package.packageInfo.retainedPaths) {
        if ([retained hasSuffix:@"*"] ? [path hasPrefix:[retained substringToIndex:retained.length - 1]]
                                      : [path isEqualToString:retained]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)moveFiles:(NSError **)error {
    [self enter:STATE_MOVING_FILES package:_installations.lastObject.package];
    return [self merge:[_sandbox stringByAppendingPathComponent:@"Root"] into:_destination error:error];
}

- (BOOL)merge:(NSString *)source into:(NSString *)target error:(NSError **)error {
    char failed[PATH_MAX];
    return merge_directory(source.fileSystemRepresentation, target.fileSystemRepresentation,
                           !_request.containsAppleSoftwareOnly, failed) ||
           [self failToMove:@(failed) code:errno error:error];
}

- (BOOL)failToMove:(NSString *)path code:(int)code error:(NSError **)error {
    [self log:@"Moving files to %@ failed: %s", path, strerror(code)];
    if (error) {
        *error = install_error(PKInstallErrorMoveFailed, nil,
                               @{NSFilePathErrorKey : path, NSUnderlyingErrorKey : posix_error(code, path)});
    }
    return NO;
}

#pragma mark Completion

- (BOOL)writeReceipts:(NSError **)error {
    NSString *directory = [PKReceipt storageDirectoryOnVolume:_destination
                                                appleSoftware:_request.containsAppleSoftwareOnly];
    if (!create_directory(directory, 0755, error)) {
        return NO;
    }
    for (PackageInstallation *installation in _installations) {
        PKPackage *package = installation.package;
        [self enter:STATE_WRITING_RECEIPTS package:package];
        NSData *files = package.BOMData;
        if (!files) {
            continue;
        }
        NSMutableDictionary *attributes = [@{
            @"InstallDate" : NSDate.date,
            @"InstallPrefixPath" : installation.specifier.resolvedPrefixPath,
            @"InstallProcessName" : NSProcessInfo.processInfo.processName,
            @"InstallToken" : _token,
            @"PackageFileName" : package.fileURL.lastPathComponent,
            @"PackageIdentifier" : package.packageIdentifier,
        } mutableCopy];
        attributes[@"PackageVersion"] = package.packageVersion;
        attributes[@"PackageGroups"] = package.packageInfo.groups.count ? package.packageInfo.groups : nil;
        NSData *receipt = [NSPropertyListSerialization dataWithPropertyList:attributes
                                                                     format:NSPropertyListBinaryFormat_v1_0
                                                                    options:0
                                                                      error:error];
        NSString *path = [directory stringByAppendingPathComponent:package.packageIdentifier];
        if (!receipt || ![self write:files to:[path stringByAppendingPathExtension:@"bom"] error:error] ||
            ![self write:receipt to:[path stringByAppendingPathExtension:@"plist"] error:error]) {
            return NO;
        }
    }
    return YES;
}

- (BOOL)write:(NSData *)data to:(NSString *)path error:(NSError **)error {
    if (![data writeToFile:path options:NSDataWritingAtomic error:error]) {
        return NO;
    }
    chmod(path.fileSystemRepresentation, 0644);
    return YES;
}

- (void)registerApplications {
    for (PackageInstallation *installation in _installations) {
        [self enter:STATE_REGISTERING_APPLICATIONS package:installation.package];
        for (PKBundleComponent *component in installation.installedBundles) {
            if ([component.bundlePath.pathExtension isEqualToString:@"app"]) {
                NSURL *url = [NSURL
                    fileURLWithPath:[installation.target stringByAppendingPathComponent:component.bundlePath]
                        isDirectory:YES];
                LSRegisterURL((__bridge CFURLRef)url, true);
            }
        }
    }
}

@end
