#import "codesign.h"

#include <ctype.h>
#include <getopt.h>
#include <dlfcn.h>
#include <mach-o/arch.h>
#include <mach-o/utils.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    OPTION_HELP = 256,
    OPTION_VERIFY_RESOURCE,
    OPTION_LAUNCH_CONSTRAINT_SELF,
    OPTION_LAUNCH_CONSTRAINT_PARENT,
    OPTION_LAUNCH_CONSTRAINT_RESPONSIBLE,
    OPTION_LIBRARY_CONSTRAINT,
    OPTION_ALL_ARCHITECTURES,
    OPTION_CONSTRAINT_CATEGORY,
    OPTION_BUNDLE_VERSION,
    OPTION_CHECK_EXPIRATION,
    OPTION_CHECK_NOTARIZATION,
    OPTION_CHECK_REVOCATION,
    OPTION_ENFORCE_CONSTRAINT_VALIDITY,
    OPTION_VALIDATE_CONSTRAINT,
    OPTION_CODEDIRECTORY,
    OPTION_CONTINUE,
    OPTION_DEEP,
    OPTION_DER,
    OPTION_DETACHED_DATABASE,
    OPTION_DIGEST_ALGORITHM,
    OPTION_DRYRUN,
    OPTION_DUMP_CMS,
    OPTION_EDIT_ARCH,
    OPTION_EDIT_CMS,
    OPTION_ENTITLEMENTS,
    OPTION_EXTRACT_CERTIFICATES,
    OPTION_DESIGNATED_LWCR,
    OPTION_FEATURES,
    OPTION_FILE_LIST,
    OPTION_FORCE_LIBRARY_ENTITLEMENTS,
    OPTION_GENERATE_PRE_ENCRYPT_HASHES,
    OPTION_GENERATE_ENTITLEMENT_DER,
    OPTION_IGNORE_RESOURCES,
    OPTION_KEYCHAIN,
    OPTION_LEGACY_SIGNING,
    OPTION_NO_LEGACY_SIGNING,
    OPTION_NO_MACHO,
    OPTION_NO_STRICT,
    OPTION_NO_TSA_CERTS,
    OPTION_NUMERIC_ERRORS,
    OPTION_OMIT_ADHOC_FLAG,
    OPTION_PLATFORM_IDENTIFIER,
    OPTION_PREFIX,
    OPTION_PRESERVE_AFSC,
    OPTION_PRESERVE_METADATA,
    OPTION_REMOVE_SIGNATURE,
    OPTION_RESOURCE_RULES,
    OPTION_STRICT,
    OPTION_SDKROOT,
    OPTION_SEAL_ROOT,
    OPTION_SIGNATURE_SIZE,
    OPTION_SIGNING_TIME,
    OPTION_SKIP_ROOT_EXCEPTION,
    OPTION_SKIP_VALIDATION,
    OPTION_TEAM_IDENTIFIER,
    OPTION_TIMESTAMP,
    OPTION_VALIDATE_PRE_ENCRYPT_HASHES,
    OPTION_RUNTIME_VERSION,
    OPTION_XML,
    OPTION_STRIP_DISALLOWED_XATTRS,
    OPTION_SINGLE_THREADED_SIGNING,
    OPTION_USE_SOFTWARE_SIGNING_CERT,
};

