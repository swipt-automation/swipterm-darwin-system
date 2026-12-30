#include <getopt.h>
#import "productbuild.h"

static bool quiet;

void report(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    if (!quiet) {
        printf("productbuild: %s\n", message.UTF8String);
    }
}

void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "productbuild: error: %s\n", message.UTF8String);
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

[[noreturn]] static void usage(void) {
    fputs("Usage: productbuild [--product <requirements-plist>] {--component <component-path> <install-path>} "
          "<product-output-path>\n"
          "\tBuild product with a self-contained bundle, e.g. for the Mac App Store\n\n"
          "Usage: productbuild {--content <content-path>} <product-output-path>\n"
          "\tBuild product with in-app content\n\n"
          "Usage: productbuild [--product <requirements-plist>] {--root <root-path> <install-path>} "
          "<product-output-path>\n"
          "\tBuild product with an xcodebuild destination root\n\n"
          "Usage: productbuild [options] --distribution <dist-path> [--package-path <search-path>] "
          "<product-output-path>\n"
          "\tBuild product with a distribution and the packages it references\n\n"
          "Usage: productbuild --synthesize [--product <requirements-plist>] {--package <pkg-path>} "
          "<distribution-output-path>\n"
          "\tSynthesize and write a distribution from component packages\n\n"
          "See productbuild(1) for details.\n\n",
          stderr);
    exit(1);
}

typedef NS_ENUM(int, Option) {
    OptionCertificate = 256,
    OptionComponent,
    OptionCompression,
    OptionContent,
    OptionExtraSignatures,
    OptionIdentifier,
    OptionIgnored,
    OptionKeychain,
    OptionLargePayload,
    OptionPlugins,
    OptionProduct,
    OptionQuiet,
    OptionRoot,
    OptionScripts,
    OptionSignatureSize,
    OptionSourceControlInfo,
    OptionSymbolication,
    OptionSynthesize,
    OptionTimestamp,
    OptionToolVersion,
    OptionVersion,
};

static const struct option long_options[] = {
    {"cert", required_argument, NULL, OptionCertificate},
    {"component", required_argument, NULL, OptionComponent},
    {"component-compression", required_argument, NULL, OptionCompression},
    {"content", required_argument, NULL, OptionContent},
    {"distribution", required_argument, NULL, 'd'},
    {"extra-signatures-path", required_argument, NULL, OptionExtraSignatures},
    {"identifier", required_argument, NULL, OptionIdentifier},
    {"keychain", required_argument, NULL, OptionKeychain},
    {"large-payload", no_argument, NULL, OptionLargePayload},
    // These three change nothing on macOS either.
    {"legacy", no_argument, NULL, OptionIgnored},
    {"net", no_argument, NULL, OptionIgnored},
    {"package", required_argument, NULL, 'p'},
    {"package-path", required_argument, NULL, 'I'},
    {"plugins", required_argument, NULL, OptionPlugins},
    {"product", required_argument, NULL, OptionProduct},
    {"quiet", no_argument, NULL, OptionQuiet},
    {"resources", required_argument, NULL, 'r'},
    {"root", required_argument, NULL, OptionRoot},
    {"scripts", required_argument, NULL, OptionScripts},
    {"sign", required_argument, NULL, 's'},
    {"signature-size", required_argument, NULL, OptionSignatureSize},
    {"snet", no_argument, NULL, OptionIgnored},
    {"source-control-info", required_argument, NULL, OptionSourceControlInfo},
    {"symbolication-path", required_argument, NULL, OptionSymbolication},
    {"synthesize", no_argument, NULL, OptionSynthesize},
    {"timestamp", optional_argument, NULL, OptionTimestamp},
    {"tool-version", no_argument, NULL, OptionToolVersion},
    {"ui", required_argument, NULL, 'u'},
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
        fail(@"output path \"%@\" is a directory; specify a path to the archive to be written.",
             output.lastPathComponent);
    }
}

