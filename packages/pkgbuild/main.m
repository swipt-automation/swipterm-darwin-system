#include <getopt.h>
#include <regex.h>
#include <sys/param.h>
#import "PackageKit.h"
#import "package_writer.h"
#import "pkgbuild.h"
#import "productbuild/signature.h"

static bool quiet;

void report(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    if (!quiet) {
        printf("pkgbuild: %s\n", message.UTF8String);
    }
}

void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "pkgbuild: error: %s\n", message.UTF8String);
    exit(1);
}

[[noreturn]] static void refuse(const char *message) {
    fprintf(stderr, "pkgbuild: %s\n", message);
    exit(1);
}

[[noreturn]] static void usage(void) {
    fputs("Usage: pkgbuild [options] --root <root-path> [--component-plist <plist-path>] <package-output-path>\n"
          "\tBuild a package from an xcodebuild destination root\n\n"
          "Usage: pkgbuild --analyze --root <root-path> <plist-output-path>\n"
          "\tCreate template component plist from an xcodebuild destination root\n\n"
          "Usage: pkgbuild [options] {--component <component-path>} <package-output-path>\n"
          "\tBuild a package from one or more previously-built bundles\n\n"
          "See pkgbuild(1) for details.\n\n",
          stderr);
    exit(1);
}

static NSString *temporary_directory;

static void remove_temporary_directory(void) {
    [NSFileManager.defaultManager removeItemAtPath:temporary_directory error:nil];
}

NSString *temporary_path(NSString *name) {
    if (!temporary_directory) {
        temporary_directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:temporary_directory
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        atexit(remove_temporary_directory);
    }
    return [temporary_directory stringByAppendingPathComponent:name];
}

typedef NS_ENUM(int, Option) {
    OptionAnalyze = 256,
    OptionAuthorization,
    OptionCertificate,
    OptionComponent,
    OptionComponentList,
    OptionCompression,
    OptionFilter,
    OptionIdentifier,
    OptionInfo,
    OptionKeychain,
    OptionLargePayload,
    OptionLocation,
    OptionMinimumVersion,
    OptionNoPayload,
    OptionOwnership,
    OptionPreserveAttributes,
    OptionPrior,
    OptionQuiet,
    OptionRoot,
    OptionScripts,
    OptionSign,
    OptionSignatureSize,
    OptionTimestamp,
    OptionToolVersion,
    OptionVersion,
};

static const struct option long_options[] = {
    {"analyze", no_argument, NULL, OptionAnalyze},
    {"auth", required_argument, NULL, OptionAuthorization},
    {"cert", required_argument, NULL, OptionCertificate},
    {"component", required_argument, NULL, OptionComponent},
    {"component-plist", required_argument, NULL, OptionComponentList},
    {"compression", required_argument, NULL, OptionCompression},
    {"filter", required_argument, NULL, OptionFilter},
    {"identifier", required_argument, NULL, OptionIdentifier},
    {"info", required_argument, NULL, OptionInfo},
    {"install-location", required_argument, NULL, OptionLocation},
    {"keychain", required_argument, NULL, OptionKeychain},
    {"large-payload", no_argument, NULL, OptionLargePayload},
    {"min-os-version", required_argument, NULL, OptionMinimumVersion},
    {"nopayload", no_argument, NULL, OptionNoPayload},
    {"ownership", required_argument, NULL, OptionOwnership},
    {"preserve-xattr", no_argument, NULL, OptionPreserveAttributes},
    {"prior", required_argument, NULL, OptionPrior},
    {"quiet", no_argument, NULL, OptionQuiet},
    {"root", required_argument, NULL, OptionRoot},
    {"scripts", required_argument, NULL, OptionScripts},
    {"sign", required_argument, NULL, OptionSign},
    {"signature-size", required_argument, NULL, OptionSignatureSize},
    {"timestamp", optional_argument, NULL, OptionTimestamp},
    {"tool-version", no_argument, NULL, OptionToolVersion},
    {"version", required_argument, NULL, OptionVersion},
    {},
};