static const struct option options[] = {
    {"architecture", required_argument, nullptr, 'a'},
    {"dump", no_argument, nullptr, 'd'},
    {"display", no_argument, nullptr, 'd'},
    {"detached", required_argument, nullptr, 'D'},
    {"edit", no_argument, nullptr, 'e'},
    {"force", no_argument, nullptr, 'f'},
    {"help", no_argument, nullptr, OPTION_HELP},
    {"identifier", required_argument, nullptr, 'i'},
    {"options", required_argument, nullptr, 'o'},
    {"pagesize", required_argument, nullptr, 'P'},
    {"requirements", required_argument, nullptr, 'r'},
    {"test-requirement", required_argument, nullptr, 'R'},
    {"sign", required_argument, nullptr, 's'},
    {"verbose", optional_argument, nullptr, 'v'},
    {"verify", no_argument, nullptr, 'v'},
    {"verify-resource", no_argument, nullptr, OPTION_VERIFY_RESOURCE},
    {"launch-constraint-self", required_argument, nullptr, OPTION_LAUNCH_CONSTRAINT_SELF},
    {"launch-constraint-parent", required_argument, nullptr, OPTION_LAUNCH_CONSTRAINT_PARENT},
    {"launch-constraint-responsible", required_argument, nullptr, OPTION_LAUNCH_CONSTRAINT_RESPONSIBLE},
    {"library-constraint", required_argument, nullptr, OPTION_LIBRARY_CONSTRAINT},
    {"constraint-category", required_argument, nullptr, OPTION_CONSTRAINT_CATEGORY},
    {"all-architectures", no_argument, nullptr, OPTION_ALL_ARCHITECTURES},
    {"bundle-version", required_argument, nullptr, OPTION_BUNDLE_VERSION},
    {"check-expiration", no_argument, nullptr, OPTION_CHECK_EXPIRATION},
    {"check-notarization", no_argument, nullptr, OPTION_CHECK_NOTARIZATION},
    {"check-revocation", no_argument, nullptr, OPTION_CHECK_REVOCATION},
    {"enforce-constraint-validity", no_argument, nullptr, OPTION_ENFORCE_CONSTRAINT_VALIDITY},
    {"validate-constraint", no_argument, nullptr, OPTION_VALIDATE_CONSTRAINT},
    {"codedirectory", required_argument, nullptr, OPTION_CODEDIRECTORY},
    {"continue", no_argument, nullptr, OPTION_CONTINUE},
    {"deep", no_argument, nullptr, OPTION_DEEP},
    {"deep-verify", no_argument, nullptr, OPTION_DEEP},
    {"der", no_argument, nullptr, OPTION_DER},
    {"detached-database", optional_argument, nullptr, OPTION_DETACHED_DATABASE},
    {"digest-algorithm", required_argument, nullptr, OPTION_DIGEST_ALGORITHM},
    {"dryrun", no_argument, nullptr, OPTION_DRYRUN},
    {"dump-cms", required_argument, nullptr, OPTION_DUMP_CMS},
    {"edit-arch", required_argument, nullptr, OPTION_EDIT_ARCH},
    {"edit-cms", required_argument, nullptr, OPTION_EDIT_CMS},
    {"entitlements", required_argument, nullptr, OPTION_ENTITLEMENTS},
    {"expired", no_argument, nullptr, OPTION_CHECK_EXPIRATION},
    {"extract-certificates", optional_argument, nullptr, OPTION_EXTRACT_CERTIFICATES},
    {"designated-lwcr", no_argument, nullptr, OPTION_DESIGNATED_LWCR},
    {"features", optional_argument, nullptr, OPTION_FEATURES},
    {"file-list", required_argument, nullptr, OPTION_FILE_LIST},
    {"force-library-entitlements", no_argument, nullptr, OPTION_FORCE_LIBRARY_ENTITLEMENTS},
    {"generate-pre-encrypt-hashes", no_argument, nullptr, OPTION_GENERATE_PRE_ENCRYPT_HASHES},
    {"generate-entitlement-der", no_argument, nullptr, OPTION_GENERATE_ENTITLEMENT_DER},
    {"ignore-resources", no_argument, nullptr, OPTION_IGNORE_RESOURCES},
    {"keychain", required_argument, nullptr, OPTION_KEYCHAIN},
    {"legacy-signing", no_argument, nullptr, OPTION_LEGACY_SIGNING},
    {"no-legacy-signing", no_argument, nullptr, OPTION_NO_LEGACY_SIGNING},
    {"no-macho", no_argument, nullptr, OPTION_NO_MACHO},
    {"no-strict", no_argument, nullptr, OPTION_NO_STRICT},
    {"no-tsa-certs", no_argument, nullptr, OPTION_NO_TSA_CERTS},
    {"numeric-errors", no_argument, nullptr, OPTION_NUMERIC_ERRORS},
    {"omit-adhoc-flag", no_argument, nullptr, OPTION_OMIT_ADHOC_FLAG},
    {"platform-identifier", required_argument, nullptr, OPTION_PLATFORM_IDENTIFIER},
    {"prefix", required_argument, nullptr, OPTION_PREFIX},
    {"preserve-afsc", optional_argument, nullptr, OPTION_PRESERVE_AFSC},
    {"preserve-metadata", optional_argument, nullptr, OPTION_PRESERVE_METADATA},
    {"remove-signature", no_argument, nullptr, OPTION_REMOVE_SIGNATURE},
    {"resource-rules", required_argument, nullptr, OPTION_RESOURCE_RULES},
    {"strict", optional_argument, nullptr, OPTION_STRICT},
    {"revoked", no_argument, nullptr, OPTION_CHECK_REVOCATION},
    {"sdkroot", required_argument, nullptr, OPTION_SDKROOT},
    {"seal-root", no_argument, nullptr, OPTION_SEAL_ROOT},
    {"signature-size", required_argument, nullptr, OPTION_SIGNATURE_SIZE},
    {"signing-time", required_argument, nullptr, OPTION_SIGNING_TIME},
    {"skip-root-exception", no_argument, nullptr, OPTION_SKIP_ROOT_EXCEPTION},
    {"skip-validation", no_argument, nullptr, OPTION_SKIP_VALIDATION},
    {"team-identifier", required_argument, nullptr, OPTION_TEAM_IDENTIFIER},
    {"timestamp", optional_argument, nullptr, OPTION_TIMESTAMP},
    {"validate-pre-encrypt-hashes", no_argument, nullptr, OPTION_VALIDATE_PRE_ENCRYPT_HASHES},
    {"runtime-version", required_argument, nullptr, OPTION_RUNTIME_VERSION},
    {"xml", no_argument, nullptr, OPTION_XML},
    {"strip-disallowed-xattrs", no_argument, nullptr, OPTION_STRIP_DISALLOWED_XATTRS},
    {"single-threaded-signing", no_argument, nullptr, OPTION_SINGLE_THREADED_SIGNING},
    {"use-software-signing-cert", no_argument, nullptr, OPTION_USE_SOFTWARE_SIGNING_CERT},
    {nullptr, 0, nullptr, 0},
};

[[noreturn]] static void usage(void) {
    fputs("Usage: codesign -s identity [-fv*] [-o flags] [-r reqs] [-i ident] path ... # sign\n"
          "       codesign -v [-v*] [-R=<req string>|-R <req file path>] path ... # verify\n"
          "       codesign -d [options] path ... # display contents\n"
          "       codesign --validate-constraint path ... # check the supplied constraint plist\n",
          stderr);
    exit(2);
}

void fatal(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vfprintf(stderr, format, arguments);
    va_end(arguments);
    fputc('\n', stderr);
    exit(1);
}

