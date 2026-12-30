#include <getopt.h>
#include <sys/stat.h>
#import "package_writer.h"
#import "productbuild/signature.h"

void report(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    printf("productsign: %s%s\n", [message substringToIndex:1].lowercaseString.UTF8String,
           [message substringFromIndex:1].UTF8String);
}

void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "productsign: error: %s\n", message.UTF8String);
    exit(1);
}

[[noreturn]] static void usage(void) {
    fputs("Usage: productsign [options] --sign <identity> <input-product-path> <output-product-path>\n\n", stderr);
    exit(1);
}

static bool is_packed(xar_file_t file) {
    const char *style = xar_attr_get(file, "data/encoding", "style");
    return style && strcmp(style, "application/octet-stream") != 0;
}

// Copies all members, which are compressed only if they were before.
static bool copy_members(xar_t input, xar_t output, NSString *temporary) {
    NSMutableDictionary<NSString *, NSValue *> *folders = [NSMutableDictionary dictionary];
    xar_iter_t iterator = xar_iter_new();
    bool copied = true;
    // A folder comes before its files.
    for (xar_file_t file = xar_file_first(input, iterator); file && copied; file = xar_file_next(iterator)) {
        char *member = xar_get_path(file);
        NSString *path = @(member);
        free(member);
        xar_file_t folder = folders[path.stringByDeletingLastPathComponent].pointerValue;
        const char *type = NULL, *size = NULL;
        xar_prop_get(file, "type", &type);
        if (type && strcmp(type, "directory") == 0) {
            folders[path] = [NSValue valueWithPointer:add_folder(output, folder, path.lastPathComponent)];
            continue;
        }
        bool empty = xar_prop_get(file, "data/size", &size) != 0 || strcmp(size, "0") == 0;
        copied = (empty ? [NSData.data writeToFile:temporary atomically:NO]
                        : xar_extract_tofile(input, file, temporary.fileSystemRepresentation) == 0) &&
                 (is_packed(file) ? add_file : add_uncompressed)(output, folder, path.lastPathComponent, temporary);
        unlink(temporary.fileSystemRepresentation);
    }
    xar_iter_free(iterator);
    return copied;
}

typedef NS_ENUM(int, Option) {
    OptionCertificate = 256,
    OptionKeychain,
    OptionSignatureSize,
    OptionTimestamp,
    OptionToolVersion,
};

static const struct option long_options[] = {
    {"cert", required_argument, NULL, OptionCertificate},
    {"keychain", required_argument, NULL, OptionKeychain},
    {"sign", required_argument, NULL, 's'},
    {"signature-size", required_argument, NULL, OptionSignatureSize},
    {"timestamp", optional_argument, NULL, OptionTimestamp},
    {"tool-version", no_argument, NULL, OptionToolVersion},
    {},
};

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSMutableArray<NSString *> *certificates = [NSMutableArray array];
        product_signature signature = {.certificates = certificates};
        int option;
        while ((option = getopt_long(argc, argv, "s:h", long_options, NULL)) != -1) {
            NSString *value = optarg ? @(optarg) : nil;
            switch (option) {
            case OptionCertificate:
                [certificates addObject:value];
                break;
            case OptionKeychain:
                signature.keychain = value;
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
                puts("productsign version 883");
                return 0;
            case 's':
                signature.identity = value;
                break;
            default:
                usage();
            }
        }
        if (argc - optind != 2) {
            usage();
        }
        NSString *input = @(argv[optind]), *output = @(argv[optind + 1]);
        NSFileManager *files = NSFileManager.defaultManager;
        if (!signature.identity) {
            fail(@"--sign is required to specify a signing identity.");
        }
        BOOL is_directory;
        if (![files fileExistsAtPath:input]) {
            fail(@"input product archive \"%@\" not found.", input);
        }
        struct stat source, target;
        if (stat(input.fileSystemRepresentation, &source) == 0 && stat(output.fileSystemRepresentation, &target) == 0 &&
            source.st_ino == target.st_ino && source.st_dev == target.st_dev) {
            fail(@"input and output product archive paths cannot be the same.");
        }
        if ([files fileExistsAtPath:output isDirectory:&is_directory] && is_directory) {
            fail(@"The output path must be a file.");
        }
        xar_t original = xar_open(input.fileSystemRepresentation, READ);
        if (!original) {
            fail(@"Can't read input product archive \"%@\"", input);
        }
        xar_t archive = create_package(output);
        if (!archive) {
            fail(@"Can't write to output product archive \"%@\" (%s)", output, strerror(errno));
        }
        NSString *reason = add_signatures(archive, &signature);
        NSString *temporary = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (!reason && !copy_members(original, archive, temporary)) {
            reason = @"Can't add contents of input archive to output.";
        }
        if (xar_close(archive) != 0 && !reason) {
            reason = @"Failed to sign the product.";
        }
        xar_close(original);
        if (reason) {
            unlink(output.fileSystemRepresentation);
            fail(@"%@", reason);
        }
        report(@"Wrote signed product archive to %@", output);
    }
    return 0;
}
