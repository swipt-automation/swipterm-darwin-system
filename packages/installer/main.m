#include <pwd.h>
#include <sys/mount.h>
#include <sys/stat.h>
#import "installer.h"
#include "signature.h"

static const char log_path[] = "/private/var/log/install.log";

[[noreturn]] static void usage(void) {
    fputs("Usage: installer [-help] [-dominfo] [-volinfo] [-pkginfo] [-allowUntrusted] [-dumplog]\n"
          "                 [-verbose | -verboseR] [-vers] [-config] [-plist]\n"
          "                 [-file <pathToFile>] [-lang <ISOLanguageCode>] [-listiso]\n"
          "                 [-showChoicesXML] [-applyChoiceChangesXML <pathToFile>]\n"
          "                 [-showChoicesAfterApplyingChangesXML <pathtoFile>]\n"
          "                 -pkg <pathToPackage>\n"
          "                 -target <[DomainKey|MountPoint]>\n",
          stderr);
    exit(1);
}

[[noreturn]] static void fail(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "installer: %s\n", message.UTF8String);
    exit(1);
}

typedef enum { TERSE, VERBOSE, READABLE } verbosity;

@interface InstallReporter : NSObject <PKInstallClientDelegate> {
  @public
    Distribution *distribution;
    verbosity verbosity;
    BOOL upgrades;
    BOOL dumps_log;
    off_t log_size;
    int state;
}
@end

static void print_plist(id object) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:object
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    fwrite(data.bytes, 1, data.length, stdout);
}

static NSString *phase_name(int state) {
    switch (state) {
    case 3:
        return @"Preparing for installation…";
    case 4:
        return @"Writing files…";
    case 9:
    case 16:
        return @"Moving items into place…";
    case 8:
    case 18:
        return @"Running package scripts…";
    case 19:
        return @"Registering updated applications…";
    case 21:
        return @"Validating packages…";
    default:
        return nil;
    }
}

@implementation InstallReporter

- (void)dumpLog {
    FILE *log = dumps_log ? fopen(log_path, "r") : NULL;
    if (!log) {
        return;
    }
    fseeko(log, log_size, SEEK_SET);
    char buffer[4096];
    for (size_t size; (size = fread(buffer, 1, sizeof(buffer), log)) > 0;) {
        fwrite(buffer, 1, size, stderr);
    }
    fclose(log);
}

- (void)installClient:(id)client
         currentState:(int)current
              package:(id)package
             progress:(double)progress
        timeRemaining:(double)remaining {
    (void)client;
    (void)package;
    (void)remaining;
    NSString *phase = current == state ? nil : phase_name(current);
    state = current;
    if (verbosity == READABLE) {
        if (phase) {
            printf("installer:PHASE:%s\ninstaller:STATUS:\n", phase.UTF8String);
        }
        if (progress >= 0) {
            printf("installer:%%%f\n", progress);
        }
    } else if (verbosity == VERBOSE && phase) {
        printf("installer: %s.....\n", phase.UTF8String);
    }
    fflush(stdout);
}

- (void)installClient:(id)client didFailWithError:(NSError *)error {
    (void)client;
    [self dumpLog];
    fflush(stdout);
    NSString *reason = error.localizedFailureReason ?: [error.userInfo[NSUnderlyingErrorKey] localizedFailureReason];
    fprintf(stderr, "installer: The %s failed. (%s%s%s)\n", upgrades ? "upgrade" : "install",
            error.localizedDescription.UTF8String, reason ? " " : "", reason.UTF8String ?: "");
    exit(1);
}

- (void)installClientDidFinish:(id)client {
    (void)client;
    [self dumpLog];
    if (verbosity == READABLE) {
        puts("installer:%100.000000\ninstaller:PHASE:The software was installed successfully.");
    }
    printf("installer: The %s was successful.\n", upgrades ? "upgrade" : "install");
    NSString *action = @{
        @"RecommendRestart" : @"recommends restarting now",
        @"RequireLogout" : @"requires logging out now",
        @"RequireRestart" : @"requires restarting now",
        @"RequireShutdown" : @"requires shutting down now",
    }[distribution.restartAction];
    if (action) {
        printf("installer: The install %s.\n", action.UTF8String);
    }
    exit(0);
}

@end

#pragma mark Information