static uint32_t parse_flags(const char *text) {
    if (isdigit((unsigned char)text[0])) {
        char *end;
        unsigned long number = strtoul(text, &end, 0);
        if (*end != '\0') {
            fatal("invalid argument \"%s\"", text);
        }
        return (uint32_t)number;
    }
    uint32_t flags = 0;
    char *copy = strdup(text);
    char *rest = copy;
    for (char *word = strsep(&rest, ","); word != nullptr; word = strsep(&rest, ",")) {
        bool known = false;
        for (const SecCodeDirectoryFlagTable *item = kSecCodeDirectoryFlagTable; item->name != nullptr; ++item) {
            if (item->signable && strncmp(item->name, word, strlen(word)) == 0) {
                flags |= item->value;
                known = true;
                break;
            }
        }
        if (!known) {
            fatal("invalid argument \"%s\"", word);
        }
    }
    free(copy);
    return flags;
}

static NSArray *digests(NSString *argument) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *name in [argument componentsSeparatedByString:@","]) {
        unsigned match = 0;
        for (unsigned i = 1; digest_names[i]; i++) {
            if ([name isEqualToString:@(digest_names[i])]) {
                match = i;
                break;
            }
            if ([@(digest_names[i]) hasPrefix:name]) {
                if (match) {
                    fatal("%s: ambiguous hash specification (%s or %s)", name.UTF8String, digest_names[match],
                          digest_names[i]);
                }
                match = i;
            }
        }
        if (!match) {
            fatal("%s: unknown hash specification", name.UTF8String);
        }
        [result addObject:@(match)];
    }
    if ([result containsObject:@(kSecCodeSignatureHashSHA1)]) {
        if (result.count == 1) {
            fatal("error: signing with only SHA1 not allowed. Please remove `sha1` from the `--digest-algorithm` code "
                  "signing flag.");
        }
        fprintf(stderr, "warning: signing with SHA1 will be deprecated soon. Please remove `sha1` from the "
                        "`--digest-algorithm=sha1` code signing flag.\n");
    }
    return result;
}

static NSNumber *preserve_metadata(const char *argument) {
    NSDictionary *names = @{
        @"identifier" : @(kSecCodeSignerPreserveIdentifier),
        @"requirements" : @(kSecCodeSignerPreserveRequirements),
        @"entitlements" : @(kSecCodeSignerPreserveEntitlements),
        @"resource-rules" : @(kSecCodeSignerPreserveResourceRules),
        @"flags" : @(kSecCodeSignerPreserveFlags),
        @"team-identifier" : @(kSecCodeSignerPreserveTeamIdentifier),
        @"digest-algorithm" : @(kSecCodeSignerPreserveDigestAlgorithm),
        @"pre-encrypt-hashes" : @(kSecCodeSignerPreservePEH),
        @"runtime" : @(kSecCodeSignerPreserveRuntime),
        @"launch-constraints" : @(kSecCodeSignerPreserveLaunchConstraints),
        @"library-constraints" : @(kSecCodeSignerPreserveLibraryConstraints),
    };
    if (!argument) {
        fputs("warning: default usage of --preserve-metadata implies \"resource-rules\" (deprecated in Mac OS X >= "
              "10.10)!\n",
              stderr);
    }
    uint32_t flags = 0;
    NSString *list = argument ? @(argument) : @"identifier,requirements,entitlements,resource-rules,flags";
    for (NSString *name in [list componentsSeparatedByString:@","]) {
        if (!name.length) {
            continue;
        }
        if (!names[name]) {
            fatal("invalid argument \"%s\"", name.UTF8String);
        }
        flags |= [names[name] unsignedIntValue];
    }
    return @(flags);
}

static const char *posix_message(NSError *error) {
    NSError *underlying = error.userInfo[NSUnderlyingErrorKey] ?: error;
    return [underlying.domain isEqualToString:NSPOSIXErrorDomain] ? strerror((int)underlying.code)
                                                                  : underlying.localizedDescription.UTF8String;
}

static id requirement(const char *argument, uint32_t magic) {
    if (*argument == '=') {
        return @(argument + 1);
    }
    NSError *error = nil;
    NSData *data = strcmp(argument, "-") ? [NSData dataWithContentsOfURL:file_url(argument) options:0 error:&error]
                                         : read_data(argument);
    if (!data) {
        fprintf(stderr, "%s: %s\n", argument, posix_message(error));
        fatal("invalid requirement specification");
    }
    const CS_GenericBlob *header = data.bytes;
    if (data.length >= sizeof(*header) && ntohl(header->magic) == magic) {
        if (ntohl(header->length) != data.length) {
            fatal("%s: invalid requirement length", argument);
        }
        return data;
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) {
        fatal("%s: invalid requirement", argument);
    }
    return text;
}

static NSData *blob(uint32_t magic, NSData *data) {
    CS_GenericBlob header = {htonl(magic), htonl(sizeof(header) + data.length)};
    NSMutableData *result = [NSMutableData dataWithBytes:&header length:sizeof(header)];
    [result appendData:data];
    return result;
}

