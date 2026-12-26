#include <CommonCrypto/CommonDigest.h>
#include <Security/Security.h>
#include <getopt.h>
#include <grp.h>
#include <pwd.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#import "PackageKit.h"
#include "bom.h"
#import "expand.h"
#import "pkgutil.h"
#include "signature.h"

extern CFAbsoluteTime SecCertificateNotValidAfter(SecCertificateRef certificate);

static const char usage[] =
    "Usage: pkgutil [OPTIONS] [COMMANDS] ...\n"
    "\n"
    "Options:\n"
    "  --help                 Show this usage guide\n"
    "  --verbose, -v          Show contextual information and format for easy reading\n"
    "  --force, -f            Perform all operations without asking for confirmation\n"
    "  --volume PATH          Perform all operations on the specified volume\n"
    "  --edit-pkg PKGID       Adjust properties of package PKGID using --learn PATH\n"
    "  --only-files           List only files (not directories) in --files listing\n"
    "  --only-dirs            List only directories (not files) in --files listing\n"
    "  --regexp               Try all PKGID arguments as regular expressions\n"
    "\n"
    "Receipt Database Commands:\n"
    "  --pkgs, --packages     List all currently installed package IDs on --volume\n"
    "  --pkgs-plist           List all package IDs on --volume in plist format\n"
    "  --pkgs=REGEXP          List package IDs on --volume that match REGEXP\n"
    "  --groups               List all GROUPIDs on --volume\n"
    "  --groups-plist         List all GROUPIDs on --volume in plist format\n"
    "  --group-pkgs GROUPID   List all PKGIDs in GROUPID\n"
    "  --files PKGID          List files installed by the specified package\n"
    "  --lsbom PKGID          List files in the same format as 'lsbom -s'\n"
    "  --pkg-groups PKGID     List all GROUPIDs that PKGID is a member of\n"
    "  --export-plist PKGID   Print all info about PKGID in plist format\n"
    "  --pkg-info PKGID       Show metadata about PKGID\n"
    "  --pkg-info-plist PKGID Show metadata about PKGID in plist format\n"
    "  --file-info PATH       Show metadata known about PATH\n"
    "  --file-info-plist PATH Show metadata known about PATH in plist format\n"
    "  --forget PKGID         Discard receipt data for the specified package\n"
    "  --learn PATH           Update --edit-pkg PKGID with actual metadata from PATH\n"
    "\n"
    "File Commands:\n"
    "  --expand PKG DIR       Expand the flat package PKG to DIR\n"
    "  --expand-full PKG DIR  Expand the flat package PKG to DIR, including Payloads\n"
    "  --flatten DIR PKG      Flatten the files at DIR as PKG\n"
    "  --flatten-full DIR PKG Flatten the files at DIR as PKG, including Payloads\n"
    "  --bom PATH             Extract any Bom files from the pkg at PATH into /tmp\n"
    "  --payload-files PATH   List the paths archived within the (m)pkg at PATH\n"
    "  --check-signature PATH Validate the signature of the pkg at PATH and print certificate information\n";

static NSString *volume = @"/";
static NSString *edited_package;
static bool verbose, only_files, only_directories, match_expressions;
// The arguments that belong to no option.
static char **operands;

bool fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "%s\n", message.UTF8String);
    return false;
}

static void print_plist(id plist) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    fwrite(data.bytes, 1, data.length, stdout);
}

static void print_list(NSArray<NSString *> *lines) {
    for (NSString *line in lines) {
        printf("%s%s\n", verbose ? "\t" : "", line.UTF8String);
    }
}

// Aligns the names of fields only in verbose output.
static void print_field(int width, const char *name, NSString *value) {
    printf("%*s: %s\n", verbose ? width : 0, name, value.UTF8String);
}

static NSString *time_text(NSDate *date) {
    time_t seconds = (time_t)date.timeIntervalSince1970;
    if (!verbose) {
        return @(seconds).stringValue;
    }
    char text[26];
    ctime_r(&seconds, text);
    return [@(text) substringToIndex:24];
}

static NSString *named_id(unsigned number, const char *name) {
    return verbose && name ? [NSString stringWithFormat:@"%u (%s)", number, name] : @(number).stringValue;
}

// Receipts

static NSArray<NSString *> *package_identifiers(NSArray<PKReceipt *> *receipts) {
    return [NSOrderedSet orderedSetWithArray:[receipts valueForKey:@"packageIdentifier"]].array;
}