static void print_packages(Distribution *distribution, BOOL verbose, BOOL plist) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableArray<Choice *> *choices = [distribution.choices mutableCopy];
    NSString *title = distribution.title ?: @"";
    if (!choices) {
        PKPackageInfo *info = distribution.selectedPackages.firstObject.package.packageInfo;
        [items addObject:@{
            @"title" : title,
            @"size" : @(info.payloadInstallSize >> 10),
            @"authenticates" : @(info.authLevel > 0),
            @"installs" : @YES,
        }];
    } else {
        [items addObject:@{@"title" : title}];
    }
    while (choices.count) {
        Choice *choice = choices[0];
        [choices replaceObjectsInRange:NSMakeRange(0, 1) withObjectsFromArray:choice.children];
        [items addObject:@{
            @"title" : choice.title ?: @"",
            @"description" : choice.summary ?: @"",
            @"size" : @(choice.size),
            @"restarts" : @([choice.restartAction isEqualToString:@"RequireRestart"]),
            @"installs" : @(choice.children.count == 0),
        }];
    }
    if (plist) {
        NSMutableArray *list = [NSMutableArray array];
        for (NSDictionary *item in items) {
            [list addObject:@{@"Package" : item[@"title"]}];
        }
        print_plist(list);
        return;
    }
    if (verbose) {
        puts("\nPackage information:");
    }
    for (NSDictionary *item in items) {
        const char *name = [item[@"title"] UTF8String];
        if (!verbose) {
            puts(name);
            continue;
        }
        BOOL installs = [item[@"installs"] boolValue];
        printf("\n%-17s : %s\n%-17s : %s\n%-17s : %s\n%-17s : %llu KB\n%-17s : %s\n%-17s : %s\n%-17s : %s\n%-17s : %s\n",
               "Package", name, "Status", installs ? "Install" : "MetaPackage", "Will Restart",
               [item[@"restarts"] boolValue] ? "YES" : "NO", "Size", [item[@"size"] unsignedLongLongValue],
               "Must Authenticate", [item[@"authenticates"] boolValue] ? "YES" : "NO", "Title", name, "Description",
               [item[@"description"] UTF8String] ?: "", "Message",
               installs ? "" : "MetaPackage information only, it is not installed");
    }
}

static void print_volumes(Distribution *distribution, BOOL verbose, BOOL plist) {
    struct statfs *volumes;
    int count = getmntinfo(&volumes, MNT_NOWAIT);
    NSMutableArray *list = [NSMutableArray array];
    if (verbose) {
        puts("\nVolume information:");
    }
    for (int index = 0; index < count; ++index) {
        const struct statfs *volume = &volumes[index];
        BOOL is_root = strcmp(volume->f_mntonname, "/") == 0;
        if (!(volume->f_flags & MNT_LOCAL) || (!is_root && volume->f_flags & MNT_DONTBROWSE)) {
            continue;
        }
        BOOL enabled = is_root ? distribution.allowsSystem || distribution.allowsAnyVolume
                               : distribution.allowsAnyVolume && !(volume->f_flags & MNT_RDONLY);
        if (!verbose) {
            if (enabled) {
                [list addObject:@{@"MountPoint" : @(volume->f_mntonname)}];
            }
            continue;
        }
        NSString *name = [NSFileManager.defaultManager displayNameAtPath:@(volume->f_mntonname)];
        NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)(volume->f_blocks * volume->f_bsize)
                                                        countStyle:NSByteCountFormatterCountStyleFile];
        const char *device = volume->f_mntfromname;
        printf("\n%-15s : %s\n%-15s : %s\n%-15s : %s\n%-15s : %s\n%-15s : %s\n%-15s : %s\n%-15s : %s\n", "Status",
               enabled ? "Enabled" : "Disabled", "Volume", name.UTF8String, "Size", size.UTF8String, "MountPoint",
               volume->f_mntonname, "Device Node", strncmp(device, "/dev/", 5) == 0 ? device + 5 : device,
               "FileSystem Kind", @(volume->f_fstypename).uppercaseString.UTF8String, "Message", "");
    }
    if (plist) {
        print_plist(list);
    } else {
        for (NSDictionary *item in list) {
            puts([item[@"MountPoint"] UTF8String]);
        }
    }
}