static NSData *entitlement_blob(const char *path) {
    NSData *data = strcmp(path, "-") ? [NSData dataWithContentsOfURL:file_url(path)] : read_data(path);
    if (!data) {
        fatal("%s: cannot read entitlement data", path);
    }
    if (!data.length) {
        fatal("The entitlements file is empty");
    }
    const CS_GenericBlob *header = data.bytes;
    if (data.length >= sizeof(*header) && ntohl(header->magic) == CSMAGIC_EMBEDDED_ENTITLEMENTS) {
        if (ntohl(header->length) != data.length) {
            fatal("%s: invalid length in entitlement blob", path);
        }
        return data;
    }
    NSPropertyListFormat format;
    NSError *error;
    id list = [NSPropertyListSerialization propertyListWithData:data options:0 format:&format error:&error];
    if (![list isKindOfClass:NSDictionary.class]) {
        fatal("%s: %s", path, error.localizedDescription.UTF8String ?: "expected entitlement dictionary");
    }
    if (format != NSPropertyListXMLFormat_v1_0) {
        data = [NSPropertyListSerialization dataWithPropertyList:list
                                                          format:NSPropertyListXMLFormat_v1_0
                                                         options:0
                                                           error:&error];
        if (!data) {
            fatal("%s: %s", path, error.localizedDescription.UTF8String);
        }
    }
    return blob(CSMAGIC_EMBEDDED_ENTITLEMENTS, data);
}

static void report(const char *path, OSStatus status, NSError *error, bool numeric, bool details) {
    if (numeric && status < 0) {
        printf("%d\n", status);
    }
    fprintf(stderr, "%s: %s\n", path, status_message(status).UTF8String);
    NSDictionary *info = error.userInfo;
    NSURL *component = info[KEY(kSecCFErrorPath)];
    if (component) {
        fprintf(stderr, "In subcomponent: %s\n", component.path.UTF8String);
    }
    NSString *arch = info[KEY(kSecCFErrorArchitecture)];
    if (arch) {
        fprintf(stderr, "In architecture: %s\n", arch.UTF8String);
    }
    NSString *syntax = info[KEY(kSecCFErrorRequirementSyntax)];
    if (syntax.length) {
        fprintf(stderr, "Requirement syntax error(s):\n%s%s", syntax.UTF8String, [syntax hasSuffix:@"\n"] ? "" : "\n");
    }
    if (!details) {
        return;
    }

    const struct {
        CFStringRef key;
        const char *label;
    } resources[] = {
        {kSecCFErrorResourceAdded, "file added"},
        {kSecCFErrorResourceAltered, "file modified"},
        {kSecCFErrorResourceMissing, "file missing"},
        {kSecCFErrorResourceSideband, "file with invalid attached data"},
    };

    for (size_t i = 0; i < sizeof(resources) / sizeof(*resources); i++) {
        id value = info[KEY(resources[i].key)];
        for (id item in !value || [value isKindOfClass:NSArray.class] ? value : @[ value ]) {
            NSString *detail = [item isKindOfClass:NSURL.class] ? [item path] : [item description];
            printf("%s: %s\n", resources[i].label, detail.UTF8String);
        }
    }
}

static OSStatus file_list(SecStaticCodeRef code, const char *path) {
    CFDictionaryRef result;
    OSStatus status = SecCodeCopySigningInformation(code, kSecCSContentInformation, &result);
    if (status) {
        return status;
    }
    NSDictionary *info = CFBridgingRelease(result);
    FILE *file = strcmp(path, "-") == 0 ? stdout : fopen(path, "a");
    if (!file) {
        return errno;
    }
    for (NSURL *url in info[KEY(kSecCodeInfoChangedFiles)]) {
        fprintf(file, "%s\n", url.path.fileSystemRepresentation);
    }
    return (file == stdout ? fflush(file) : fclose(file)) ? errno : 0;
}

@interface LWCR : NSObject
+ (instancetype)withVersion:(int64_t)version
     withConstraintCategory:(int64_t)category
           withRequirements:(NSDictionary *)requirements
                  withError:(NSError **)error;
- (NSData *)externalRepresentation;
@end

NSData *encode_constraint(NSDictionary *requirements, int category) {
    dlopen("/usr/lib/libTLE.dylib", RTLD_LAZY | RTLD_LOCAL);
    Class type = NSClassFromString(@"LWCR");
    if (![type respondsToSelector:@selector(withVersion:withConstraintCategory:withRequirements:withError:)]) {
        fatal("%s", status_message(errSecUnimplemented).UTF8String);
    }
    NSError *error = nil;
    LWCR *value = [type withVersion:1 withConstraintCategory:category withRequirements:requirements withError:&error];
    NSData *data = value.externalRepresentation;
    if (!data) {
        fatal("Error parsing light weight code requirement data: %s", error.localizedDescription.UTF8String);
    }
    return data;
}

enum constraint_kind { LAUNCH_CONSTRAINT = 1, LIBRARY_CONSTRAINT = 8 };

static NSDictionary *read_constraint(const char *path) {
    NSDictionary *requirements = [NSDictionary dictionaryWithContentsOfURL:file_url(path)];
    if (!requirements) {
        fatal("Error reading constraint from %s", path);
    }
    return requirements;
}

static bool validate_constraint(NSDictionary *requirements, enum constraint_kind kind, bool enforce) {
    void *amfi = dlopen("/System/Library/PrivateFrameworks/AppleMobileFileIntegrity.framework/AppleMobileFileIntegrity",
                        RTLD_LAZY | RTLD_LOCAL);
    bool (*validate)(NSDictionary *, int, NSError **) =
        amfi ? dlsym(amfi, "LWCRTypeVerificationNSDictionary_RequirementsOnly") : nullptr;
    const char *severity = enforce ? "error" : "warning";
    if (!validate) {
        fprintf(stderr, "%s: constraint validation is unavailable\n", severity);
        return !enforce;
    }
    NSError *error = nil;
    if (validate(requirements, kind, &error)) {
        return true;
    }
    fprintf(stderr, "%s: Lightweight Code requirement failed validation for category %s\n\t%s\n", severity,
            kind == LIBRARY_CONSTRAINT ? "Library" : "Launch", error.description.UTF8String);
    return !enforce;
}