static void check_output(NSString *output) {
    NSString *directory = output.stringByDeletingLastPathComponent;
    if (directory.length && ![NSFileManager.defaultManager fileExistsAtPath:directory]) {
        fail(@"directory \"%@\" does not exist for writing \"%@\".", directory, output.lastPathComponent);
    }
    BOOL is_directory;
    if ([NSFileManager.defaultManager fileExistsAtPath:output isDirectory:&is_directory] && is_directory) {
        fail(@"output path \"%@\" is a directory; specify a path to the package to be written.", output);
    }
}

static void check_minimum_version(NSString *version) {
    NSArray<NSString *> *numbers = [version componentsSeparatedByString:@"."];
    NSCharacterSet *others = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    for (NSString *number in numbers) {
        if (!number.length || [number rangeOfCharacterFromSet:others].length) {
            refuse("The version specified to --min-os-version is invalid.");
        }
    }
    if (numbers.count > 3) {
        refuse("The version specified to --min-os-version has more than 3-tuples.");
    }
}

static path_filter path_filter_for(NSArray<NSString *> *patterns) {
    size_t count = patterns.count;
    regex_t *expressions = calloc(count, sizeof(regex_t));
    for (size_t index = 0; index < count; ++index) {
        int status = regcomp(&expressions[index], patterns[index].UTF8String, REG_EXTENDED | REG_NOSUB);
        if (status != 0) {
            char reason[256];
            regerror(status, &expressions[index], reason, sizeof(reason));
            fail(@"%@: %s", patterns[index], reason);
        }
    }
    return ^bool(const char *path) {
        char rooted[PATH_MAX + 1];
        snprintf(rooted, sizeof(rooted), "/%s", path);
        for (size_t index = 0; index < count; ++index) {
            if (regexec(&expressions[index], rooted, 0, NULL, 0) == 0) {
                return true;
            }
        }
        return false;
    };
}

static bool is_below(NSString *path, NSString *directory) {
    return [path isEqualToString:directory] || [path hasPrefix:[directory stringByAppendingString:@"/"]];
}

static NSString *common_parent(NSArray<NSString *> *paths) {
    NSString *parent = paths[0].stringByDeletingLastPathComponent;
    for (NSString *path in paths) {
        while (parent.length > 1 && !is_below(path.stringByDeletingLastPathComponent, parent)) {
            parent = parent.stringByDeletingLastPathComponent;
        }
    }
    return parent;
}

static NSString *absolute_path(NSString *path) {
    return path.isAbsolutePath
               ? path.stringByStandardizingPath
               : [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path]
                     .stringByStandardizingPath;
}

typedef struct {
    NSString *root;
    NSArray<NSString *> *paths;
    path_filter filter;
    payload_encoding encoding;
    bool segments;
    bool preserve_owner;
    bool replace_user;
    // What the payload has after it is written.
    uint64_t count;
    uint64_t size;
} payload_contents;

static void write_payload_and_bom(payload_contents *contents, NSString *payload, NSString *bom, NSString *output) {
    __block uint64_t count = 0, size = 0;
    NSArray<NSString *> *paths = contents->paths;
    packing options = {
        .root = contents->root.fileSystemRepresentation,
        .partial = paths,
        .exclude = contents->filter,
        .encoding = contents->encoding,
        .segments = contents->segments,
        .preserve_owner = contents->preserve_owner,
        .replace_user = contents->replace_user,
        .attributes = true,
        .visit =
            ^(const char *path, const struct stat *info, bool attributes) {
                if (paths) {
                    // Only what is in the components counts.
                    bool counted = false;
                    for (NSString *component in paths) {
                        counted = counted || is_below(@(path), component);
                    }
                    if (attributes || !counted) {
                        return;
                    }
                }
                ++count;
                if (paths) {
                    size += (uint64_t)info->st_size;
                } else if (!attributes) {
                    // Directories and links take up a block.
                    size += S_ISREG(info->st_mode) ? roundup((uint64_t)info->st_size, 512) : 512;
                }
            },
    };
    NSString *reason = write_contents(&options, payload, bom);
    if (reason) {
        fail(@"Cannot write package to \"%@\". (%@)", output, reason);
    }
    contents->count = count;
    contents->size = size;
}