static void print_domains(Distribution *distribution, BOOL verbose, BOOL plist) {
    NSMutableArray *list = [NSMutableArray array];
    if (distribution.allowsHome) {
        [list addObject:@[ @"CurrentUserHomeDirectory", NSHomeDirectory() ]];
    }
    if (distribution.allowsSystem && distribution.choices) {
        [list addObject:@[ @"LocalSystem", @"/" ]];
    }
    if (plist) {
        NSMutableArray *domains = [NSMutableArray array];
        for (NSArray *domain in list) {
            [domains addObject:@{@"Domain" : domain[0]}];
        }
        print_plist(domains);
        return;
    }
    if (verbose) {
        puts("\nDomain information:");
    }
    for (NSArray<NSString *> *domain in list) {
        if (verbose) {
            printf("\n%-15s : %s\n%-15s : %s\n%-15s : Enabled\n", "Domain", domain[0].UTF8String, "BasePath",
                   domain[1].UTF8String, "Status");
        } else {
            puts(domain[0].UTF8String);
        }
    }
}

static NSDictionary *describe_choice(Choice *choice) {
    NSMutableArray *children = [NSMutableArray array], *packages = [NSMutableArray array];
    for (Choice *child in choice.children) {
        [children addObject:describe_choice(child)];
    }
    for (PKPackageSpecifier *specifier in choice.packages) {
        [packages addObject:[NSString stringWithFormat:@"file://localhost%@", specifier.package.fileURL.path]];
    }
    NSMutableDictionary *item = [@{
        @"childItems" : children,
        @"choiceIdentifier" : choice.identifier,
        @"choiceIsEnabled" : @(choice.isEnabled),
        @"choiceIsSelected" : @(choice.selection),
        @"choiceIsVisible" : @(choice.isVisible),
        @"choiceSizeInKilobytes" : @(choice.size),
        @"pathsOfActivePackagesInChoice" : packages,
    } mutableCopy];
    item[@"choiceTitle"] = choice.title;
    item[@"choiceDescription"] = choice.summary;
    return item;
}

static void print_choices(Distribution *distribution) {
    NSString *title = distribution.title ?: @"";
    NSMutableArray *children = [NSMutableArray array];
    for (Choice *choice in distribution.choices) {
        [children addObject:describe_choice(choice)];
    }
    NSSet *selections = [NSSet setWithArray:[children valueForKey:@"choiceIsSelected"]];
    print_plist(@[ @{
        @"childItems" : children,
        @"choiceIdentifier" : [@"__ROOT_CHOICE_IDENT_" stringByAppendingString:title],
        @"choiceIsEnabled" : @YES,
        @"choiceIsSelected" : selections.count == 1 ? selections.anyObject : @-1,
        @"choiceIsVisible" : @YES,
        @"choiceSizeInKilobytes" : @0,
        @"choiceTitle" : title,
        @"pathsOfActivePackagesInChoice" : @[],
    } ]);
}

static void print_choice_changes(Distribution *distribution) {
    NSMutableArray<Choice *> *choices = [distribution.choices mutableCopy];
    NSMutableArray *changes = [NSMutableArray array];
    while (choices.count) {
        Choice *choice = choices[0];
        [choices replaceObjectsInRange:NSMakeRange(0, 1) withObjectsFromArray:choice.children];
        NSDictionary<NSString *, id> *settings = @{
            @"visible" : @(choice.isVisible),
            @"enabled" : @(choice.isEnabled),
            @"selected" : @(choice.selection),
        };
        for (NSString *name in @[ @"visible", @"enabled", @"selected" ]) {
            [changes addObject:@{
                @"attributeSetting" : settings[name],
                @"choiceAttribute" : name,
                @"choiceIdentifier" : choice.identifier,
            }];
        }
    }
    print_plist(changes);
}

#pragma mark Installation