static NSData *constraint(const char *path, enum constraint_kind kind, int category, bool enforce) {
    NSDictionary *requirements = path ? read_constraint(path) : nil;
    if (requirements && !validate_constraint(requirements, kind, enforce)) {
        fatal("Failure serializing Lightweight code requirement");
    }
    return blob(CSMAGIC_EMBEDDED_LAUNCH_CONSTRAINT, encode_constraint(requirements, category));
}

static id signing_time(const char *text) {
    if (!strcmp(text, "none")) {
        return NSNull.null;
    }
    NSDate *date = [[[NSISO8601DateFormatter alloc] init] dateFromString:@(text)];
    if (!date) {
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterMediumStyle;
        formatter.lenient = true;
        date = [formatter dateFromString:@(text)];
    }
    if (!date) {
        fatal("%s: invalid date/time", text);
    }
    return date;
}

static double seconds_between(NSDate *date, NSDate *other) {
    return fabs([date timeIntervalSinceDate:other]);
}

static OSStatus sign_code(SecStaticCodeRef code, SecCodeSignerRef signer, const signing_options *options,
                          const char *path, CFErrorRef *errors) {
    CFDictionaryRef result;
    OSStatus status = SecCodeCopySigningInformation(code, 0, &result);
    if (status) {
        if (options->detached) {
            fprintf(stderr, "%s: ignoring invalid embedded signature\n", path);
        } else if (options->force) {
            fprintf(stderr, "%s: replacing invalid existing signature\n", path);
        } else if (options->sign) {
            return status;
        }
    } else {
        NSDictionary *info = CFBridgingRelease(result);
        if (info[KEY(kSecCodeInfoIdentifier)]) {
            if (options->detached) {
                fprintf(stderr, "%s: not disturbing embedded signature\n", path);
            } else if (options->force) {
                fprintf(stderr, "%s: replacing existing signature\n", path);
            } else if (options->sign &&
                       !([info[KEY(kSecCodeInfoFlags)] unsignedIntValue] & kSecCodeSignatureLinkerSigned)) {
                fatal("%s: is already signed", path);
            }
        }
    }
    status = SecCodeSignerAddSignatureWithErrors(signer, code, 0, errors);
    if (status) {
        return status;
    }
    status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &result);
    if (status) {
        return status;
    }
    NSDictionary *info = CFBridgingRelease(result);
    if (options->verbose) {
        fprintf(stderr, "%s: signed %s [%s]\n", path, [info[KEY(kSecCodeInfoFormat)] UTF8String] ?: "",
                [info[KEY(kSecCodeInfoIdentifier)] UTF8String] ?: "");
    }
    static const double tolerance = 180;
    NSDate *timestamp = info[KEY(kSecCodeInfoTimestamp)], *signing_time = info[KEY(kSecCodeInfoTime)];
    if (timestamp && signing_time && seconds_between(timestamp, signing_time) > tolerance) {
        fatal("%s: timestamps differ by %g seconds - check your system clock", path,
              seconds_between(timestamp, signing_time));
    }
    if (timestamp && !signing_time && seconds_between(timestamp, NSDate.date) > tolerance) {
        fprintf(stderr, "%s: WARNING: local time diverges from timestamp by %g seconds - check your system clock\n",
                path, seconds_between(timestamp, NSDate.date));
    }
    return errSecSuccess;
}

static OSStatus edit_code(SecStaticCodeRef code, SecCodeSignerRef signer, const signing_options *options,
                          const char *path, CFErrorRef *errors) {
    OSStatus status = SecCodeSignerAddSignatureWithErrors(signer, code, 0, errors);
    CFDictionaryRef result;
    if (!status) {
        status = SecCodeCopySigningInformation(code, 0, &result);
    }
    if (!status) {
        NSDictionary *info = CFBridgingRelease(result);
        if (options->verbose) {
            fprintf(stderr, "%s: edited signature %s [%s]\n", path, [info[KEY(kSecCodeInfoFormat)] UTF8String] ?: "",
                    [info[KEY(kSecCodeInfoIdentifier)] UTF8String] ?: "");
        }
    }
    return status;
}

static bool architecture(const char *name, cpu_type_t *cpu, cpu_subtype_t *subtype) {
    if (@available(macOS 13, *)) {
        return macho_cpu_type_for_arch_name(name, cpu, subtype);
    }
    const NXArchInfo *arch = NXGetArchInfoFromName(name);
    if (!arch) {
        return false;
    }
    *cpu = arch->cputype;
    *subtype = arch->cpusubtype;
    return true;
}