static NSString *next_version(NSString *version) {
    return [NSString stringWithFormat:@"%ld", (long)version.integerValue + 1];
}

static void use_prior_package(package_properties *properties, NSString *path) {
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        fail(@"Specified prior package \"%@\" does not exist.", path);
    }
    PKPackage *package = [PKPackage packageWithPath:path];
    if (!package) {
        fail(@"Could not load prior package at \"%@\".", path);
    }
    if (!properties->identifier) {
        properties->identifier = package.packageIdentifier;
        report(@"Set package identifier to %@ from prior package", properties->identifier);
    }
    if (!properties->version) {
        properties->version = next_version(package.packageVersion);
        report(@"Set package version to %@ by incrementing prior package version", properties->version);
    }
    if (!properties->location && package.packageInfo.installLocation) {
        properties->location = package.packageInfo.installLocation;
        report(@"Set install location to %@ from prior package", properties->location);
    }
}

static NSDictionary<NSString *, NSString *> *read_template(NSString *path) {
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        fail(@"Specified PackageInfo template \"%@\" does not exist.", path);
    }
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithData:[NSData dataWithContentsOfFile:path]
                                                          options:NSXMLNodeLoadExternalEntitiesNever
                                                            error:nil];
    if (!document) {
        fail(@"Could not load PackageInfo template at \"%@\".", path);
    }
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    for (NSXMLNode *node in document.rootElement.attributes) {
        attributes[node.name] = node.stringValue;
    }
    return attributes;
}

static void write_package(NSString *output, NSString *payload_name, NSString *payload, NSString *bom,
                          NSString *scripts, NSData *info, const product_signature *signature) {
    NSString *packed_scripts = nil, *reason = nil;
    if (scripts) {
        packed_scripts = temporary_path(@"Scripts");
        packing options = {
            .root = scripts.fileSystemRepresentation,
            .encoding = ENCODING_GZIP,
            .preserve_owner = true,
            .attributes = true,
        };
        reason = write_payload(&options, packed_scripts);
    }
    xar_t archive = reason ? NULL : create_package(output);
    if (!archive) {
        fail(@"Cannot write package to \"%@\". (%@)", output, reason ?: @(strerror(errno)));
    }
    if (signature->identity && (reason = add_signatures(archive, signature))) {
        unlink(output.fileSystemRepresentation);
        fail(@"%@", reason);
    }
    if (payload) {
        add_file(archive, NULL, @"Bom", bom);
        add_uncompressed(archive, NULL, payload_name, payload);
    }
    if (packed_scripts) {
        add_uncompressed(archive, NULL, @"Scripts", packed_scripts);
    }
    add_data(archive, NULL, @"PackageInfo", info);
    if (xar_close(archive) != 0) {
        unlink(output.fileSystemRepresentation);
        if (signature->identity) {
            fail(@"Could not sign package at \"%@\".", output);
        }
        fail(@"Cannot write package to \"%@\". (%s)", output, strerror(errno));
    }
}