static NSString *resolve_target(NSString *target) {
    if (!target) {
        return nil;
    }
    if ([target isEqualToString:@"LocalSystem"]) {
        return @"/";
    }
    if ([target isEqualToString:@"CurrentUserHomeDirectory"]) {
        // The user that sudo(8) runs this for.
        const char *user = getenv("SUDO_USER");
        struct passwd *entry = user ? getpwnam(user) : NULL;
        return entry ? @(entry->pw_dir) : NSHomeDirectory();
    }
    struct statfs volume;
    NSString *device = [target hasPrefix:@"/dev/"] ? target : nil;
    if (device) {
        struct statfs *volumes;
        int count = getmntinfo(&volumes, MNT_NOWAIT);
        for (int index = 0; index < count; ++index) {
            if (strcmp(volumes[index].f_mntfromname, device.fileSystemRepresentation) == 0) {
                return @(volumes[index].f_mntonname);
            }
        }
    }
    if (device || statfs(target.fileSystemRepresentation, &volume) != 0) {
        fail(@"Error trying to locate volume at %@", target);
    }
    return @(volume.f_mntonname);
}

static NSArray *read_changes(NSString *path) {
    NSArray *changes = [NSArray arrayWithContentsOfFile:path];
    if (!changes) {
        fail(@"choices file '%@' either could not be found or was malformed.", path);
    }
    return changes;
}

static void check_trust(NSString *path, BOOL allows_untrusted) {
    xar_t archive = xar_open(path.fileSystemRepresentation, READ);
    trust_level level = archive ? archive_trust(archive, NULL) : TRUST_NOT_SIGNED;
    if (archive) {
        xar_close(archive);
    }
    if (level == TRUST_INVALID_SIGNATURE) {
        fail(@"Error - The package “%@” has an invalid signature.", path.lastPathComponent);
    }
    if (level != TRUST_NOT_SIGNED && level < TRUST_SYSTEM && !allows_untrusted) {
        fail(@"Certificate used to sign package is not trusted. Use -allowUntrusted to override.");
    }
}