static int run(int argc, char **argv) {
    enum { NONE, DISPLAY, VERIFY, RESOURCE, SIGN, REMOVE, EDIT, VALIDATE } action = NONE;

    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    SecCSFlags open_flags = 0;
    SecCSFlags verify_flags = kSecCSStrictValidate | kSecCSCheckAllArchitectures;
    SecCSFlags sign_flags = kSecCSSignStrictPreflight | kSecCSSignGenerateEntitlementDER;
    const char *name = nullptr, *keychain = nullptr, *detached = nullptr, *test = nullptr, *list = nullptr;
    const char *resource_rules = nullptr, *sdk_root = getenv("SDKDIR");
    const char *constraints[4] = {};
    int category = 0;
    bool timestamp = false;
    bool keep_going = false, numeric = false, enforce = false;
    signing_options signing = {};
    display_options output = {};
    int option;
    while ((option = getopt_long(argc, argv, "a:dD:efi:o:P:r:R:s:v", options, nullptr)) != -1) {
        switch (option) {
        case 'a':
        case OPTION_EDIT_ARCH: {
            cpu_type_t cpu;
            cpu_subtype_t subtype;
            if (!architecture(optarg, &cpu, &subtype)) {
                fatal("%s: unknown architecture name", optarg);
            }
            if (option == 'a') {
                attributes[KEY(kSecCodeAttributeArchitecture)] = @(cpu);
                attributes[KEY(kSecCodeAttributeSubarchitecture)] = @(subtype);
                verify_flags &= ~kSecCSCheckAllArchitectures;
            } else {
                parameters[KEY(kSecCodeSignerEditCpuType)] = @(cpu);
                parameters[KEY(kSecCodeSignerEditCpuSubtype)] = @(subtype);
            }
            break;
        }
        case 'd':
            action = DISPLAY;
            break;
        case 'D':
            detached = optarg;
            break;
        case 'e':
            action = EDIT;
            break;
        case 'f':
            signing.force = true;
            break;
        case 'i':
            parameters[KEY(kSecCodeSignerIdentifier)] = @(optarg);
            break;
        case 'o':
            parameters[KEY(kSecCodeSignerFlags)] = @(parse_flags(optarg));
            break;
        case 'P': {
            long size = atol(optarg);
            if (size < 0 || (size & (size - 1))) {
                fatal("page size must be a power of two");
            }
            parameters[KEY(kSecCodeSignerPageSize)] = @(size);
            break;
        }
        case 'r':
            output.requirements = optarg;
            break;
        case 'R':
            test = optarg;
            break;
        case 's':
            action = SIGN;
            name = optarg;
            break;
        case 'v':
            output.verbose = optarg ? atoi(optarg) : output.verbose + 1;
            break;
        case OPTION_REMOVE_SIGNATURE:
            action = REMOVE;
            break;
        case OPTION_VERIFY_RESOURCE:
            action = RESOURCE;
            break;
        case OPTION_VALIDATE_CONSTRAINT:
            action = VALIDATE;
            break;
        case OPTION_CONSTRAINT_CATEGORY:
            category = atoi(optarg);
            break;
        case OPTION_LAUNCH_CONSTRAINT_SELF:
        case OPTION_LAUNCH_CONSTRAINT_PARENT:
        case OPTION_LAUNCH_CONSTRAINT_RESPONSIBLE:
        case OPTION_LIBRARY_CONSTRAINT:
            constraints[option - OPTION_LAUNCH_CONSTRAINT_SELF] = optarg;
            break;
        case OPTION_ENFORCE_CONSTRAINT_VALIDITY:
            enforce = true;
            break;
        case OPTION_ALL_ARCHITECTURES:
            verify_flags |= kSecCSCheckAllArchitectures;
            break;
        case OPTION_BUNDLE_VERSION:
            attributes[KEY(kSecCodeAttributeBundleVersion)] = @(optarg);
            break;
        case OPTION_CHECK_EXPIRATION:
            verify_flags |= kSecCSConsiderExpiration;
            break;
        case OPTION_CHECK_REVOCATION:
            verify_flags |= kSecCSEnforceRevocationChecks;
            break;
        case OPTION_CHECK_NOTARIZATION:
            open_flags |= kSecCSForceOnlineNotarizationCheck;
            break;
        case OPTION_CONTINUE:
            keep_going = true;
            break;
        case OPTION_DEEP:
            sign_flags |= kSecCSSignNestedCode;
            verify_flags |= kSecCSCheckNestedCode;
            break;
        case OPTION_DER:
            output.der = true;
            break;
        case OPTION_XML:
            output.xml = true;
            break;
        case OPTION_DETACHED_DATABASE:
            parameters[KEY(kSecCodeSignerDetached)] = NSNull.null;
            signing.detached = true;
            break;
        case OPTION_DIGEST_ALGORITHM:
            parameters[KEY(kSecCodeSignerDigestAlgorithm)] = digests(@(optarg));
            break;
        case OPTION_DRYRUN:
            parameters[KEY(kSecCodeSignerDryRun)] = @YES;
            break;
        case OPTION_DUMP_CMS:
            output.cms = optarg;
            break;
        case OPTION_CODEDIRECTORY:
            output.directory = optarg;
            break;
        case OPTION_EDIT_CMS:
            parameters[KEY(kSecCodeSignerEditCMS)] = read_data(optarg);
            break;
        case OPTION_ENTITLEMENTS:
            output.entitlements = optarg;
            break;
        case OPTION_EXTRACT_CERTIFICATES:
            output.certificates = optarg ?: "codesign";
            break;
        case OPTION_DESIGNATED_LWCR:
            output.lightweight = true;
            break;
        case OPTION_FEATURES: {
            NSArray *features =
                @[ @"hash-identities", @"identity-preferences", @"deep-verify", @"numeric-errors", @"deep-signing" ];
            if (optarg) {
                if (![features containsObject:@(optarg)]) {
                    fatal("%s: not supported in this version", optarg);
                }
                return 0;
            }
            puts([features componentsJoinedByString:@"\n"].UTF8String);
            return 0;
        }
        case OPTION_FILE_LIST:
            list = optarg;
            break;
        case OPTION_FORCE_LIBRARY_ENTITLEMENTS:
            parameters[KEY(kSecCodeSignerForceLibraryEntitlements)] = @YES;
            break;
        case OPTION_GENERATE_PRE_ENCRYPT_HASHES:
            sign_flags |= kSecCSSignGeneratePEH;
            break;
        case OPTION_GENERATE_ENTITLEMENT_DER:
            sign_flags |= kSecCSSignGenerateEntitlementDER;
            break;
        case OPTION_IGNORE_RESOURCES:
            verify_flags |= kSecCSDoNotValidateResources;
            break;
        case OPTION_KEYCHAIN:
            keychain = optarg;
            break;
        case OPTION_LEGACY_SIGNING:
            sign_flags |= kSecCSSignV1;
            break;
        case OPTION_NO_LEGACY_SIGNING:
            sign_flags |= kSecCSSignNoV1;
            break;
        case OPTION_NO_MACHO:
            break;
        case OPTION_NO_STRICT:
            sign_flags &= ~kSecCSSignStrictPreflight;
            verify_flags &= ~(kSecCSStrictValidate | kSecCSRestrictSymlinks | kSecCSRestrictSidebandData);
            break;
        case OPTION_STRICT:
            sign_flags |= kSecCSSignStrictPreflight;
            verify_flags |= kSecCSStrictValidate;
            if (!optarg || !strcmp(optarg, "all")) {
                verify_flags |= kSecCSRestrictSymlinks | kSecCSRestrictSidebandData;
            } else if (!strcmp(optarg, "symlinks")) {
                verify_flags |= kSecCSRestrictSymlinks;
            } else if (!strcmp(optarg, "sideband")) {
                verify_flags |= kSecCSRestrictSidebandData;
            } else {
                fatal("invalid strict option - %s", optarg);
            }
            break;
        case OPTION_NO_TSA_CERTS:
            parameters[KEY(kSecCodeSignerTimestampOmitCertificates)] = @YES;
            break;
        case OPTION_NUMERIC_ERRORS:
            numeric = true;
            break;
        case OPTION_OMIT_ADHOC_FLAG:
            parameters[KEY(kSecCodeSignerOmitAdhocFlag)] = @YES;
            break;
        case OPTION_PLATFORM_IDENTIFIER:
            parameters[KEY(kSecCodeSignerPlatformIdentifier)] = @(atoi(optarg));
            break;
        case OPTION_PREFIX:
            parameters[KEY(kSecCodeSignerIdentifierPrefix)] = @(optarg);
            break;
        case OPTION_PRESERVE_AFSC:
            parameters[KEY(kSecCodeSignerPreserveAFSC)] = (!optarg || strcmp(optarg, "no")) ? @YES : @NO;
            break;
        case OPTION_PRESERVE_METADATA:
            parameters[KEY(kSecCodeSignerPreserveMetadata)] = preserve_metadata(optarg);
            break;
        case OPTION_RESOURCE_RULES:
            fputs("warning: --resource-rules has been deprecated in Mac OS X >= 10.10!\n", stderr);
            resource_rules = optarg;
            break;
        case OPTION_SDKROOT:
            sdk_root = optarg;
            break;
        case OPTION_SEAL_ROOT:
            sign_flags |= kSecCSSignBundleRoot;
            break;
        case OPTION_SIGNATURE_SIZE:
            parameters[@"cmssize"] = @(atol(optarg));
            break;
        case OPTION_SIGNING_TIME:
            parameters[KEY(kSecCodeSignerSigningTime)] = signing_time(optarg);
            break;
        case OPTION_SKIP_ROOT_EXCEPTION:
            verify_flags |= kSecCSSkipRootVolumeExceptions;
            break;
        case OPTION_SKIP_VALIDATION:
            output.skip_validation = true;
            break;
        case OPTION_TEAM_IDENTIFIER:
            if (!*optarg || strlen(optarg) > 100 ||
                strspn(optarg, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789") != strlen(optarg)) {
                fatal("TeamIdentifier must be at least 1 and no more than 100 alphanumeric characters");
            }
            parameters[KEY(kSecCodeSignerTeamIdentifier)] = @(optarg);
            break;
        case OPTION_TIMESTAMP:
            timestamp = !optarg || strcmp(optarg, "none");
            parameters[KEY(kSecCodeSignerRequireTimestamp)] = @(timestamp);
            if (optarg && timestamp) {
                NSURL *server = [NSURL URLWithString:@(optarg)];
                if ([server.scheme caseInsensitiveCompare:@"http"] != NSOrderedSame) {
                    fatal("Only HTTP timestamp URLs are supported");
                }
                parameters[KEY(kSecCodeSignerTimestampServer)] = server;
            }
            break;
        case OPTION_VALIDATE_PRE_ENCRYPT_HASHES:
            verify_flags |= kSecCSValidatePEH;
            break;
        case OPTION_RUNTIME_VERSION:
            parameters[KEY(kSecCodeSignerRuntimeVersion)] = @(optarg);
            break;
        case OPTION_STRIP_DISALLOWED_XATTRS:
            sign_flags |= kSecCSStripDisallowedXattrs;
            break;
        case OPTION_SINGLE_THREADED_SIGNING:
            sign_flags |= kSecCSSingleThreadedSigning;
            break;
        case OPTION_USE_SOFTWARE_SIGNING_CERT:
            verify_flags |= kSecCSUseSoftwareSigningCert;
            break;
        default:
            usage();
        }
    }
    argc -= optind;
    argv += optind;
    if (action == NONE && output.verbose) {
        action = VERIFY;
    }
    if (action == NONE || !argc) {
        usage();
    }
    if (action == VALIDATE) {
        for (int i = 0; i < argc; i++) {
            if (!validate_constraint(read_constraint(argv[i]), LAUNCH_CONSTRAINT, true)) {
                fputs("Constraint validation failed\n", stderr);
            } else if (output.verbose) {
                fputs("Constraint validated successfully\n", stderr);
            }
        }
        return 0;
    }
    SecCodeSignerRef signer = nullptr;
    NSData *detached_signature = nil;
    if (action == SIGN) {
        signing.sign = true;
        if (timestamp && [parameters[KEY(kSecCodeSignerSigningTime)] isKindOfClass:NSDate.class]) {
            fatal("explicit signing time not allowed with timestamp service");
        }
        parameters[KEY(kSecCodeSignerIdentity)] = find_identity(name, keychain);
        if (resource_rules) {
            NSDictionary *rules = [NSDictionary dictionaryWithContentsOfURL:file_url(resource_rules)];
            if (!rules) {
                fatal("%s: cannot read resources", resource_rules);
            }
            parameters[KEY(kSecCodeSignerResourceRules)] = rules;
        }
        if (sdk_root) {
            struct stat status;
            if (stat(sdk_root, &status)) {
                fatal("%s: %s", sdk_root, strerror(errno));
            }
            parameters[KEY(kSecCodeSignerSDKRoot)] = file_url(sdk_root);
        }
        if (!signing.force) {
            sign_flags |= kSecCSSignPreserveSignature;
        }
        if (output.entitlements) {
            parameters[KEY(kSecCodeSignerEntitlements)] = entitlement_blob(output.entitlements);
        }
        if (output.requirements) {
            parameters[KEY(kSecCodeSignerRequirements)] = requirement(output.requirements, CSMAGIC_REQUIREMENTS);
        }
        if (detached) {
            parameters[KEY(kSecCodeSignerDetached)] = file_url(detached);
            signing.detached = true;
        }
        CFStringRef keys[] = {kSecCodeSignerLaunchConstraintSelf, kSecCodeSignerLaunchConstraintParent,
                              kSecCodeSignerLaunchConstraintResponsible};
        for (int i = 0; i < 3; i++) {
            if (constraints[i] || (!i && category)) {
                parameters[KEY(keys[i])] = constraint(constraints[i], LAUNCH_CONSTRAINT, i ? 0 : category, enforce);
            }
        }
        if (constraints[3]) {
            parameters[KEY(kSecCodeSignerLibraryConstraint)] =
                constraint(constraints[3], LIBRARY_CONSTRAINT, 0, enforce);
        }
    } else if (detached) {
        detached_signature = read_data(detached);
    }
    if (action == SIGN || action == REMOVE || action == EDIT) {
        if (action != SIGN) {
            sign_flags = action == REMOVE ? kSecCSRemoveSignature : kSecCSEditSignature;
        }
        OSStatus status = SecCodeSignerCreate((__bridge CFDictionaryRef)parameters, sign_flags, &signer);
        if (status) {
            report("error", status, nil, numeric, true);
            return 1;
        }
    }

    SecRequirementRef requested = nullptr;
    if (test) {
        id value = requirement(test, CSMAGIC_REQUIREMENT);
        CFErrorRef error = nullptr;
        OSStatus status =
            [value isKindOfClass:NSData.class]
                ? SecRequirementCreateWithData((__bridge CFDataRef)value, 0, &requested)
                : SecRequirementCreateWithStringAndErrors((__bridge CFStringRef)value, 0, &error, &requested);
        if (status) {
            report("error", status, CFBridgingRelease(error), numeric, true);
            return 1;
        }
    }

    int verbose = action == VERIFY ? output.verbose - 1 : output.verbose;
    signing.verbose = verbose;
    verify_options verification = {verify_flags, requested, verbose, numeric};
    int result = 0;
    bool stop = false;
    for (int i = 0; i < argc && !stop; i++) {
        @autoreleasepool {
            const char *path = argv[i];
            SecStaticCodeRef code = nullptr;
            CFErrorRef error = nullptr;
            OSStatus status =
                access(path, F_OK)
                    ? errno
                    : SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)file_url(path), open_flags,
                                                               (__bridge CFDictionaryRef)attributes, &code);
            if (!status && detached_signature) {
                status = SecCodeSetDetachedSignature(code, (__bridge CFDataRef)detached_signature, 0);
            }
            if (!status) {
                switch (action) {
                case SIGN:
                case REMOVE:
                    status = sign_code(code, signer, &signing, path, &error);
                    break;
                case EDIT:
                    status = edit_code(code, signer, &signing, path, &error);
                    break;
                case DISPLAY:
                    status = display(code, &output);
                    break;
                case VERIFY: {
                    bool satisfied = true;
                    status = verify_code(code, path, &verification, &satisfied, &error);
                    if (!satisfied && !result) {
                        result = 3;
                    }
                    break;
                }
                case RESOURCE:
                    if (i + 1 == argc) {
                        fatal("Verifying a resource requires two paths, but only one found.");
                    }
                    i++;
                    status = SecStaticCodeValidateResourceWithErrors(code, (__bridge CFURLRef)file_url(argv[i]),
                                                                     verify_flags, &error);
                    if (!status && verbose) {
                        fprintf(stderr, "%s: valid\n", argv[i]);
                    }
                    break;
                default:
                    usage();
                }
            }
            if (!status && list) {
                status = file_list(code, list);
            }
            if (code) {
                CFRelease(code);
            }
            if (status) {
                report(path, status, CFBridgingRelease(error), numeric, verbose > 0);
                result = 1;
                stop = !keep_going;
            }
        }
    }
    if (requested) {
        CFRelease(requested);
    }
    if (signer) {
        CFRelease(signer);
    }
    return result;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        return run(argc, argv);
    }
}