static void analyze(NSString *root, path_filter filter, NSString *previous, NSString *output) {
    NSArray *list = nil;
    if (previous) {
        if (![NSFileManager.defaultManager fileExistsAtPath:previous]) {
            fail(@"No previous component plist found at \"%@\".", previous);
        }
        list = [NSArray arrayWithContentsOfFile:previous];
        if (!list) {
            fail(@"Previous component plist \"%@\" is not valid.", previous);
        }
    }
    report(@"Inferring bundle components from contents of %@", root);
    NSArray<PackagedBundle *> *components = infer_components(root, filter);
    apply_settings(components, list);
    report(@"Writing new component property list to %@", output);
    if (![[components valueForKey:@"propertyList"] writeToFile:output atomically:YES]) {
        fail(@"cannot write component property list to \"%@\".", output);
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSMutableArray<NSString *> *paths = [NSMutableArray array], *certificates = [NSMutableArray array],
                                   *filters = [NSMutableArray array];
        NSString *component_list = nil, *compression = nil, *prior = nil, *ownership = @"recommended", *root = nil,
                 *scripts = nil;
        package_properties properties = {};
        product_signature signature = {.certificates = certificates, .subject = @"package"};
        bool analyzes = false, scripts_only = false;
        int option;
        while ((option = getopt_long(argc, argv, "h", long_options, NULL)) != -1) {
            NSString *value = optarg ? @(optarg) : nil;
            switch (option) {
            case OptionAnalyze:
                analyzes = true;
                break;
            case OptionAuthorization:
                if (![@[ @"none", @"admin", @"root" ] containsObject:value]) {
                    fail(@"Package authorization value \"%@\" is not valid.", value);
                }
                properties.authorization = value;
                break;
            case OptionCertificate:
                [certificates addObject:value];
                break;
            case OptionComponent:
                [paths addObject:value];
                break;
            case OptionComponentList:
                component_list = value;
                break;
            case OptionCompression:
                if (![@[ @"legacy", @"latest" ] containsObject:value]) {
                    refuse("Unknown argument to --compression.");
                }
                compression = value;
                break;
            case OptionFilter:
                [filters addObject:value];
                break;
            case OptionIdentifier:
                properties.identifier = value;
                break;
            case OptionInfo:
                properties.template = read_template(value);
                break;
            case OptionKeychain:
                signature.keychain = value;
                break;
            case OptionLargePayload:
                properties.large_payload = true;
                break;
            case OptionLocation:
                properties.location = value;
                break;
            case OptionMinimumVersion:
                check_minimum_version(value);
                properties.minimum_version = value;
                break;
            case OptionNoPayload:
                scripts_only = true;
                break;
            case OptionOwnership:
                if (![@[ @"recommended", @"preserve", @"preserve-other" ] containsObject:value]) {
                    fail(@"value \"%@\" invalid for --ownership (use recommended, preserve or preserve-other).", value);
                }
                ownership = value;
                break;
            case OptionPreserveAttributes:
                properties.preserves_attributes = true;
                break;
            case OptionPrior:
                prior = value;
                break;
            case OptionQuiet:
                quiet = true;
                break;
            case OptionRoot:
                root = value;
                break;
            case OptionScripts:
                scripts = value;
                break;
            case OptionSign:
                signature.identity = value;
                break;
            case OptionSignatureSize:
                signature.size = strtol(optarg, NULL, 0);
                break;
            case OptionTimestamp:
                if (value && ![value isEqualToString:@"none"]) {
                    fail(@"unsupported --timestamp value \"%@\".", value);
                }
                signature.timestamp = @(!value);
                break;
            case OptionToolVersion:
                puts("pkgbuild version 883");
                return 0;
            case OptionVersion:
                properties.version = value;
                break;
            default:
                usage();
            }
        }
        if (argc - optind != 1) {
            usage();
        }
        NSString *output = @(argv[optind]);
        if (root && paths.count) {
            fail(@"--root and --component cannot be used together.");
        }
        if (analyzes && !root) {
            fail(@"--root must be specified in --analyze mode.");
        }
        if (!root && !paths.count && !scripts_only) {
            fail(@"One of --root or --component is required to specify package contents.");
        }
        if (component_list && !root) {
            fail(@"--component-plist can be used only when a --root is specified.");
        }
        bool latest = [compression isEqualToString:@"latest"];
        if (latest && !properties.minimum_version) {
            refuse("In order to use [--compression], you must specify [--min-os-version] so that pkgbuild knows what "
                   "compression format to pick.");
        }
        check_output(output);
        if (root && ![NSFileManager.defaultManager fileExistsAtPath:root]) {
            fail(@"Specified root path \"%@\" does not exist.", root);
        }
        path_filter filter =
            path_filter_for(filters.count ? filters : @[ @"/\\.svn$", @"/CVS$", @"/\\.DS_Store$" ]);
        if (analyzes) {
            analyze(root, filter, component_list, output);
            return 0;
        }

        if (properties.large_payload && (!properties.minimum_version ||
                                         [properties.minimum_version compare:@"12.0" options:NSNumericSearch] ==
                                             NSOrderedAscending)) {
            report(@"A minimum system version of macOS 12.0 is being set on the package in order to support large "
                   @"payloads.");
            properties.minimum_version = @"12.0";
        }
        payload_contents contents = {
            .root = root,
            .filter = filter,
            // Older systems cannot read a payload with LZMA.
            .encoding = latest && [properties.minimum_version compare:@"10.10" options:NSNumericSearch] !=
                                      NSOrderedAscending
                            ? ENCODING_LZMA
                            : ENCODING_GZIP,
            .segments = properties.large_payload,
            .preserve_owner = ![ownership isEqualToString:@"recommended"],
            .replace_user = [ownership isEqualToString:@"preserve-other"],
        };
        NSArray<PackagedBundle *> *components = nil;
        if (component_list) {
            report(@"Reading components from %@", component_list);
            components = read_components(component_list, root);
        } else if (root && !scripts_only) {
            report(@"Inferring bundle components from contents of %@", root);
            components = infer_components(root, filter);
        }
        components = [components valueForKeyPath:@"@unionOfArrays.all"];
        for (PackagedBundle *component in components) {
            report(@"Adding component at %@", component.path);
        }
        if (paths.count) {
            NSMutableArray<NSString *> *absolute = [NSMutableArray array], *relative = [NSMutableArray array];
            for (NSString *path in paths) {
                if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
                    fail(@"Component path \"%@\" does not exist.", path);
                }
                [absolute addObject:absolute_path(path)];
                report(@"Adding component at %@", absolute.lastObject);
            }
            contents.root = common_parent(absolute);
            NSMutableArray<PackagedBundle *> *added = [NSMutableArray array];
            for (NSString *path in absolute) {
                NSString *name = [path substringFromIndex:contents.root.length > 1 ? contents.root.length + 1 : 1];
                PackagedBundle *component = [PackagedBundle bundleAtPath:name root:contents.root];
                if (!component) {
                    fail(@"Path \"%@\" is not a valid bundle component (using destination path \"%@\")", path,
                         contents.root);
                }
                [relative addObject:name];
                [added addObject:component];
            }
            components = added;
            contents.paths = relative;
            contents.filter = ^bool(const char *path) {
                for (NSString *component in relative) {
                    if (is_below(@(path), component) || is_below(component, @(path))) {
                        return false;
                    }
                }
                return true;
            };
        }

        if (prior) {
            use_prior_package(&properties, prior);
        }
        properties.identifier = properties.identifier ?: properties.template[@"identifier"];
        properties.version = properties.version ?: properties.template[@"version"];
        properties.location = properties.location ?: properties.template[@"install-location"];
        if (paths.count == 1) {
            properties.identifier = properties.identifier ?: components[0].identifier;
            properties.version = properties.version ?: components[0].shortVersion;
        }
        if (!properties.identifier) {
            fail(@"No package identifier specified and not exactly one component to derive it from.");
        }
        if (paths.count && !properties.location) {
            properties.location = contents.root;
            report(@"Inferred install-location of %@", contents.root);
        }
        if (scripts && ![NSFileManager.defaultManager fileExistsAtPath:scripts]) {
            fail(@"Cannot write package to \"%@\". (The file “%@” couldn’t be opened.)", output,
                 scripts.lastPathComponent);
        }

        NSString *payload_name = properties.large_payload ? @"LargeSegmentedPayload" : @"Payload";
        NSString *payload = nil, *bom = nil;
        if (!scripts_only) {
            payload = temporary_path(payload_name);
            bom = temporary_path(@"Bom");
            write_payload_and_bom(&contents, payload, bom, output);
        }
        XMLElement *info = package_info(&properties, scripts_only ? nil : components,
                                        scripts_only ? nil : @(contents.count), contents.size, scripts);
        write_package(output, payload_name, payload, bom, scripts, info.document, &signature);
        report(@"Wrote package to %@", output);
    }
    return 0;
}