[[noreturn]] static void install(InstallReporter *reporter, NSString *target, NSString *requested) {
    Distribution *distribution = reporter->distribution;
    if (geteuid() != 0) {
        fail(@"Must be run as root to install this package.");
    }
    printf("installer: Package name is %s\n", distribution.title.UTF8String ?: "");
    BOOL home = [requested isEqualToString:@"CurrentUserHomeDirectory"];
    BOOL allowed = home                             ? distribution.allowsHome
                   : [target isEqualToString:@"/"] ? distribution.allowsSystem || distribution.allowsAnyVolume
                                                    : distribution.allowsAnyVolume;
    NSString *failure = [distribution installationFailure];
    if (failure) {
        fail(@"Error - %@", failure.length ? failure
                                          : @"This package is incompatible with this version of macOS. Contact the "
                                            @"developer for support.");
    }
    failure = allowed ? [distribution volumeFailure] : @"";
    if (failure) {
        fail(@"Cannot install on volume %@ because it is disabled.%@%@", target, failure.length ? @"\ninstaller: " : @"",
             failure);
    }
    NSArray<PKPackageSpecifier *> *packages = distribution.selectedPackages;
    for (PKPackageSpecifier *specifier in packages) {
        reporter->upgrades =
            reporter->upgrades || [PKReceipt receiptWithIdentifier:specifier.package.packageIdentifier volume:target];
    }
    printf("installer: %s at base path %s\n", reporter->upgrades ? "Upgrading" : "Installing", target.UTF8String);
    fflush(stdout);
    PKInstallRequest *request = [PKInstallRequest requestWithPackages:packages destination:target];
    // The trust of the archive was checked, and one without a signature is fine here.
    request.minimumRequiredTrustLevel = 0;
    setenv("COMMAND_LINE_INSTALL", "1", 1);
    struct stat log;
    reporter->log_size = stat(log_path, &log) == 0 ? log.st_size : 0;
    NSError *error = nil;
    PKInstallClient *client = [[PKInstallClient alloc] initWithRequest:request delegate:reporter error:&error];
    if (!client) {
        fail(@"Error - %@", error.localizedDescription);
    }
    CFRunLoopRun();
    exit(1);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSArray<NSString *> *flags = @[
            @"help", @"dominfo", @"volinfo", @"pkginfo", @"allowUntrusted", @"dumplog", @"verbose", @"verboseR", @"vers",
            @"config", @"plist", @"listiso", @"showChoicesXML", @"showChoiceChangesXML"
        ];
        NSDictionary<NSString *, NSString *> *parameters = @{
            @"pkg" : @"Package",
            @"package" : @"Package",
            @"target" : @"Target",
            @"tgt" : @"Target",
            @"file" : @"File",
            @"lang" : @"Language",
            @"query" : @"Query",
            @"applyChoiceChangesXML" : @"ApplyChanges",
            @"showChoicesAfterApplyingChangesXML" : @"ShowChanges",
        };
        NSMutableSet<NSString *> *set = [NSMutableSet set];
        NSMutableDictionary<NSString *, NSString *> *values = [NSMutableDictionary dictionary];
        for (int index = 1; index < argc; ++index) {
            NSString *option = @(argv[index]);
            NSString *name = [option hasPrefix:@"-"] ? [option substringFromIndex:1] : @"";
            if ([flags containsObject:name]) {
                [set addObject:name];
            } else if (parameters[name] && index + 1 < argc) {
                values[parameters[name]] = @(argv[++index]);
            } else {
                fprintf(stderr, "installer: invalid option %s\n", argv[index]);
                usage();
            }
        }
        if ([set containsObject:@"vers"]) {
            puts("\n\tCommand line installer (installer) v. 1.5.0\n\tCopyright (c) 1999-2006 Apple Computer, Inc.");
            return 0;
        }
        if ([set containsObject:@"help"] || argc == 1) {
            usage();
        }
        if ([set containsObject:@"listiso"]) {
            for (NSString *code in [NSLocale.ISOLanguageCodes sortedArrayUsingSelector:@selector(compare:)]) {
                puts(code.UTF8String);
            }
            return 0;
        }
        if (values[@"File"]) {
            NSDictionary *configuration = [NSDictionary dictionaryWithContentsOfFile:values[@"File"]];
            if (!configuration) {
                fail(@"Error reading configuration file : %@", values[@"File"]);
            }
            [values addEntriesFromDictionary:configuration];
        }
        BOOL verbose = [set containsObject:@"verbose"], plist = [set containsObject:@"plist"];
        if (verbose && [set containsObject:@"verboseR"]) {
            fail(@"Error conflicting parameters -verbose and -verboseR.");
        }
        NSString *path = values[@"Package"], *requested = values[@"Target"];
        if (!path) {
            fail(@"Error a package must be specified.");
        }
        if ([set containsObject:@"config"]) {
            NSMutableDictionary *configuration = [NSMutableDictionary dictionaryWithObject:path forKey:@"Package"];
            configuration[@"Target"] = requested;
            print_plist(configuration);
            return 0;
        }
        NSString *target = resolve_target(requested);
        NSString *absolute = [NSURL fileURLWithPath:path].path;
        Distribution *distribution = [[Distribution alloc] initWithPath:absolute
                                                                 target:target ?: @"/"
                                                               language:values[@"Language"]];
        if (!distribution) {
            fail(@"Error - the package path specified was invalid: '%@'.", path);
        }
        if ([set containsObject:@"pkginfo"]) {
            print_packages(distribution, verbose, plist);
            return 0;
        }
        if ([set containsObject:@"volinfo"]) {
            print_volumes(distribution, verbose, plist);
            return 0;
        }
        if ([set containsObject:@"dominfo"]) {
            print_domains(distribution, verbose, plist);
            return 0;
        }
        if (values[@"Query"]) {
            if (![values[@"Query"] isEqualToString:@"RestartAction"]) {
                fail(@"invalid option %@", values[@"Query"]);
            }
            puts(distribution.restartAction.UTF8String);
            return 0;
        }
        NSString *changes = values[@"ApplyChanges"] ?: values[@"ShowChanges"];
        if (changes && ![distribution applyChanges:read_changes(changes)]) {
            fail(@"choices file '%@' either could not be found or was malformed.", changes);
        }
        if ([set containsObject:@"showChoicesXML"]) {
            print_choices(distribution);
            return 0;
        }
        if (values[@"ShowChanges"] || [set containsObject:@"showChoiceChangesXML"]) {
            print_choice_changes(distribution);
            return 0;
        }
        if (!target) {
            fprintf(stderr, "installer: Error -target parameter required\n");
            usage();
        }
        check_trust(absolute, [set containsObject:@"allowUntrusted"]);
        InstallReporter *reporter = [InstallReporter new];
        reporter->distribution = distribution;
        reporter->verbosity = verbose ? VERBOSE : [set containsObject:@"verboseR"] ? READABLE : TERSE;
        reporter->dumps_log = [set containsObject:@"dumplog"];
        install(reporter, target, requested);
    }
}