static NSDictionary *read_definition(NSString *path) {
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        fail(@"No product definition plist found at \"%@\".\n", path);
    }
    NSDictionary *definition = [NSDictionary dictionaryWithContentsOfFile:path];
    if (!definition) {
        fail(@"Product definition plist \"%@\" is not valid.\n", path);
    }
    return definition;
}

typedef struct {
    // The option that names the source, whose path and optional location follow.
    int kind;
    NSString *path;
    NSString *location;
} source;

typedef struct {
    payload_encoding encoding;
    bool segments;
} packaging;

static void add_bundle(Product *product, const source *source, const packaging *packaging) {
    BundleComponent *added = [product addComponentAtPath:source->path location:source->location];
    NSString *minimum = product.minimumSystemVersions.firstObject;
    // Older systems cannot read a payload with LZMA.
    bool modern = packaging->encoding == ENCODING_LZMA && minimum &&
                  [minimum compare:@"10.10" options:NSNumericSearch] != NSOrderedAscending;
    [added writePackageWithEncoding:packaging->encoding == ENCODING_LZMA && !modern ? ENCODING_GZIP
                                                                                    : packaging->encoding
                           segments:packaging->segments
               minimumSystemVersion:modern ? minimum : nil];
}

static void add_root(Product *product, const source *source, const packaging *packaging) {
    BOOL directory;
    if (![NSFileManager.defaultManager fileExistsAtPath:source->path isDirectory:&directory] || !directory) {
        fail(@"Specified root path \"%@\" does not exist.", source->path);
    }
    NSString *type = source->kind == OptionContent ? @"in-app" : nil;
    RootComponent *root = [[RootComponent alloc] initWithPath:source->path location:source->location contentType:type];
    [root writePackageWithSegments:packaging->segments];
    [product addComponent:root];
}