static NSArray<PKReceipt *> *matching_receipts(NSString *expression) {
    NSRegularExpression *regex =
        [NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"^(?:%@)$", expression]
                                                  options:0
                                                    error:nil];
    if (!regex) {
        fail(@"Error: Invalid regular expression syntax.");
        return @[];
    }
    NSMutableArray *receipts = [NSMutableArray array];
    for (PKReceipt *receipt in [PKReceipt receiptsOnVolumeAtPath:volume]) {
        NSString *identifier = receipt.packageIdentifier;
        if ([regex firstMatchInString:identifier options:0 range:NSMakeRange(0, identifier.length)]) {
            [receipts addObject:receipt];
        }
    }
    return receipts;
}

static bool each_receipt(NSString *package, void (^action)(PKReceipt *receipt)) {
    NSArray<PKReceipt *> *receipts = match_expressions
                                         ? matching_receipts(package)
                                         : [PKReceipt receiptsOnVolumeAtPath:volume matchingPackageIdentifier:package];
    if (!receipts.count) {
        return fail(@"No receipt for '%@' found at '%@'.", package, volume);
    }
    for (PKReceipt *receipt in receipts) {
        action(receipt);
        if (match_expressions) {
            putchar('\n');
        }
    }
    return true;
}

static NSArray<NSString *> *groups(void) {
    NSMutableSet *groups = [NSMutableSet set];
    for (PKReceipt *receipt in [PKReceipt receiptsOnVolumeAtPath:volume]) {
        [groups addObjectsFromArray:receipt.packageGroups ?: @[]];
    }
    return groups.allObjects;
}

static bool list_packages(NSString *expression) {
    NSArray<NSString *> *identifiers = package_identifiers(
        expression ? matching_receipts(expression) : [PKReceipt receiptsOnVolumeAtPath:volume]);
    if (verbose) {
        printf("%s on '%s':\n",
               expression ? [NSString stringWithFormat:@"Packages matching '%@'", expression].UTF8String
                          : "Active packages",
               volume.UTF8String);
    }
    print_list(identifiers);
    return identifiers.count;
}

static bool list_packages_plist(NSString *argument) {
    (void)argument;
    print_plist(package_identifiers([PKReceipt receiptsOnVolumeAtPath:volume]));
    return true;
}

static bool list_groups(NSString *argument) {
    (void)argument;
    if (verbose) {
        printf("Groups on '%s':\n", volume.UTF8String);
    }
    NSArray<NSString *> *names = groups();
    print_list(names);
    return names.count;
}

static bool list_groups_plist(NSString *argument) {
    (void)argument;
    print_plist(groups());
    return true;
}

static bool list_group_packages(NSString *group) {
    NSMutableOrderedSet<NSString *> *identifiers = [NSMutableOrderedSet orderedSet];
    for (PKReceipt *receipt in [PKReceipt receiptsOnVolumeAtPath:volume]) {
        if ([receipt.packageGroups containsObject:group]) {
            [identifiers addObject:receipt.packageIdentifier];
        }
    }
    if (!identifiers.count) {
        return fail(@"No packages found in group '%@' on '%@'.", group, volume);
    }
    if (verbose) {
        printf("Group '%s' on '%s contains the following packages':\n", group.UTF8String, volume.UTF8String);
    }
    print_list(identifiers.array);
    return true;
}

static bool list_package_groups(NSString *package) {
    __block bool found = true;
    bool matched = each_receipt(package, ^(PKReceipt *receipt) {
        if (!receipt.packageGroups.count) {
            found = fail(@"Package ID '%@' on '%@' is not part of any groups.", receipt.packageIdentifier, volume);
            return;
        }
        if (verbose) {
            printf("Package '%s' on '%s is in the following groups':\n", receipt.packageIdentifier.UTF8String,
                   volume.UTF8String);
        }
        print_list(receipt.packageGroups);
    });
    return matched && found;
}

static NSArray<BOMFile *> *files(PKReceipt *receipt) {
    NSArray<BOMFile *> *files = bom_files(receipt.BOMData);
    if (!files) {
        fail(@"Cannot read the files of '%@' on '%@'.", receipt.packageIdentifier, volume);
    }
    return files;
}

static bool is_listed(BOMFile *file) {
    if (only_directories) {
        return file.type == BOMFileTypeDirectory;
    }
    return !only_files || file.type == BOMFileTypeFile;
}

