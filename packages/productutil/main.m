#include <Security/Security.h>
#include <getopt.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <unistd.h>
#import "expand.h"
#import "productutil.h"
#include "signature.h"

[[noreturn]] static void fail(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "productutil: error: %s\n", message.UTF8String);
    exit(1);
}

static NSString *trust_name(trust_level level) {
    switch (level) {
    case TRUST_INVALID_SIGNATURE:
        return @"InvalidSignature";
    case TRUST_REVOKED:
        return @"Revoked";
    case TRUST_NOT_TRUSTED:
        return @"NotTrusted";
    case TRUST_NOT_SIGNED:
        return @"NotSigned";
    case TRUST_EXPIRED_CERTIFICATE:
        return @"ExpiredCertificate";
    case TRUST_SYSTEM:
        return @"SystemDomain";
    case TRUST_DEVELOPER:
        return @"AppleDeveloperDevelopment";
    case TRUST_TESTFLIGHT_DEVELOPMENT:
        return @"AppleTestFlightDistributedDevelopment";
    case TRUST_TESTFLIGHT:
        return @"AppleTestFlightDistributedProduction";
    case TRUST_DEVELOPER_ID:
        return @"AppleDeveloperID";
    case TRUST_APP_STORE_DEVELOPMENT:
        return @"AppleDistributedDevelopment";
    case TRUST_APP_STORE:
        return @"AppleDistributedProduction";
    case TRUST_APPLE_SOFTWARE:
        return @"AppleSoftwareProduction";
    }
}

// The product has a valid signature when it is one for submitting it to the App Store, or that of Apple.
static NSDictionary *check_signature(xar_t archive) {
    CFArrayRef certificates;
    trust_level level = archive_trust(archive, &certificates);
    NSMutableArray *names = [NSMutableArray array];
    for (id certificate in CFBridgingRelease(certificates)) {
        CFStringRef name = nullptr;
        if (SecCertificateCopyCommonName((__bridge SecCertificateRef)certificate, &name) == errSecSuccess && name) {
            [names addObject:CFBridgingRelease(name)];
        }
    }
    bool verified = level == TRUST_DEVELOPER || level == TRUST_APPLE_SOFTWARE, intact = archive_verify(archive);
    return @{
        @"certificate-chain" : names,
        @"contents-verified" : @(intact),
        @"signature-verified" : @(verified),
        @"trust-level" : trust_name(level),
        @"validated" : verified && intact ? @YES : @NO,
    };
}

static Distribution *read_distribution(xar_t archive) {
    xar_file_t file = archive_find(archive, "Distribution");
    char *content = nullptr;
    size_t size = 0;
    if (!file || xar_extract_tobuffersz(archive, file, &content, &size) != 0) {
        return nil;
    }
    return [[Distribution alloc] initWithData:[NSData dataWithBytesNoCopy:content length:size freeWhenDone:YES]];
}

static NSString *expand(xar_t archive, NSString *directory) {
    if (mkdir(directory.fileSystemRepresentation, 0755) != 0) {
        return @(strerror(errno));
    }
    char root[PATH_MAX];
    if (!realpath(directory.fileSystemRepresentation, root)) {
        return @(strerror(errno));
    }
    NSString *target = @(root);
    NSArray<NSString *> *packed = @[ @"payload", @"largesegmentedpayload", @"scripts", @"plugins" ];
    __block NSString *failure = nil;
    each_member(archive, ^(xar_file_t file, NSString *path) {
        payload_encoding encoding;
        bool unpacks = [packed containsObject:path.lastPathComponent.lowercaseString];
        failure = failure ?: extract_member(archive, file, [target stringByAppendingPathComponent:path],
                                            unpacks ? &encoding : nullptr);
    });
    return failure;
}

static void write_result(NSDictionary *result, int output) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:result
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    dup2(output, STDOUT_FILENO);
    fwrite(data.bytes, 1, data.length, stdout);
    putchar('\n');
}

typedef struct {
    NSString *__unsafe_unretained package, *__unsafe_unretained directory;
    bool summarizes, checks_signature, skips_attributes;
} request;

