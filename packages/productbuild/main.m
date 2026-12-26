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
          "See productbuild(1) for details.\n\n",
          stderr);
    exit(1);
}

typedef NS_ENUM(int, Option) {
    OptionCertificate = 256,
    OptionComponent,
    OptionCompression,
    OptionExtraSignatures,
    OptionIdentifier,
    OptionKeychain,
    OptionPlugins,
    OptionProduct,
    OptionQuiet,
    OptionScripts,
    OptionSignatureSize,
    OptionSourceControlInfo,
    OptionSymbolication,
    OptionTimestamp,
    OptionToolVersion,
    OptionUnsupported,
    OptionVersion,
};

static const struct option long_options[] = {
    {"cert", required_argument, NULL, OptionCertificate},
    {"component", required_argument, NULL, OptionComponent},
    {"component-compression", required_argument, NULL, OptionCompression},
    {"content", required_argument, NULL, OptionUnsupported},
    {"distribution", required_argument, NULL, 'd'},
    {"extra-signatures-path", required_argument, NULL, OptionExtraSignatures},
    {"identifier", required_argument, NULL, OptionIdentifier},
    {"keychain", required_argument, NULL, OptionKeychain},
    {"large-payload", no_argument, NULL, OptionUnsupported},
    {"legacy", no_argument, NULL, OptionUnsupported},
    {"net", no_argument, NULL, OptionUnsupported},
    {"package", required_argument, NULL, 'p'},
    {"package-path", required_argument, NULL, 'I'},
    {"plugins", required_argument, NULL, OptionPlugins},
    {"product", required_argument, NULL, OptionProduct},
    {"quiet", no_argument, NULL, OptionQuiet},
    {"resources", required_argument, NULL, 'r'},
    {"root", required_argument, NULL, OptionUnsupported},
    {"scripts", required_argument, NULL, OptionScripts},
    {"sign", required_argument, NULL, 's'},
    {"signature-size", required_argument, NULL, OptionSignatureSize},
    {"snet", no_argument, NULL, OptionUnsupported},
    {"source-control-info", required_argument, NULL, OptionSourceControlInfo},
    {"symbolication-path", required_argument, NULL, OptionSymbolication},
    {"synthesize", no_argument, NULL, OptionUnsupported},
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

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSMutableArray<NSArray<NSString *> *> *components = [NSMutableArray array];
        NSMutableArray<NSString *> *certificates = [NSMutableArray array];
        NSString *definition_path = nil, *interface = nil, *identifier = nil, *version = nil;
        NSString *compression = @"default";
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
                // The path to install at may follow.
                if (optind + 1 < argc && argv[optind][0] != '-') {
                    [components addObject:@[ value, @(argv[optind++]) ]];
                } else {
                    [components addObject:@[ value ]];
                }
                break;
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
                // Only a distribution uses resources.
                break;
            case 'd':
            case 'I':
            case 'p':
            case OptionUnsupported:
                fail(@"only products of components are supported; use --component to specify the product contents.");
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
        if (!components.count) {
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

        NSDictionary *definition = definition_path ? read_definition(definition_path) : nil;
        Product *product = [Product new];
        for (NSArray<NSString *> *component in components) {
            BundleComponent *added = [product addComponentAtPath:component[0]
                                                  location:component.count > 1 ? component[1] : nil];
            NSString *minimum = product.minimumSystemVersions.firstObject;
            // Older systems cannot read a payload with LZMA.
            bool modern = encoding.intValue == ENCODING_LZMA && minimum &&
                          [minimum compare:@"10.10" options:NSNumericSearch] != NSOrderedAscending;
            [added writePackageWithEncoding:encoding.intValue == ENCODING_LZMA && !modern
                                                ? ENCODING_GZIP
                                                : (payload_encoding)encoding.intValue
                       minimumSystemVersion:modern ? minimum : nil];
        }
        if (definition) {
            [product applyDefinition:definition];
        }
        NSData *distribution = [product distributionForInterface:interface identifier:identifier version:version];
        write_product(output, product, distribution, &content, &signature);
        report(@"Wrote product to %@", output);
        NSString *systems = product.supportedSystemVersions;
        if (systems) {
            report(@"Supported OS versions:%@", systems);
        }
    }
    return 0;
}