static bool list_files(NSString *package) {
    return each_receipt(package, ^(PKReceipt *receipt) {
        if (verbose) {
            printf("Files from '%s' on '%s':\n", receipt.packageIdentifier.UTF8String, volume.UTF8String);
        }
        for (BOMFile *file in files(receipt)) {
            if (file.path.length && is_listed(file)) {
                printf("%s%s\n", verbose ? "\t" : "", file.path.UTF8String);
            }
        }
    });
}

static bool list_bom(NSString *package) {
    return each_receipt(package, ^(PKReceipt *receipt) {
        for (BOMFile *file in files(receipt)) {
            if (!file.path.length) {
                puts(".");
            } else if (is_listed(file)) {
                printf("./%s\n", file.path.UTF8String);
            }
        }
    });
}

static bool show_package(NSString *package) {
    return each_receipt(package, ^(PKReceipt *receipt) {
        print_field(12, "package-id", receipt.packageIdentifier);
        print_field(12, "version", receipt.packageVersion ?: @"");
        print_field(12, "volume", volume);
        print_field(12, "location", receipt.installPrefixPath ?: @"");
        print_field(12, "install-time", time_text(receipt.installDate));
        if (receipt.packageGroups.count) {
            print_field(12, "groups", [[receipt.packageGroups componentsJoinedByString:@" "]
                                          stringByAppendingString:@" "]);
        }
    });
}

static NSNumber *install_time(PKReceipt *receipt) {
    return @((int64_t)receipt.installDate.timeIntervalSince1970);
}

static NSMutableDictionary *package_attributes(PKReceipt *receipt) {
    NSMutableDictionary *attributes = [@{
        @"install-location" : receipt.installPrefixPath ?: @"",
        @"install-time" : install_time(receipt),
        @"pkg-version" : receipt.packageVersion ?: @"",
        @"pkgid" : receipt.packageIdentifier,
        @"receipt-plist-version" : @1.0,
        @"volume" : volume,
    } mutableCopy];
    attributes[@"groups"] = receipt.packageGroups;
    return attributes;
}

static NSDictionary *file_attributes(BOMFile *file, PKReceipt *receipt) {
    return @{
        @"gid" : @(file.gid),
        @"install-time" : install_time(receipt),
        @"mode" : @(file.mode),
        @"pkg-version" : receipt.packageVersion ?: @"",
        @"pkgid" : receipt.packageIdentifier,
        @"uid" : @(file.uid),
    };
}

static bool show_package_plist(NSString *package) {
    return each_receipt(package, ^(PKReceipt *receipt) {
        print_plist(package_attributes(receipt));
        putchar('\n');
    });
}

static bool export_package(NSString *package) {
    return each_receipt(package, ^(PKReceipt *receipt) {
        NSMutableDictionary *paths = [NSMutableDictionary dictionary];
        for (BOMFile *file in files(receipt)) {
            if (file.path.length) {
                paths[file.path] = file_attributes(file, receipt);
            }
        }
        NSMutableDictionary *attributes = package_attributes(receipt);
        attributes[@"paths"] = paths;
        print_plist(attributes);
        putchar('\n');
    });
}

static void each_owner(NSString *path, void (^action)(PKReceipt *receipt, BOMFile *file)) {
    NSString *relative = relative_path(path);
    for (PKReceipt *receipt in [PKReceipt receiptsOnVolumeAtPath:volume]) {
        for (BOMFile *file in bom_files(receipt.BOMData)) {
            if ([file.path isEqualToString:relative]) {
                action(receipt, file);
                break;
            }
        }
    }
}

static bool show_file(NSString *path) {
    print_field(11, "volume", volume);
    print_field(11, "path", path);
    each_owner(path, ^(PKReceipt *receipt, BOMFile *file) {
        struct passwd *user = getpwuid(file.uid);
        struct group *group = getgrgid(file.gid);
        char mode[12];
        strmode(file.mode, mode);
        putchar('\n');
        print_field(12, "pkgid", receipt.packageIdentifier);
        print_field(12, "pkg-version", receipt.packageVersion ?: @"");
        print_field(12, "install-time", time_text(receipt.installDate));
        print_field(12, "uid", named_id(file.uid, user ? user->pw_name : NULL));
        print_field(12, "gid", named_id(file.gid, group ? group->gr_name : NULL));
        print_field(12, "mode", [NSString stringWithFormat:verbose ? @"%o (%s)" : @"%o", file.mode, mode]);
    });
    return true;
}