static Product *create_product(const source *sources, size_t count, const packaging *packaging,
                               NSDictionary *definition) {
    Product *product = [Product new];
    if (packaging->segments) {
        report(@"Enforcing a mandated minimum OS version of (12.0) because large payloads is turned on.");
        [product requireSegments];
    }
    for (size_t index = 0; index < count; ++index) {
        // A path to a file with a slash at the end does not exist.
        if (sources[index].kind == 'p' && access(sources[index].path.fileSystemRepresentation, F_OK) != 0) {
            fail(@"Specified package path \"%@\" does not exist.", sources[index].path);
        }
    }
    for (size_t index = 0; index < count; ++index) {
        if (sources[index].kind == OptionComponent) {
            add_bundle(product, &sources[index], packaging);
        }
    }
    for (size_t index = 0; index < count; ++index) {
        const source *source = &sources[index];
        if (source->kind == OptionComponent) {
            continue;
        }
        if (source->kind == 'p') {
            PackageComponent *package = [[PackageComponent alloc] initWithPath:source->path location:source->location];
            if (package.segmented) {
                [product requireSegments];
            }
            [product addComponent:package];
        } else {
            add_root(product, source, packaging);
        }
    }
    if (definition) {
        [product applyDefinition:definition];
    }
    return product;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        source *sources = calloc((size_t)argc, sizeof(*sources));
        size_t source_count = 0;
        NSMutableArray<NSString *> *package_paths = [NSMutableArray array];
        NSMutableArray<NSString *> *certificates = [NSMutableArray array];
        NSString *definition_path = nil, *distribution_path = nil, *interface = nil, *identifier = nil, *version = nil;
        NSString *compression = @"default";
        bool synthesizes = false, segments = false;
        product_content content = {};
        product_signature signature = {.certificates = certificates};
        int option, index = 0;
        while ((option = getopt_long(argc, argv, "d:p:I:r:s:h", long_options, &index)) != -1) {
            NSString *value = optarg ? @(optarg) : nil;
            switch (option) {
            case OptionCertificate:
                [certificates addObject:value];
                break;
            case OptionComponent:
            case OptionContent:
            case OptionRoot:
            case 'p': {
                source *source = &sources[source_count++];
                source->kind = option;
                source->path = value;
                // The path to install at may follow.
                if (option != OptionContent && optind + 1 < argc && argv[optind][0] != '-') {
                    source->location = @(argv[optind++]);
                }
                break;
            }
            case OptionCompression:
                compression = value;
                break;
            case OptionExtraSignatures:
                content.extra_signatures = value;
                break;
            case OptionIdentifier:
                identifier = value;
                break;
            case OptionKeychain:
                signature.keychain = value;
                break;
            case OptionLargePayload:
                segments = true;
                break;
            case OptionPlugins:
                content.plugins = value;
                break;
            case OptionProduct:
                definition_path = value;
                break;
            case OptionQuiet:
                quiet = true;
                break;
            case OptionScripts:
                content.scripts = value;
                break;
            case OptionSignatureSize:
                signature.size = strtol(optarg, NULL, 0);
                break;
            case OptionSourceControlInfo:
                content.source_control_info = value;
                break;
            case OptionSymbolication:
                content.symbolication = value;
                break;
            case OptionSynthesize:
                synthesizes = true;
                break;
            case OptionTimestamp:
                if (value && ![value isEqualToString:@"none"]) {
                    fail(@"unsupported --timestamp value \"%@\".", value);
                }
                signature.timestamp = @(!value);
                break;
            case OptionToolVersion:
                puts("productbuild version 883");
                return 0;
            case OptionVersion:
                version = value;
                break;
            case 's':
                signature.identity = value;
                break;
            case 'u':
                interface = value;
                break;
            case 'r':
                content.resources = value;
                break;
            case 'd':
                distribution_path = value;
                break;
            case 'I':
                [package_paths addObject:value];
                break;
            case 'h':
                usage();
            default:
                break;
            }
        }
        if (argc - optind != 1) {
            usage();
        }
        NSString *output = @(argv[optind]);
        if (distribution_path && source_count) {
            fail(@"--distribution cannot be used with --package, --component, --content or --root; use "
                 @"--package-path to locate packages referenced by the given distribution.");
        }
        if (synthesizes && segments) {
            fail(@"--synthesize cannot be used with --large-payload.\n"
                 @"              The existing payload format used by the provided package(s) will be used.");
        }
        if (!distribution_path && !source_count) {
            fail(@"One of --distribution, --package, --component, --content or --root is required to specify the "
                 @"product contents.");
        }
        check_output(output);
        NSNumber *encoding = @{
            @"default" : @(ENCODING_GZIP),
            @"legacy" : @(ENCODING_GZIP),
            @"none" : @(ENCODING_NONE),
            @"auto" : @(ENCODING_LZMA),
        }[compression];
        if (!encoding) {
            fail(@"--component-compression argument must be one of \"auto\", \"none\", \"legacy\", or \"default\".");
        }

        if (distribution_path) {
            Distribution *distribution = [[Distribution alloc] initWithPath:distribution_path
                                                               packagePaths:package_paths
                                                                  interface:interface];
            content.resource_names = distribution.resources;
            write_product(output, distribution.components, nil,
                          [distribution documentWithIdentifier:identifier version:version], &content, &signature);
            report(@"Wrote product to %@", output);
            return 0;
        }
        packaging packaging = {.encoding = (payload_encoding)encoding.intValue, .segments = segments};
        Product *product = create_product(sources, source_count, &packaging,
                                          definition_path ? read_definition(definition_path) : nil);
        if (synthesizes) {
            NSError *error = nil;
            NSData *distribution = [product synthesizedDistributionForInterface:interface];
            if (![distribution writeToFile:output options:NSDataWritingAtomic error:&error]) {
                fail(@"Cannot write product to \"%@\". (%@)", output, error.localizedDescription);
            }
            report(@"Wrote synthesized distribution to %@", output);
            return 0;
        }
        NSData *distribution = [product distributionForInterface:interface identifier:identifier version:version];
        write_product(output, product.components, product.localizations, distribution, &content, &signature);
        report(@"Wrote product to %@", output);
        NSString *systems = product.supportedSystemVersions;
        if (systems) {
            report(@"Supported OS versions:%@", systems);
        }
    }
    return 0;
}