// Returns the errors of the product and adds what else there is to know about it to the result.
static NSArray<NSDictionary *> *examine(const request *request, NSMutableDictionary *result) {
    NSString *package = request->package;
    struct stat info;
    if (stat(package.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)) {
        return @[ product_error(@"ProductIsDirectory", @"Product archive \"%@\" is a directory", package) ];
    }
    xar_t archive = xar_open(package.fileSystemRepresentation, READ);
    Distribution *distribution = archive ? read_distribution(archive) : nil;
    if (!distribution) {
        return @[ product_error(@"ProductIsBadArchive", @"Product archive \"%@\" is not a valid format", package) ];
    }
    if (request->checks_signature) {
        result[@"product-signature"] = check_signature(archive);
    }
    NSString *failure = request->directory ? expand(archive, request->directory) : nil;
    xar_close(archive);
    if (failure) {
        return @[ product_error(@"CannotExpandProduct", @"Product archive \"%@\" could not be expanded (%@)", package,
                                failure) ];
    }
    bool superuser = geteuid() == 0;
    if (!request->directory || (!request->summarizes && (request->skips_attributes || superuser))) {
        return @[];
    }
    // Only the superuser can expand files with their owner.
    checked_attributes attributes = {
        .permissions = !request->skips_attributes,
        .owner = !request->skips_attributes && superuser,
    };
    NSArray *errors = check_product(request->directory, distribution, attributes);
    if (request->summarizes) {
        NSDictionary *summary;
        NSArray *problems = summarize_product(request->directory, distribution, &summary);
        errors = [errors arrayByAddingObjectsFromArray:problems];
        if (!problems.count) {
            result[@"product-metadata"] = summary;
        }
    }
    return errors;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        static const struct option options[] = {
            {"package", required_argument, nullptr, 'p'},
            {"expand", required_argument, nullptr, 'x'},
            {"extract-metadata", no_argument, nullptr, 'm'},
            {"check-signature", no_argument, nullptr, 's'},
            {"skip-attr-checks", no_argument, nullptr, 'a'},
            // The App Store prepares its downloads with these.
            {"preflight", required_argument, nullptr, 'u'},
            {"preflight-metadata", required_argument, nullptr, 'u'},
            {"flatten", required_argument, nullptr, 'u'},
            {"baseline", required_argument, nullptr, 'u'},
            {"noicon", no_argument, nullptr, 'u'},
            {"any-sig", no_argument, nullptr, 'u'},
            {"apple-sig", no_argument, nullptr, 'u'},
            {"preserve-payload", no_argument, nullptr, 'u'},
            {"ia", no_argument, nullptr, 'u'},
            {"compression", required_argument, nullptr, 'u'},
            {"binary-patches", required_argument, nullptr, 'u'},
            {"patch-options", required_argument, nullptr, 'u'},
            {"extract-payload-path", required_argument, nullptr, 'u'},
            {"extract-bundle-path", required_argument, nullptr, 'u'},
            {},
        };
        NSString *package = nil, *directory = nil;
        bool summarizes = false, checks_signature = false, skips_attributes = false;
        int option, index;
        while ((option = getopt_long(argc, argv, "", options, &index)) != -1) {
            switch (option) {
            case 'p':
                package = @(optarg);
                break;
            case 'x':
                directory = @(optarg);
                break;
            case 'm':
                summarizes = true;
                break;
            case 's':
                checks_signature = true;
                break;
            case 'a':
                skips_attributes = true;
                break;
            case 'u':
                fail(@"--%s is not supported.", options[index].name);
            }
        }
        NSFileManager *files = NSFileManager.defaultManager;
        if (optind < argc) {
            fail(@"%d unexpected extra argument(s)", argc - optind);
        }
        if (!package) {
            fail(@"input product archive must be specified with --package.");
        }
        if (![files fileExistsAtPath:package]) {
            fail(@"input product archive \"%@\" not found.", package);
        }
        if (summarizes && !directory) {
            fail(@"--extract-metadata requires --expand.");
        }
        if (directory) {
            NSString *parent = directory.stringByDeletingLastPathComponent;
            if ([files fileExistsAtPath:directory]) {
                fail(@"--expand path \"%@\" already exists.", directory);
            }
            if (parent.length && ![files fileExistsAtPath:parent]) {
                fail(@"--expand parent path \"%@\" does not exist.", parent);
            }
            directory = [NSURL fileURLWithPath:directory].absoluteURL.path;
        }

        // The result is all that may appear in the output.
        int output = dup(STDOUT_FILENO);
        dup2(STDERR_FILENO, STDOUT_FILENO);
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        result[@"tool-version"] = @"InstallCmds-883";
        request request = {package, directory, summarizes, checks_signature, skips_attributes};
        NSArray *errors = examine(&request, result);
        if (summarizes || errors.count) {
            result[@"product-errors"] = errors;
        }
        write_result(result, output);
    }
    return 0;
}