static bool show_file_plist(NSString *path) {
    NSMutableArray *owners = [NSMutableArray array];
    each_owner(path, ^(PKReceipt *receipt, BOMFile *file) { [owners addObject:file_attributes(file, receipt)]; });
    print_plist(@{@"path" : path, @"path-info" : owners});
    return true;
}

static bool forget(NSString *package) {
    __block bool forgotten = true;
    bool matched = each_receipt(package, ^(PKReceipt *receipt) {
        for (NSString *path in receipt.receiptStoragePaths) {
            if (unlink(path.fileSystemRepresentation) != 0) {
                forgotten = fail(@"%@: %s", path, strerror(errno));
                return;
            }
        }
        printf("Forgot package '%s' on '%s'.\n", receipt.packageIdentifier.UTF8String, volume.UTF8String);
    });
    return matched && forgotten;
}

// Receipts do not record the checksums and access control lists that this would update.
static bool learn(NSString *path) {
    const char *session = getenv("INSTALL_PKG_SESSION_ID");
    NSString *package = edited_package ?: session ? @(session) : nil;
    if (!package) {
        return fail(@"Error: No package ID specified.");
    }
    if ([path.pathComponents containsObject:@".."]) {
        return fail(@"Error: relative paths not allowed.");
    }
    if (![PKReceipt receiptWithIdentifier:package volume:volume]) {
        return fail(@"No receipt for '%@' found at '%@'.", package, volume);
    }
    NSString *file = [path hasPrefix:volume] ? path : [volume stringByAppendingPathComponent:path];
    struct stat info;
    return lstat(file.fileSystemRepresentation, &info) == 0 ||
           fail(@"Error getting stat info for \"%@\". Error %d: %s", file, errno, strerror(errno));
}

// Files

static bool expand_member(xar_t archive, xar_file_t file, NSString *target, bool payloads) {
    bool payload = [target.lastPathComponent isEqualToString:@"Payload"];
    bool packed = payload ? payloads : [target.lastPathComponent isEqualToString:@"Scripts"];
    payload_encoding encoding = 0;
    NSString *reason = extract_member(archive, file, target, packed ? &encoding : NULL);
    if (payload && encoding) {
        setxattr(target.stringByDeletingLastPathComponent.fileSystemRepresentation, PAYLOAD_ENCODING_ATTRIBUTE,
                 &encoding, sizeof(encoding), 0, 0);
    }
    return !reason || fail(@"%@", reason);
}

static bool expand(NSString *package, bool payloads) {
    if (!*operands) {
        return fail(@"error: 'pkgutil --expand' requires two arguments\n%s", usage);
    }
    const char *directory = *operands++;
    xar_t archive = xar_open(package.fileSystemRepresentation, READ);
    if (!archive) {
        return fail(@"Could not open package for expansion: %@", package);
    }
    char root[PATH_MAX];
    __block bool expanded = true;
    if (mkdir(directory, 0755) != 0 || !realpath(directory, root)) {
        expanded = fail(@"Error encountered while creating %s. Error %d: %s", directory, errno, strerror(errno));
    } else {
        NSString *target = @(root);
        each_member(archive, ^(xar_file_t file, NSString *path) {
            expanded &= expand_member(archive, file, [target stringByAppendingPathComponent:path], payloads);
        });
    }
    xar_close(archive);
    return expanded;
}

static bool expand_package(NSString *package) {
    return expand(package, false);
}

static bool expand_package_fully(NSString *package) {
    return expand(package, true);
}

static bool create(NSString *directory, bool (*write)(NSString *directory, NSString *package)) {
    if (!*operands) {
        return fail(@"error: 'pkgutil --flatten' requires two arguments\n%s", usage);
    }
    return write(directory, @(*operands++));
}

static bool flatten_package(NSString *directory) {
    return create(directory, flatten);
}

static bool flatten_package_fully(NSString *directory) {
    return create(directory, flatten_payloads);
}

static bool extract_boms(NSString *package) {
    xar_t archive = xar_open(package.fileSystemRepresentation, READ);
    if (!archive) {
        return fail(@"Could not open package to extract Bom: %@", package);
    }
    char *directory;
    asprintf(&directory, "/tmp/%s.boms.XXXXXX", package.lastPathComponent.fileSystemRepresentation);
    __block bool created = false;
    __block bool extracted = true;
    each_member(archive, ^(xar_file_t file, NSString *path) {
        if (![path.lastPathComponent isEqualToString:@"Bom"] || [path.pathComponents containsObject:@".."]) {
            return;
        }
        created = created || mkdtemp(directory);
        NSString *target = [@(directory) stringByAppendingPathComponent:path];
        [NSFileManager.defaultManager createDirectoryAtPath:target.stringByDeletingLastPathComponent
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        if (xar_extract_tofile(archive, file, target.fileSystemRepresentation) != 0) {
            extracted = fail(@"Problem extracting Bom from package: %@", package);
        } else if (verbose) {
            printf("Extracted Bom from \"%s\" to \"%s\"\n", package.UTF8String, target.UTF8String);
        } else {
            puts(target.UTF8String);
        }
    });
    free(directory);
    xar_close(archive);
    return created ? extracted : fail(@"No Bom found in package: %@", package);
}

static bool list_payload(NSString *package) {
    xar_t archive = xar_open(package.fileSystemRepresentation, READ);
    if (!archive) {
        return fail(@"Could not open package to list files: %@", package);
    }
    __block bool listed = true;
    each_member(archive, ^(xar_file_t file, NSString *path) {
        if (![path.lastPathComponent isEqualToString:@"Payload"]) {
            return;
        }
        payload *content = payload_open(archive, file);
        char *reason = content ? payload_list(content, ^(const char *name) { puts(name); }) : strdup("unknown format");
        if (reason) {
            listed = fail(@"Could not list files: %@ (%s)", path, reason);
            free(reason);
        }
    });
    xar_close(archive);
    return listed;
}

static const char *trust_text(trust_level level) {
    switch (level) {
    case TRUST_INVALID_SIGNATURE:
        return "invalid signature";
    case TRUST_REVOKED:
        return "revoked signature";
    case TRUST_NOT_TRUSTED:
        return "signed by untrusted certificate";
    case TRUST_NOT_SIGNED:
        return "no signature";
    case TRUST_EXPIRED_CERTIFICATE:
        return "signed by a certificate that has since expired";
    case TRUST_SYSTEM:
        return "signed by a certificate trusted by macOS";
    case TRUST_DEVELOPER:
        return "signed by a developer certificate issued by Apple (Development)";
    case TRUST_TESTFLIGHT_DEVELOPMENT:
        return "signed by Apple for TestFlight (Development)";
    case TRUST_TESTFLIGHT:
        return "signed by Apple for TestFlight";
    case TRUST_DEVELOPER_ID:
        return "signed by a developer certificate issued by Apple for distribution";
    case TRUST_APP_STORE_DEVELOPMENT:
        return "signed by Apple for the App Store (Development)";
    case TRUST_APP_STORE:
        return "signed by Apple for the App Store";
    case TRUST_APPLE_SOFTWARE:
        return "signed Apple Software";
    }
}

static void print_certificate(SecCertificateRef certificate, size_t number) {
    NSString *name = CFBridgingRelease(SecCertificateCopySubjectSummary(certificate));
    NSDate *expiry = [NSDate dateWithTimeIntervalSinceReferenceDate:SecCertificateNotValidAfter(certificate)];
    printf("   %2zu. %s\n       Expires: %s\n       SHA256 Fingerprint:", number, name.UTF8String,
           expiry.description.UTF8String);
    NSData *data = CFBridgingRelease(SecCertificateCopyData(certificate));
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    for (size_t index = 0; index < sizeof(digest); ++index) {
        printf(index % 22 == 0 ? "\n           %02X" : "%02X", digest[index]);
        if (index + 1 < sizeof(digest)) {
            putchar(' ');
        }
    }
    putchar('\n');
}

static bool check_signature(NSString *package) {
    struct stat status;
    if (stat(package.fileSystemRepresentation, &status) != 0) {
        return fail(@"Package does not exist: %@", package);
    }
    if (S_ISDIR(status.st_mode)) {
        printf("Package \"%s\":\n   Status: %s\n", package.lastPathComponent.UTF8String, trust_text(TRUST_NOT_SIGNED));
        return false;
    }
    xar_t archive = xar_open(package.fileSystemRepresentation, READ);
    if (!archive) {
        return fail(@"Could not open package: %@", package);
    }
    CFArrayRef chain;
    trust_level level = archive_trust(archive, &chain);
    bool verified = archive_verify(archive);
    xar_close(archive);
    NSArray *certificates = CFBridgingRelease(chain);
    printf("Package \"%s\":\n   Status: %s\n", package.lastPathComponent.UTF8String,
           verified ? trust_text(level) : "package is invalid (checksum did not verify)");
    if (!verified) {
        return false;
    }
    if (certificates) {
        puts("   Certificate Chain:");
        [certificates enumerateObjectsUsingBlock:^(id certificate, NSUInteger index, BOOL *stop) {
            (void)stop;
            if (index) {
                puts("       ------------------------------------------------------------------------");
            }
            print_certificate((__bridge SecCertificateRef)certificate, index + 1);
        }];
        putchar('\n');
    }
    return level >= TRUST_SYSTEM;
}

static const struct {
    const char *name;
    int argument;
    bool (*run)(NSString *argument);
} commands[] = {
    {"packages", no_argument, list_packages},
    {"pkgs", optional_argument, list_packages},
    {"pkgs-plist", no_argument, list_packages_plist},
    {"groups", no_argument, list_groups},
    {"groups-plist", no_argument, list_groups_plist},
    {"group-pkgs", required_argument, list_group_packages},
    {"files", required_argument, list_files},
    {"lsbom", required_argument, list_bom},
    {"pkg-groups", required_argument, list_package_groups},
    {"export-plist", required_argument, export_package},
    {"pkg-info", required_argument, show_package},
    {"pkg-info-plist", required_argument, show_package_plist},
    {"file-info", required_argument, show_file},
    {"file-info-plist", required_argument, show_file_plist},
    {"forget", required_argument, forget},
    {"learn", required_argument, learn},
    {"expand", required_argument, expand_package},
    {"expand-full", required_argument, expand_package_fully},
    {"flatten", required_argument, flatten_package},
    {"flatten-full", required_argument, flatten_package_fully},
    {"bom", required_argument, extract_boms},
    {"payload-files", required_argument, list_payload},
    {"check-signature", required_argument, check_signature},
};

enum { COMMAND_COUNT = sizeof(commands) / sizeof(*commands), FIRST_COMMAND = 256 };

int main(int argc, char **argv) {
    @autoreleasepool {
        static const struct option settings[] = {
            {"help", no_argument, NULL, 'h'},         {"verbose", no_argument, NULL, 'v'},
            {"force", no_argument, NULL, 'f'},        {"volume", required_argument, NULL, 'V'},
            {"only-files", no_argument, NULL, 'F'},   {"only-dirs", no_argument, NULL, 'D'},
            {"regexp", no_argument, NULL, 'r'},       {"edit-pkg", required_argument, NULL, 'e'},
        };
        enum { SETTING_COUNT = sizeof(settings) / sizeof(*settings) };
        struct option options[SETTING_COUNT + COMMAND_COUNT + 1] = {};
        memcpy(options, settings, sizeof(settings));
        for (int index = 0; index < COMMAND_COUNT; ++index) {
            options[SETTING_COUNT + index] =
                (struct option){commands[index].name, commands[index].argument, NULL, FIRST_COMMAND + index};
        }

        const char *target = getenv("INSTALL_TARGET_VOLUME");
        volume = target ? @(target) : volume;
        // Settings apply to all commands, including those before them.
        NSMutableArray<bool (^)(void)> *actions = [NSMutableArray array];
        int option;
        while ((option = getopt_long(argc, argv, "hvf", options, NULL)) != -1) {
            NSString *argument = optarg ? @(optarg) : nil;
            switch (option) {
            case 'h':
                fputs(usage, stdout);
                return 0;
            case 'v':
                verbose = true;
                break;
            case 'f':
                break;
            case 'V':
                if (access(optarg, F_OK) != 0) {
                    fail(@"Error using volume '%@': %s.", argument, strerror(errno));
                    return 2;
                }
                volume = argument;
                break;
            case 'e':
                edited_package = argument;
                break;
            case 'F':
                only_files = true;
                break;
            case 'D':
                only_directories = true;
                break;
            case 'r':
                match_expressions = true;
                break;
            case '?':
                return 1;
            default:
                [actions addObject:^{ return commands[option - FIRST_COMMAND].run(argument); }];
            }
        }
        operands = argv + optind;
        if (!actions.count) {
            fputs(usage, stdout);
            return 1;
        }
        bool succeeded = true;
        for (bool (^action)(void) in actions) {
            if (action != actions.firstObject) {
                putchar('\n');
            }
            succeeded &= action();
        }
        return succeeded ? 0 : 1;
    }
}
