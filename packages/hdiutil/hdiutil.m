#import "disk.h"
#import "storage.h"
#include <CommonCrypto/CommonDigest.h>
#include <archive.h>
#include <archive_entry.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

@interface Arguments : NSObject
@property(copy) NSString *verb;
@property(strong) NSMutableDictionary<NSString *, NSString *> *options;
@property(strong) NSMutableArray<NSString *> *files;
@property(strong) NSMutableDictionary<NSString *, NSString *> *keys;
@end

@implementation Arguments
@end

typedef struct {
    const char *name;
    const char *summary;
    const char *usage;
    // The options, those with an argument end with ":".
    const char *options;
    int (*run)(Arguments *arguments);
} verb;

static const char common_options[] = "encryption: stdinpass agentpass recover: certificate: pubkey: imagekey: srcimagekey: "
                                     "tgtimagekey: shadow: insecurehttp cacert: plist puppetstrings verbose debug quiet";

static const verb *current;

static bool has(Arguments *arguments, NSString *option) { return arguments.options[option] != nil; }

static int usage(NSString *problem) {
    fprintf(stderr, "hdiutil: %s: %s\nUsage:\thdiutil %s %s\n\thdiutil %s -help\n", current->name, problem.UTF8String,
            current->name, current->usage, current->name);
    return 1;
}

static NSError *root_cause(NSError *error) {
    while (![error.domain isEqual:NSPOSIXErrorDomain] && error.userInfo[NSUnderlyingErrorKey]) {
        error = error.userInfo[NSUnderlyingErrorKey];
    }
    return error;
}

static NSString *error_text(NSError *error) {
    error = root_cause(error);
    return [error.domain isEqual:NSPOSIXErrorDomain] ? @(strerror((int)error.code)) : error.localizedDescription;
}

static int failed(NSError *error) {
    fprintf(stderr, "hdiutil: %s failed - %s\n", current->name, error_text(error).UTF8String);
    return 1;
}

static int failed_code(int code) { return failed([NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil]); }

static void print_plist(id value) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:value
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:NULL];
    fwrite(data.bytes, 1, data.length, stdout);
}

static NSString *absolute(NSString *path) {
    if (!path.isAbsolutePath) {
        path = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path];
    }
    return path.stringByStandardizingPath;
}

// The path by which storaged knows an image.
static NSString *resolved(NSString *path) {
    char buffer[PATH_MAX];
    return realpath(path.fileSystemRepresentation, buffer) ? @(buffer) : absolute(path);
}

static NSString *crc_text(uint32_t crc) { return [NSString stringWithFormat:@"$%08X", crc]; }

// The options that ask for what the system has no part for.
static bool unsupported(Arguments *arguments) {
    for (NSString *option in @[ @"encryption", @"certificate", @"pubkey", @"shadow", @"recover" ]) {
        if (has(arguments, option)) {
            return true;
        }
    }
    return false;
}

static DiskImage *open_image(NSString *path, NSError **error) { return [DiskImage open:absolute(path) error:error]; }

static bool parse_size(NSString *text, uint64_t *sectors) {
    char *end;
    errno = 0;
    const char *start = text.UTF8String;
    double number = strtod(start, &end);
    if (end == start || errno || number < 0 || (*end && end[1])) {
        return false;
    }
    double unit = 1;
    switch (tolower(*end)) {
    case '\0':
        break;
    case 'b':
        unit = 512;
        break;
    case 'k':
        unit = 0x1p10;
        break;
    case 'm':
        unit = 0x1p20;
        break;
    case 'g':
        unit = 0x1p30;
        break;
    case 't':
        unit = 0x1p40;
        break;
    case 'p':
        unit = 0x1p50;
        break;
    case 'e':
        unit = 0x1p60;
        break;
    default:
        return false;
    }
    if (number * unit >= 0x1p63) {
        return false;
    }
    *sectors = (uint64_t)(number * unit) / SECTOR_SIZE;
    return true;
}

// Reads -size, -sectors or -megabytes. Returns whether they are valid.
static bool size_option(Arguments *arguments, uint64_t *sectors) {
    *sectors = 0;
    for (NSString *option in @[ @"size", @"sectors", @"megabytes" ]) {
        NSString *text = arguments.options[option];
        if (!text) {
            continue;
        }
        NSString *suffix = [option isEqual:@"sectors"] ? @"b" : [option isEqual:@"megabytes"] ? @"m" : @"";
        if (!parse_size([text stringByAppendingString:suffix], sectors)) {
            usage([NSString stringWithFormat:@"unable to read -%@ parameter in \"%@\"", option, text]);
            return false;
        }
    }
    return true;
}

static NSString *with_extension(NSString *path, NSString *format) {
    NSString *extension = @{
        @"UDSP" : @"sparseimage",
        @"UDSB" : @"sparsebundle",
        @"UDTO" : @"cdr",
    }[format] ?: @"dmg";
    NSArray *known = [extension isEqual:@"dmg"] ? @[ @"dmg", @"img", @"smi" ] : @[ extension ];
    return [known containsObject:path.pathExtension.lowercaseString] ? path
                                                                     : [path stringByAppendingPathExtension:extension];
}

static NSString *format_named(NSString *name) {
    name = name.uppercaseString;
    NSString *alias = @{@"SPARSE" : @"UDSP", @"SPARSEBUNDLE" : @"UDSB", @"UDIF" : @"UDRW"}[name];
    return alias ?: format_description(name) ? name : nil;
}

static bool image_keys(Arguments *arguments, write_options *options) {
    for (NSString *key in arguments.keys) {
        NSString *value = arguments.keys[key];
        if ([key isEqual:@"zlib-level"]) {
            char *end = NULL;
            long level = strtol(value.UTF8String, &end, 10);
            if (!end || *end || level < 1 || level > 9) {
                return false;
            }
            options->level = (int)level;
        } else if ([key isEqual:@"sparse-band-size"]) {
            char *end = NULL;
            long long sectors = strtoll(value.UTF8String, &end, 10);
            if (!end || *end || sectors <= 0 || (uint64_t)sectors > UINT32_MAX) {
                return false;
            }
            options->band_size = (uint64_t)sectors * SECTOR_SIZE;
        } else if (![@[ @"diskimage-class", @"bzip2-level", @"lzfse-level" ] containsObject:key]) {
            return false;
        }
    }
    return true;
}

#pragma mark attach

static NSDictionary *find_image(NSString *name, bool mount, NSError **error) {
    NSString *path = resolved(name);
    if ([name hasPrefix:@"/dev/"]) {
        name = [name substringFromIndex:5];
    }
    if ([name hasPrefix:@"rdisk"]) {
        name = [name substringFromIndex:1];
    }
    // The volume is the disk itself, so that disk1s1 is a name of disk1.
    NSRange slice = [name rangeOfString:@"^disk[0-9]+(?=s[0-9]+$)" options:NSRegularExpressionSearch];
    if (slice.length) {
        name = [name substringWithRange:slice];
    }
    NSArray *images = storage_request(@{@"operation" : @"images"}, nil, error);
    for (NSDictionary *image in images) {
        if ((!mount && [[NSString stringWithFormat:@"disk%@", image[@"device"]] isEqual:name]) ||
            [image[@"mount"] isEqual:path]) {
            return image;
        }
    }
    return images ? fail(error, ENOENT) : nil;
}

static FileSystem *mountable(DiskSource *image, Region **found, NSError **error) {
    PartitionMap *map = [[PartitionMap alloc] initWithSource:image error:error];
    for (Region *region in map.regions) {
        if (region.kind != REGION_PARTITION) {
            continue;
        }
        FileSystem *system = [FileSystem probe:[[SliceSource alloc] initWithSource:image
                                                                             start:region.start
                                                                           sectors:region.sectors]];
        if ([system.type isEqual:@"hfs"] || [system.type isEqual:@"apfs"]) {
            *found = region;
            return system;
        }
    }
    return map ? image_failure(error, IMAGE_NO_FILE_SYSTEM) : nil;
}

static void checksum_line(NSString *name, NSString *result) {
    NSString *line = [name stringByAppendingString:@": "];
    printf("%36s%s\n", [line substringFromIndex:line.length > 36 ? line.length - 36 : 0].UTF8String, result.UTF8String);
}

static bool verify_image(DiskImage *image, bool quiet, bool *valid, uint32_t *calculated, uint32_t *expected,
                         NSError **error) {
    verify_options options = {};
    if (!quiet) {
        options.started = ^(NSString *name) {
            printf("Checksumming %s…\n", name.UTF8String);
        };
        options.checked = ^(NSString *name, bool matches, uint32_t crc) {
            checksum_line(name, [NSString stringWithFormat:@"%s   CRC32 %@", matches ? "verified" : "invalid",
                                                           crc_text(crc)]);
        };
    }
    if (!image_verify(image, options, calculated, expected, error)) {
        return false;
    }
    *valid = *calculated == *expected;
    if (!quiet) {
        printf("%s   CRC32 %s\n", *valid ? "verified" : "calculated", crc_text(*calculated).UTF8String);
        if (!*valid) {
            printf("expected   CRC32 %s\n", crc_text(*expected).UTF8String);
        }
    }
    return true;
}

// Shows the license of an image and asks to agree to it.
static bool accept_license(DiskImage *image) {
    if (!image.resources[@"LPic"]) {
        return true;
    }
    NSString *text = nil;
    for (NSString *type in @[ @"TEXT", @"utf8", @"RTF " ]) {
        NSData *data = image.resources[type].firstObject[@"Data"];
        if (!data || text) {
            continue;
        }
        text = [[NSString alloc] initWithData:data
                                     encoding:[type isEqual:@"utf8"] ? NSUTF8StringEncoding : NSMacOSRomanStringEncoding];
    }
    if (text) {
        text = [text stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
        printf("%s\n", text.UTF8String);
    }
    printf("Agree Y/N? ");
    fflush(stdout);
    char answer[64];
    return fgets(answer, sizeof(answer), stdin) && toupper(*answer) == 'Y';
}

static NSString *mount_directory(Arguments *arguments, FileSystem *system, bool *created, NSError **error) {
    NSString *point = arguments.options[@"mountpoint"], *root = arguments.options[@"mountroot"];
    NSString *random = arguments.options[@"mountrandom"];
    if (random) {
        NSString *pattern = [absolute(random) stringByAppendingPathComponent:@"dmg.XXXXXX"];
        char path[PATH_MAX];
        strlcpy(path, pattern.fileSystemRepresentation, sizeof(path));
        if (!mkdtemp(path)) {
            return fail(error, errno);
        }
        *created = true;
        return resolved(@(path));
    }
    if (root) {
        NSString *name = [system.volumeName stringByReplacingOccurrencesOfString:@"/" withString:@":"];
        if (!name.length || [name isEqual:@"."] || [name isEqual:@".."]) {
            name = @"untitled";
        }
        NSString *base = absolute(root);
        for (int i = 0;; ++i) {
            NSString *candidate =
                [base stringByAppendingPathComponent:i ? [NSString stringWithFormat:@"%@ %d", name, i] : name];
            if (!mkdir(candidate.fileSystemRepresentation, 0755)) {
                *created = true;
                return resolved(candidate);
            }
            if (errno != EEXIST) {
                return fail(error, errno);
            }
        }
    }
    point = absolute(point);
    if (!mkdir(point.fileSystemRepresentation, 0755)) {
        *created = true;
    } else if (errno != EEXIST) {
        return fail(error, errno);
    }
    return resolved(point);
}

static NSString *device_node(id device) { return [NSString stringWithFormat:@"/dev/disk%@", device]; }

static int attach_path(Arguments *arguments, NSString *path) {
    bool plist = has(arguments, @"plist");
    NSError *error = nil;
    if (unsupported(arguments) || has(arguments, @"section")) {
        return failed_code(ENOSYS);
    }
    NSString *mount = arguments.options[@"mount"] ?: @"required";
    if (![@[ @"required", @"optional", @"suppressed" ] containsObject:mount]) {
        return usage([NSString stringWithFormat:@"unknown -mount value \"%@\"", mount]);
    }
    if (has(arguments, @"nomount")) {
        mount = @"suppressed";
    }
    DiskImage *image = open_image(path, &error);
    if (!image) {
        return failed(error);
    }
    NSString *source = resolved(path);
    bool wasAttached = false;
    for (NSDictionary *attached in storage_request(@{@"operation" : @"images"}, nil, NULL)) {
        if ([attached[@"source"] isEqual:source]) {
            wasAttached = true;
            if (attached[@"mount"] &&
                (has(arguments, @"mountpoint") || has(arguments, @"mountroot") || has(arguments, @"mountrandom"))) {
                return failed_code(EBUSY);
            }
        }
    }
    if (image.trailer && get32(image.trailer.bytes, 352) && !has(arguments, @"noverify")) {
        bool valid;
        uint32_t calculated, expected;
        if (!verify_image(image, plist, &valid, &calculated, &expected, &error)) {
            return failed(error);
        }
        if (!valid && !has(arguments, @"ignorebadchecksums")) {
            image_failure(&error, IMAGE_CORRUPT);
            return failed(error);
        }
    }
    if (!accept_license(image)) {
        return failed_code(ECANCELED);
    }
    Region *region = nil;
    FileSystem *system = mountable(image, &region, &error);
    if (!system) {
        return failed(error);
    }
    bool readwrite = has(arguments, @"readwrite");
    if (readwrite && !format_writable(image.format)) {
        return failed_code(EROFS);
    }
    NSString *writablePath =
        image.kind == KIND_BUNDLE ? [image.path stringByAppendingPathComponent:@"Info.plist"] : image.path;
    bool canWrite = !access(writablePath.fileSystemRepresentation, W_OK);
    if (readwrite && !canWrite) {
        return failed_code(EACCES);
    }
    bool writable = format_writable(image.format) && !has(arguments, @"readonly") && canWrite;
    id device = storage_request(@{@"operation" : @"attach", @"source" : source, @"writable" : @(writable)}, nil, &error);
    if (!device) {
        return failed(error);
    }
    NSString *mounted = nil;
    if (![mount isEqual:@"suppressed"]) {
        NSDictionary *existing = storage_image([NSString stringWithFormat:@"disk%@", device], nil, NULL);
        mounted = existing[@"mount"];
        if (!mounted) {
            NSMutableDictionary *mounting = [@{
                @"operation" : @"mount",
                @"source" : source,
                @"device" : device,
                @"nobrowse" : @(has(arguments, @"nobrowse")),
            } mutableCopy];
            if (has(arguments, @"readonly")) {
                mounting[@"readonly"] = @YES;
            } else if (readwrite) {
                mounting[@"readonly"] = @NO;
            }
            bool created = false;
            if (has(arguments, @"mountpoint") || has(arguments, @"mountroot") || has(arguments, @"mountrandom")) {
                mounting[@"mount"] = mount_directory(arguments, system, &created, &error);
                mounting[@"remove"] = @(created);
            }
            if (!error) {
                mounted = storage_request(mounting, nil, &error);
            }
            if (!mounted) {
                if (created && mounting[@"mount"]) {
                    rmdir([mounting[@"mount"] fileSystemRepresentation]);
                }
                if ([mount isEqual:@"required"]) {
                    if (!wasAttached) {
                        storage_request(@{@"operation" : @"eject", @"source" : source, @"device" : device}, nil, NULL);
                    }
                    return failed(error);
                }
            }
        }
    }
    NSString *node = device_node(device);
    if (plist) {
        NSMutableDictionary *entity = [@{
            @"content-hint" : region.type,
            @"dev-entry" : node,
            @"potentially-mountable" : @YES,
            @"unmapped-content-hint" : region.typeUUID.UUIDString ?: region.type,
            @"volume-kind" : system.type,
        } mutableCopy];
        entity[@"mount-point"] = mounted;
        print_plist(@{@"system-entities" : @[ entity ]});
    } else {
        printf("%-20s\t%-31.31s\t%s\n", node.UTF8String, region.type.UTF8String, (mounted ?: @"").UTF8String);
    }
    return 0;
}

static int run_attach(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"missing <image>");
    }
    if (arguments.files.count > 1) {
        return usage([NSString stringWithFormat:@"extra image argument \"%@\" - \"%@\" already specified",
                                                arguments.files[1], arguments.files[0]]);
    }
    return attach_path(arguments, arguments.files[0]);
}

static int report_busy(NSDictionary *image, id result, NSError *error) {
    fprintf(stderr, "hdiutil: couldn't unmount \"disk%s\" - %s\n", [image[@"device"] stringValue].UTF8String,
            error_text(error).UTF8String);
    if ([result isKindOfClass:NSDictionary.class] && result[@"busy"]) {
        fprintf(stderr, "hdiutil: in use by process %s\n", [result[@"busy"] stringValue].UTF8String);
    }
    return 1;
}

// Tries for as long as -timeout says while the volume is in use.
static id release_volume(Arguments *arguments, NSDictionary *image, NSString *operation, NSError **error) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:arguments.options[@"timeout"].doubleValue];
    for (;;) {
        NSError *failure = nil;
        id result = storage_request(@{
            @"operation" : operation,
            @"source" : image[@"source"],
            @"device" : image[@"device"],
            @"unmount" : @YES,
            @"force" : @(has(arguments, @"force")),
        },
                                    nil, &failure);
        if (!failure || root_cause(failure).code != EBUSY || deadline.timeIntervalSinceNow <= 0) {
            *error = failure;
            return result;
        }
        usleep(200000);
    }
}

static int run_detach(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no device name specified");
    }
    NSError *error = nil;
    NSDictionary *image = find_image(arguments.files[0], false, &error);
    if (!image) {
        return failed(error);
    }
    id result = release_volume(arguments, image, @"eject", &error);
    if (error) {
        return root_cause(error).code == EBUSY ? report_busy(image, result, error) : failed(error);
    }
    printf("\"disk%s\" ejected.\n", [image[@"device"] stringValue].UTF8String);
    return 0;
}

static int run_unmount(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no file specified");
    }
    NSString *name = arguments.files[0];
    NSError *error = nil;
    NSDictionary *image = find_image(name, false, &error);
    id result = nil;
    if (image && !image[@"mount"]) {
        fail(&error, EINVAL);
    } else if (image) {
        result = release_volume(arguments, image, @"unmount", &error);
    }
    if (error) {
        if (root_cause(error).code == EBUSY) {
            return report_busy(image, result, error);
        }
        fprintf(stderr, "hdiutil: unmount: \"%s\" failed to unmount due to error %ld.\n", name.UTF8String,
                (long)root_cause(error).code);
        return failed(error);
    }
    printf("\"%s\" unmounted successfully.\n", name.UTF8String);
    return 0;
}

static int run_mountvol(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no device name specified");
    }
    NSError *error = nil;
    NSDictionary *image = find_image(arguments.files[0], false, &error);
    if (!image) {
        return failed(error);
    }
    NSString *mounted = image[@"mount"] ?: storage_request(@{
        @"operation" : @"mount",
        @"source" : image[@"source"],
        @"device" : image[@"device"],
    },
                                                           nil, &error);
    if (!mounted) {
        return failed(error);
    }
    NSString *node = device_node(image[@"device"]);
    if (has(arguments, @"plist")) {
        print_plist(@{@"dev-entry" : node, @"mount-point" : mounted});
    } else {
        printf("%-20s\t%-31.31s\t%s\n", node.UTF8String, [image[@"content"] ?: @"" UTF8String], mounted.UTF8String);
    }
    return 0;
}

#pragma mark info

static NSString *framework_version(void) {
    NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/DiskImages2.framework"];
    return bundle.infoDictionary[@"CFBundleVersion"] ?: @"0";
}

static int run_info(Arguments *arguments) {
    if (arguments.files.count) {
        return usage([NSString stringWithFormat:@"unknown parameter \"%@\"", arguments.files[0]]);
    }
    NSString *version = framework_version();
    NSError *error = nil;
    NSArray<NSDictionary *> *images = storage_request(@{@"operation" : @"images"}, nil, &error);
    if (!images) {
        return failed(error);
    }
    bool plist = has(arguments, @"plist"), brief = has(arguments, @"s");
    NSMutableArray *list = [NSMutableArray array];
    if (!plist) {
        printf("framework       : %s\ndriver          : %s\n", version.UTF8String, version.UTF8String);
        if (brief) {
            return 0;
        }
        printf("images          : %lu\n", (unsigned long)images.count);
    }
    for (NSDictionary *entry in images) {
        DiskImage *image = [DiskImage open:entry[@"source"] error:NULL];
        Region *region = nil;
        if (image) {
            mountable(image, &region, NULL);
        }
        NSString *type = format_description(image.format) ?: @"read-only disk image";
        NSString *hint = region.typeUUID.UUIDString ?: region.type ?: entry[@"content"] ?: @"";
        uint64_t blockcount = image ? image.sectors : [entry[@"size"] unsignedLongLongValue] / SECTOR_SIZE;
        bool writable = [entry[@"writable"] boolValue];
        struct stat info = {};
        stat([entry[@"source"] fileSystemRepresentation], &info);
        if (plist) {
            NSMutableDictionary *entity = [@{@"content-hint" : hint, @"dev-entry" : device_node(entry[@"device"])} mutableCopy];
            entity[@"mount-point"] = entry[@"mount"];
            [list addObject:@{
                @"autodiskmount" : @YES,
                @"blockcount" : @(blockcount),
                @"blocksize" : @SECTOR_SIZE,
                @"diskimages2" : @YES,
                @"hdid-pid" : entry[@"pid"] ?: @0,
                @"image-encrypted" : @NO,
                @"image-path" : entry[@"source"],
                @"image-type" : type,
                @"owner-uid" : entry[@"owner"] ?: @0,
                @"removable" : @YES,
                @"system-entities" : @[ entity ],
                @"writeable" : writable ? @YES : @NO,
            }];
            continue;
        }
        char mode[12];
        strmode(info.st_mode, mode);
        struct passwd *user = getpwuid([entry[@"owner"] unsignedIntValue]);
        puts("================================================");
        printf("image-path      : %s\nimage-alias     : %s\nshadow-path     : <none>\nicon-path       : <none>\n",
               [entry[@"source"] UTF8String], [entry[@"source"] UTF8String]);
        printf("image-type      : %s\nsystem-image    : false\nblockcount      : %llu\nblocksize       : %d\n",
               type.UTF8String, blockcount, SECTOR_SIZE);
        printf("writeable       : %s\nautodiskmount   : TRUE\nremovable       : TRUE\nimage-encrypted : false\n",
               writable ? "TRUE" : "false");
        printf("mounting user   : %s\nmounting mode   : %s\nprocess ID      : %d\nframework name  : DiskImages2\n",
               user ? user->pw_name : "<unknown>", mode, [entry[@"pid"] intValue]);
        printf("%s\t%s\t%s\n", device_node(entry[@"device"]).UTF8String, hint.UTF8String,
               [entry[@"mount"] ?: @"" UTF8String]);
    }
    if (plist) {
        print_plist(@{@"framework" : version, @"images" : list, @"revision" : version, @"vendor" : @"Apple"});
    }
    return 0;
}

static NSString *file_checksum(DiskImage *image) {
    const void *trailer = image.trailer.bytes;
    return trailer && get32(trailer, 352) == 2 ? crc_text(get32(trailer, 360)) : @"";
}

static uint64_t empty_sectors(DiskSource *source) {
    uint64_t result = 0;
    for (uint64_t sector = 0; sector < source.sectors;) {
        bool empty;
        uint64_t count = [source runAt:sector empty:&empty];
        result += empty ? count : 0;
        sector += count;
    }
    return result;
}

static NSDictionary *partition_information(DiskImage *image, NSError **error) {
    PartitionMap *map = [[PartitionMap alloc] initWithSource:image error:error];
    if (!map) {
        return nil;
    }
    NSMutableArray *list = [NSMutableArray array];
    for (Region *region in map.regions) {
        NSMutableDictionary *entry = [@{
            @"partition-hint" : region.type,
            @"partition-length" : @(region.sectors),
            @"partition-name" : region.name,
            @"partition-start" : @(region.start),
        } mutableCopy];
        if (region.kind != REGION_PARTITION) {
            entry[@"partition-synthesized"] = @YES;
        } else {
            entry[@"partition-number"] = region.number ? @(region.number) : nil;
            entry[@"partition-UUID"] = region.UUID.UUIDString;
            entry[@"partition-hint-UUID"] = region.typeUUID.UUIDString;
            FileSystem *system = [FileSystem probe:[[SliceSource alloc] initWithSource:image
                                                                                 start:region.start
                                                                               sectors:region.sectors]];
            if (system) {
                entry[@"partition-filesystems"] = @{system.name : system.volumeName ?: @""};
            }
        }
        [list addObject:entry];
    }
    return @{
        @"block-size" : @SECTOR_SIZE,
        @"burnable" : @NO,
        @"partition-scheme" : map.scheme,
        @"partitions" : list,
    };
}

static void print_value(NSString *key, id value, int depth) {
    for (int i = 0; i < depth; ++i) {
        putchar('\t');
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        printf("%s:\n", key.UTF8String);
        for (NSString *name in [[value allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            print_value(name, value[name], depth + 1);
        }
    } else if ([value isKindOfClass:NSArray.class]) {
        printf("%s:\n", key.UTF8String);
        [value enumerateObjectsUsingBlock:^(id item, NSUInteger index, BOOL *stop) {
            (void)stop;
            print_value([NSString stringWithFormat:@"%lu", (unsigned long)index], item, depth + 1);
        }];
    } else if (value == (__bridge id)kCFBooleanTrue || value == (__bridge id)kCFBooleanFalse) {
        printf("%s: %s\n", key.UTF8String, [value boolValue] ? "true" : "false");
    } else {
        printf("%s: %s\n", key.UTF8String, [value description].UTF8String);
    }
}

static int run_imageinfo(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSError *error = nil;
    if (unsupported(arguments)) {
        return failed_code(ENOSYS);
    }
    DiskImage *image = open_image(arguments.files[0], &error);
    if (!image) {
        return failed(error);
    }
    NSString *checksum = file_checksum(image);
    if (has(arguments, @"format")) {
        puts(image.format.UTF8String);
        return 0;
    }
    if (has(arguments, @"checksum")) {
        printf("Checksum Type: %s\nChecksum Value: %s\n", checksum.length ? "CRC32" : "none", checksum.UTF8String);
        return 0;
    }
    NSDictionary *partitions = partition_information(image, &error);
    if (!partitions) {
        return failed(error);
    }
    NSString *location = [NSURL fileURLWithPath:image.path].absoluteString, *name = image.path.lastPathComponent;
    NSDictionary *store = @{@"Class Name" : @"CBSDBackingStore", @"Name" : name, @"URL" : location};
    uint64_t total = image.sectors * SECTOR_SIZE, empty = empty_sectors(image) * SECTOR_SIZE;
    bool udif = image.kind == KIND_UDIF;
    NSMutableDictionary *size = [@{
        @"Compressed Bytes" : @(udif ? image.dataLength : total),
        @"Compressed Ratio" : udif && total > empty ? @((double)image.dataLength / (double)(total - empty)) : @1,
        @"Sector Count" : @(image.sectors),
        @"Total Bytes" : @(total),
        @"Total Empty Bytes" : @(udif ? empty : 0),
        @"Total Non-Empty Bytes" : @(udif ? total - empty : total),
    } mutableCopy];
    NSMutableDictionary *information = [@{
        @"Backing Store Information" : store,
        @"Checksum Type" : checksum.length ? @"CRC32" : @"none",
        @"Checksum Value" : checksum,
        @"Class Name" : @[ @"CRawDiskImage", @"CUDIFDiskImage", @"CSparseDiskImage", @"CSparseBundleDiskImage" ][image.kind],
        @"Format" : image.format,
        @"Format Description" : format_description(image.format),
        @"Properties" : @{
            @"Checksummed" : checksum.length > 0 ? @YES : @NO,
            @"Compressed" : udif && ![image.format isEqual:@"UDRO"] ? @YES : @NO,
            @"Encrypted" : @NO,
            @"Kernel Compatible" : @YES,
            @"Partitioned" : ![partitions[@"partition-scheme"] isEqual:@"none"] ? @YES : @NO,
            @"Software License Agreement" : image.resources[@"LPic"] != nil ? @YES : @NO,
        },
        @"Segments" : @[ image.path ],
        @"Size Information" : size,
        @"partitions" : partitions,
    } mutableCopy];
    if (udif) {
        information[@"Backing Store Information"] = @{
            @"Backing Store Information" : store,
            @"Class Name" : @"CUDIFEncoding",
            @"Name" : name,
            @"URL" : location,
        };
        NSMutableDictionary *tables = [NSMutableDictionary dictionary];
        for (NSDictionary *table in image.resources[@"blkx"]) {
            const void *header = [table[@"Data"] bytes];
            NSString *number = [NSString stringWithFormat:@"%@", table[@"ID"]];
            tables[number] = @{
                @"Checksum Type" : @"CRC32",
                @"Checksum Value" : crc_text(get32(header, 72)),
                @"Name" : table[@"Name"] ?: @"",
                @"Partition Number" : @(number.intValue),
            };
        }
        information[@"Partition Information"] = tables;
        information[@"udif-ordered-chunks"] = @NO;
    }
    if (has(arguments, @"plist")) {
        print_plist(information);
        return 0;
    }
    for (NSString *key in [information.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        print_value(key, information[key], 0);
    }
    return 0;
}

static NSDictionary *checksum_plist(uint32_t crc) {
    return @{@"Checksum Type" : @"CRC32", @"Checksum Value" : crc_text(crc)};
}

static int run_verify(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no file specified");
    }
    if (unsupported(arguments)) {
        return failed_code(ENOSYS);
    }
    NSString *path = arguments.files[0];
    bool plist = has(arguments, @"plist"), valid;
    NSError *error = nil;
    DiskImage *image = open_image(path, &error);
    uint32_t calculated, expected;
    if (!image) {
        if ([error.domain isEqual:IMAGE_ERROR_DOMAIN]) {
            fprintf(stderr, "hdiutil: verify: unable to recognize \"%s\" as a disk image. (%s)\n", path.UTF8String,
                    error_text(error).UTF8String);
        }
        return failed(error);
    }
    if (!verify_image(image, plist, &valid, &calculated, &expected, &error)) {
        if ([error.domain isEqual:IMAGE_ERROR_DOMAIN] && error.code == IMAGE_NO_CHECKSUM) {
            fprintf(stderr, "hdiutil: verify: \"%s\" has no checksum.\n", path.UTF8String);
            return 1;
        }
        return failed(error);
    }
    if (plist) {
        print_plist(@{@"calculated" : checksum_plist(calculated), @"expected" : checksum_plist(expected)});
    }
    if (!valid) {
        fprintf(stderr, "hdiutil: verify: checksum of \"%s\" is INVALID\n", path.UTF8String);
        image_failure(&error, IMAGE_CORRUPT);
        return failed(error);
    }
    if (!plist) {
        fprintf(stderr, "hdiutil: verify: checksum of \"%s\" is VALID\n", path.UTF8String);
    }
    return 0;
}

static int run_checksum(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSString *type = arguments.options[@"type"].uppercaseString;
    if (!type) {
        return usage(@"no checksum type specified");
    }
    NSError *error = nil;
    DiskImage *image = open_image(arguments.files[0], &error);
    if (!image) {
        return failed(error);
    }
    NSDictionary<NSString *, NSNumber *> *types =
        @{@"CRC32" : @0, @"UDIF-CRC32" : @1, @"MD5" : @2, @"SHA1" : @3, @"SHA256" : @4, @"SHA384" : @5, @"SHA512" : @6};
    if (!types[type]) {
        return usage([NSString stringWithFormat:@"unknown checksum type \"%@\"", arguments.options[@"type"]]);
    }
    int kind = types[type].intValue;
    NSString *value;
    if (kind == 1) {
        uint32_t calculated, expected;
        if (!image_verify(image, (verify_options){}, &calculated, &expected, &error)) {
            return failed(error);
        }
        value = crc_text(calculated);
    } else {
        union {
            CC_MD5_CTX md5;
            CC_SHA1_CTX sha1;
            CC_SHA256_CTX sha256;
            CC_SHA512_CTX sha512;
        } context;
        uint32_t crc = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        kind == 2 ? CC_MD5_Init(&context.md5) : kind == 3 ? CC_SHA1_Init(&context.sha1)
        : kind == 4 ? CC_SHA256_Init(&context.sha256) : kind == 5 ? CC_SHA384_Init(&context.sha512)
                                                                  : CC_SHA512_Init(&context.sha512);
        NSMutableData *buffer = [NSMutableData dataWithLength:CHUNK_SECTORS * SECTOR_SIZE];
        for (uint64_t sector = 0; sector < image.sectors;) {
            uint64_t count = MIN(image.sectors - sector, CHUNK_SECTORS);
            CC_LONG size = (CC_LONG)(count * SECTOR_SIZE);
            if (![image read:buffer.mutableBytes at:sector count:count error:&error]) {
                return failed(error);
            }
            switch (kind) {
            case 0:
                crc = (uint32_t)crc32(crc, buffer.bytes, size);
                break;
            case 2:
                CC_MD5_Update(&context.md5, buffer.bytes, size);
                break;
            case 3:
                CC_SHA1_Update(&context.sha1, buffer.bytes, size);
                break;
            case 4:
                CC_SHA256_Update(&context.sha256, buffer.bytes, size);
                break;
            case 5:
                CC_SHA384_Update(&context.sha512, buffer.bytes, size);
                break;
            default:
                CC_SHA512_Update(&context.sha512, buffer.bytes, size);
            }
            sector += count;
        }
        unsigned char digest[CC_SHA512_DIGEST_LENGTH];
        static const int lengths[] = {0, 0, CC_MD5_DIGEST_LENGTH, CC_SHA1_DIGEST_LENGTH, CC_SHA256_DIGEST_LENGTH,
                                      CC_SHA384_DIGEST_LENGTH, CC_SHA512_DIGEST_LENGTH};
        kind == 2 ? CC_MD5_Final(digest, &context.md5) : kind == 3 ? CC_SHA1_Final(digest, &context.sha1)
        : kind == 4 ? CC_SHA256_Final(digest, &context.sha256) : kind == 5 ? CC_SHA384_Final(digest, &context.sha512)
                                                                           : CC_SHA512_Final(digest, &context.sha512);
#pragma clang diagnostic pop
        NSMutableString *text = [NSMutableString stringWithString:@"$"];
        for (int i = 0; i < lengths[kind]; ++i) {
            [text appendFormat:@"%02X", digest[i]];
        }
        value = kind ? text : crc_text(crc);
    }
    if (has(arguments, @"plist")) {
        print_plist(@{@"Checksum Type" : type, @"Checksum Value" : value});
    } else {
        printf("calculated %s %s\n", type.UTF8String, value.UTF8String);
    }
    return 0;
}

static int run_isencrypted(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSError *error = nil;
    NSDictionary *information = nil;
    bool encrypted = [DiskImage isEncrypted:absolute(arguments.files[0]) information:&information error:&error];
    if (error) {
        return failed(error);
    }
    if (has(arguments, @"plist")) {
        NSMutableDictionary *result = [information mutableCopy] ?: [NSMutableDictionary dictionary];
        result[@"encrypted"] = @(encrypted);
        print_plist(result);
        return 0;
    }
    printf("encrypted: %s\n", encrypted ? "YES" : "NO");
    for (NSString *key in information) {
        printf("%s: %s\n", key.UTF8String, [information[key] description].UTF8String);
    }
    return 0;
}

#pragma mark create

static NSString *scratch_file(NSError **error) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"hdiutil.XXXXXX"];
    char buffer[PATH_MAX];
    strlcpy(buffer, path.fileSystemRepresentation, sizeof(buffer));
    int fd = mkstemp(buffer);
    if (fd < 0) {
        return fail(error, errno);
    }
    close(fd);
    return @(buffer);
}

static DiskSource *build_disk(FileSystem *system, NSString *folder, NSString *scheme, NSString *type, uint64_t sectors,
                              build_options options, NSString *scratch, NSError **error) {
    partition_geometry geometry = partition_layout(scheme, sectors, 0);
    if (sectors && !geometry.length) {
        return image_failure(error, IMAGE_TOO_SMALL);
    }
    if (!file_system_build(system, folder, scratch, sectors ? geometry.length : 0, options, error)) {
        return nil;
    }
    FileSource *contents = [[FileSource alloc] initWithPath:scratch error:error];
    if (!contents) {
        return nil;
    }
    if (!sectors) {
        geometry = partition_layout(scheme, 0, contents.sectors);
    }
    return partitioned_source(scheme, geometry, type, contents);
}

static int run_create(Arguments *arguments) {
    NSError *error = nil;
    uint64_t sectors;
    if (!arguments.files.count) {
        return usage(@"no files specified");
    }
    if (!size_option(arguments, &sectors)) {
        return 1;
    }
    NSString *folder = arguments.options[@"srcfolder"] ?: arguments.options[@"srcdir"];
    NSString *device = arguments.options[@"srcdevice"], *format = arguments.options[@"format"];
    NSString *type = arguments.options[@"type"];
    bool sized = has(arguments, @"size") || has(arguments, @"sectors") || has(arguments, @"megabytes");
    if (!folder && !device) {
        if (format) {
            return usage(@"-format requires -srcfolder or -srcdevice");
        }
        if (!sized) {
            return usage(@"no size specified");
        }
    }
    if (unsupported(arguments) || has(arguments, @"stretch") || has(arguments, @"library") ||
        has(arguments, @"fsargs") || has(arguments, @"copyuid")) {
        return failed_code(ENOSYS);
    }
    NSString *srcowners = arguments.options[@"srcowners"];
    if (srcowners && ![srcowners isEqual:@"on"] && ![srcowners isEqual:@"off"]) {
        return usage([NSString stringWithFormat:@"unknown -srcowners value \"%@\"", srcowners]);
    }
    write_options writing = {};
    if (!image_keys(arguments, &writing)) {
        return failed_code(EINVAL);
    }
    format = format_named(format ?: type ?: folder || device ? @"UDZO" : @"UDIF");
    if (!format) {
        return failed_code(ENOSYS);
    }
    NSDictionary *layouts = @{
        @"GPTSPUD" : @"GUID",
        @"UNIVERSAL HD" : @"GUID",
        @"SPUD" : @"Apple",
        @"UNIVERSAL CD" : @"Apple",
        @"SPCD" : @"Apple",
        @"MBRSPUD" : @"MBR",
        @"NONE" : @"none",
    };
    NSString *scheme = layouts[(arguments.options[@"layout"] ?: @"GPTSPUD").uppercaseString];
    FileSystem *system = [FileSystem named:arguments.options[@"fs"] ?: folder ? @"APFS" : @"HFS+"];
    if (!scheme || !system || (has(arguments, @"align") && ![arguments.options[@"align"] isEqual:@"8"])) {
        return failed_code(EINVAL);
    }
    if (folder) {
        folder = resolved(folder);
        struct stat info;
        if (stat(folder.fileSystemRepresentation, &info)) {
            return failed_code(errno);
        }
        if (!S_ISDIR(info.st_mode)) {
            return failed_code(ENOTDIR);
        }
    }
    system.volumeName = arguments.options[@"volname"] ?: folder ? folder.lastPathComponent : @"untitled";
    NSMutableArray *created = [NSMutableArray array];
    bool plist = has(arguments, @"plist");
    for (NSString *file in arguments.files) {
        NSString *path = with_extension(absolute(file), format);
        struct stat info;
        if (!has(arguments, @"ov") && !lstat(path.fileSystemRepresentation, &info)) {
            return failed_code(EEXIST);
        }
        NSString *scratch = scratch_file(&error);
        DiskSource *source = nil;
        if (scratch && device) {
            NSDictionary *attached = find_image(device, false, &error);
            source = attached ? [DiskImage open:attached[@"source"] error:&error] : nil;
        } else if (scratch) {
            build_options building = {
                // Files of the user belong to whoever attaches the image, unless they are asked to be kept.
                .owners = ![arguments.options[@"srcowners"] isEqual:@"off"],
                .skip_unreadable = has(arguments, @"skipunreadable"),
            };
            if (has(arguments, @"verbose")) {
                building.copied = ^(NSString *item) {
                    printf("copying \"%s\"\n", item.UTF8String);
                };
            }
            source = build_disk(system, folder, scheme, arguments.options[@"partitionType"] ?: system.contentHint, sectors,
                                building, scratch, &error);
        }
        bool written = source && image_write(source, path, format, writing, &error);
        if (scratch) {
            unlink(scratch.fileSystemRepresentation);
        }
        if (!written) {
            return failed(error);
        }
        [created addObject:path];
        if (!plist) {
            printf("created: %s\n", path.UTF8String);
        }
    }
    if (plist && !has(arguments, @"attach")) {
        print_plist(created);
    }
    if (has(arguments, @"attach")) {
        for (NSString *path in created) {
            int status = attach_path(arguments, path);
            if (status) {
                return status;
            }
        }
    }
    return 0;
}

static uint64_t file_size(NSString *path) {
    struct stat info;
    if (stat(path.fileSystemRepresentation, &info)) {
        return 0;
    }
    if (!S_ISDIR(info.st_mode)) {
        return (uint64_t)info.st_size;
    }
    uint64_t size = 0;
    for (NSString *name in [NSFileManager.defaultManager enumeratorAtPath:path]) {
        if (!stat([path stringByAppendingPathComponent:name].fileSystemRepresentation, &info) && S_ISREG(info.st_mode)) {
            size += (uint64_t)info.st_size;
        }
    }
    return size;
}

static int run_convert(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no input file specified");
    }
    NSString *output = arguments.options[@"o"], *format = arguments.options[@"format"];
    if (!format) {
        return usage(@"no format specified");
    }
    if (!output) {
        return usage(@"no output file specified");
    }
    format = format_named(format);
    if (!format) {
        return usage([NSString stringWithFormat:@"unknown format \"%@\"", arguments.options[@"format"]]);
    }
    if (unsupported(arguments) || has(arguments, @"segmentSize") || has(arguments, @"pmap")) {
        return failed_code(ENOSYS);
    }
    write_options writing = {};
    if (!image_keys(arguments, &writing)) {
        return failed_code(EINVAL);
    }
    bool plist = has(arguments, @"plist");
    NSError *error = nil;
    NSDate *start = NSDate.date;
    DiskImage *image = open_image(arguments.files[0], &error);
    if (!image) {
        return failed(error);
    }
    DiskSource *source = image;
    if (has(arguments, @"align")) {
        uint64_t unit = (uint64_t)MAX(arguments.options[@"align"].longLongValue, 1);
        source = [[SliceSource alloc] initWithSource:image start:0 sectors:(image.sectors + unit - 1) / unit * unit];
    }
    output = with_extension(absolute(output), format);
    if (!plist) {
        puts("Preparing imaging engine…");
    }
    struct stat info;
    if (!has(arguments, @"ov") && !lstat(output.fileSystemRepresentation, &info)) {
        return failed_code(EEXIST);
    }
    // The license of an image is part of its resources.
    writing.resources = image.resources;
    __block uint32_t checksum = 0;
    uint64_t copied = source.sectors - empty_sectors(source);
    bool compressed = ![@[ @"UDRW", @"UDTO", @"UDSP", @"UDSB" ] containsObject:format];
    if (!plist) {
        if (!compressed) {
            for (Region *region in [[PartitionMap alloc] initWithSource:source error:&error].regions) {
                printf("Reading %s…\n", region.title.UTF8String);
            }
        }
        writing.reading = ^(NSString *name) {
            printf("Reading %s…\n", name.UTF8String);
        };
        writing.checked = ^(NSString *name, uint32_t crc) {
            printf("   (CRC32 %s: %s)\n", crc_text(crc).UTF8String, name.UTF8String);
        };
    }
    writing.finished = ^(uint32_t crc) {
        checksum = crc;
        if (!plist) {
            puts("Adding resources…");
        }
    };
    if (!image_write(source, output, format, writing, &error)) {
        return failed(error);
    }
    if (plist) {
        print_plist(@[ output ]);
        return 0;
    }
    double elapsed = -start.timeIntervalSinceNow, original = (double)source.sectors * SECTOR_SIZE;
    uint64_t size = file_size(output);
    printf("Elapsed Time:  %.3fs\n", elapsed);
    if (compressed) {
        printf("File size: %llu bytes, Checksum: CRC32 %s\n", size, crc_text(checksum).UTF8String);
    } else {
        printf("File size: %llu bytes\n", size);
    }
    printf("Sectors processed: %llu, %llu copied\n", source.sectors, copied);
    printf("Speed: %.1fMB/s\n", (double)copied * SECTOR_SIZE / 0x1p20 / MAX(elapsed, 0.001));
    printf("Savings: %.1f%%\n", original ? 100 - 100 * (double)size / original : 0);
    printf("created: %s\n", output.UTF8String);
    return 0;
}

#pragma mark change

// Mounts an image out of sight, to read its files. The image is kept attached until `block` is done.
static bool with_contents(DiskImage *image, NSError **error, bool (^block)(NSString *folder)) {
    NSString *source = resolved(image.path);
    NSArray *attachedImages = storage_request(@{@"operation" : @"images"}, nil, error);
    if (!attachedImages) {
        return false;
    }
    for (NSDictionary *attached in attachedImages) {
        if ([attached[@"source"] isEqual:source]) {
            fail(error, EBUSY);
            return false;
        }
    }
    char point[] = "/private/tmp/hdiutil.XXXXXX";
    if (!mkdtemp(point)) {
        fail(error, errno);
        return false;
    }
    bool result = false;
    id device = storage_request(@{@"operation" : @"attach", @"source" : source}, nil, error);
    if (device) {
        NSString *mounted = storage_request(@{
            @"operation" : @"mount",
            @"source" : source,
            @"device" : device,
            @"mount" : @(point),
            @"nobrowse" : @YES,
        },
                                            nil, error);
        result = mounted && block(mounted);
        NSError *failure = nil;
        storage_request(@{
            @"operation" : @"eject",
            @"source" : source,
            @"device" : device,
            @"unmount" : @YES,
            @"force" : @YES,
        },
                        nil, &failure);
        if (failure && result) {
            *error = failure;
            result = false;
        }
    }
    rmdir(point);
    return result;
}

static int run_resize(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    bool limits = has(arguments, @"limits") || has(arguments, @"alllimits"), minimum = false;
    uint64_t sectors = 0;
    if ([arguments.options[@"size"] isEqual:@"min"]) {
        minimum = true;
    } else if (!size_option(arguments, &sectors)) {
        return 1;
    }
    if (!limits && !minimum && !sectors) {
        return usage(@"no size specified");
    }
    NSError *error = nil;
    if (unsupported(arguments) || has(arguments, @"imageonly") || has(arguments, @"partitiononly") ||
        has(arguments, @"partitionID")) {
        return failed_code(ENOSYS);
    }
    DiskImage *image = open_image(arguments.files[0], &error);
    Region *region = nil;
    FileSystem *system = image ? mountable(image, &region, &error) : nil;
    if (!system) {
        return failed(error);
    }
    if (!limits && !format_writable(image.format)) {
        return failed_code(EROFS);
    }
    NSString *scheme = [[PartitionMap alloc] initWithSource:image error:NULL].scheme;
    __block NSError *failure = nil;
    bool done = with_contents(image, &error, ^bool(NSString *folder) {
        NSString *scratch = scratch_file(&failure);
        if (!scratch) {
            return false;
        }
        build_options building = {};
        // Without a size the file system is made to fit its files.
        DiskSource *source = build_disk(system, folder, scheme, region.type, limits || minimum ? 0 : sectors, building,
                                        scratch, &failure);
        bool result = source != nil;
        if (result && limits) {
            struct statfs space = {};
            statfs(image.path.stringByDeletingLastPathComponent.fileSystemRepresentation, &space);
            uint64_t available = space.f_bavail * space.f_bsize / SECTOR_SIZE;
            struct stat built = {};
            stat(scratch.fileSystemRepresentation, &built);
            uint64_t smallest = MIN((uint64_t)built.st_size / SECTOR_SIZE, region.sectors);
            uint64_t largest = !format_writable(image.format) ? region.sectors
                               : image.kind == KIND_RAW       ? region.sectors + available
                                                              : MAX(region.sectors, UINT32_MAX);
            printf("%llu\t%llu\t%llu\n", smallest, region.sectors, largest);
        } else if (result) {
            write_options writing = {.band_size = image.kind == KIND_BUNDLE ? image.bandSize : 0};
            result = image_write(source, image.path, image.format, writing, &failure);
        }
        unlink(scratch.fileSystemRepresentation);
        return result;
    });
    return done ? 0 : failed(failure ?: error);
}

static NSString *size_text(uint64_t size) {
    double value = (double)size;
    const char *const units[] = {"bytes", "KB", "MB", "GB", "TB"};
    int unit = 0;
    for (; value >= 1024 && unit < 4; ++unit) {
        value /= 1024;
    }
    return [NSString stringWithFormat:@"%.4g %s", round(value * 10) / 10, units[unit]];
}

static int run_compact(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSError *error = nil;
    if (unsupported(arguments)) {
        return failed_code(ENOSYS);
    }
    DiskImage *image = open_image(arguments.files[0], &error);
    if (!image) {
        return failed(error);
    }
    if (image.kind != KIND_SPARSE && image.kind != KIND_BUNDLE) {
        return failed_code(ENOTSUP);
    }
    for (NSDictionary *attached in storage_request(@{@"operation" : @"images"}, nil, NULL)) {
        if ([attached[@"source"] isEqual:resolved(image.path)]) {
            return failed_code(EBUSY);
        }
    }
    uint64_t before = file_size(image.path);
    puts("Starting to compact…\nReclaiming free space…");
    write_options writing = {.band_size = image.kind == KIND_BUNDLE ? image.bandSize : 0};
    if (!image_write(image, image.path, image.format, writing, &error)) {
        return failed(error);
    }
    uint64_t after = file_size(image.path), possible = image.sectors * SECTOR_SIZE;
    puts("Finishing compaction…");
    printf("Reclaimed %s out of %s possible.\n", size_text(before > after ? before - after : 0).UTF8String,
           size_text(possible).UTF8String);
    return 0;
}

static int run_udifderez(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSError *error = nil;
    DiskImage *image = open_image(arguments.files[0], &error);
    if (!image) {
        return failed(error);
    }
    if (!image.resources || has(arguments, @"rez")) {
        return failed_code(ENOSYS);
    }
    print_plist(image.resources);
    return 0;
}

static int run_udifrez(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSError *error = nil;
    // An empty argument stands between the resources and the image in the way that older versions want it.
    NSString *path = arguments.files.lastObject, *input = arguments.options[@"xml"];
    if (!input) {
        return usage(@"no resource file specified");
    }
    DiskImage *image = open_image(path, &error);
    if (!image) {
        return failed(error);
    }
    if (!image.trailer) {
        return failed_code(ENOTSUP);
    }
    NSData *data = [NSData dataWithContentsOfFile:absolute(input) options:0 error:&error];
    NSDictionary *added = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:&error]
                               : nil;
    if (![added isKindOfClass:NSDictionary.class]) {
        return error ? failed(error) : failed_code(EINVAL);
    }
    added = [added[@"resource-fork"] isKindOfClass:NSDictionary.class] ? added[@"resource-fork"] : added;
    NSMutableDictionary *resources = [NSMutableDictionary dictionary];
    if (has(arguments, @"replaceall")) {
        resources[@"blkx"] = image.resources[@"blkx"];
        resources[@"plst"] = image.resources[@"plst"];
    } else {
        [resources setDictionary:image.resources];
    }
    for (NSString *type in added) {
        // The tables of the image are not replaced by those of the image that the file is from.
        if ([@[ @"blkx", @"plst" ] containsObject:type] || ![added[type] isKindOfClass:NSArray.class]) {
            continue;
        }
        NSMutableArray *list = [resources[type] mutableCopy] ?: [NSMutableArray array];
        for (NSDictionary *item in added[type]) {
            if (![item isKindOfClass:NSDictionary.class]) {
                continue;
            }
            NSIndexSet *same = [list indexesOfObjectsPassingTest:^BOOL(NSDictionary *old, NSUInteger index, BOOL *stop) {
                (void)index;
                (void)stop;
                return [[old[@"ID"] description] isEqual:[item[@"ID"] description]];
            }];
            [list removeObjectsAtIndexes:same];
            [list addObject:item];
        }
        resources[type] = list;
    }
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:@{@"resource-fork" : resources}
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:&error];
    if (!xml) {
        return failed(error);
    }
    NSMutableData *trailer = [image.trailer mutableCopy];
    NSString *file = image.path, *temporary = temporary_file(file);
    if (![NSFileManager.defaultManager copyItemAtPath:file toPath:temporary error:&error]) {
        return failed(error);
    }
    uint64_t offset = MAX(get64(trailer.bytes, 24) + get64(trailer.bytes, 32),
                          get64(trailer.bytes, 40) + get64(trailer.bytes, 48));
    put64(trailer.mutableBytes, 216, offset);
    put64(trailer.mutableBytes, 224, xml.length);
    NSMutableData *tail = [xml mutableCopy];
    [tail appendData:trailer];
    int fd = open(temporary.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
    bool done = fd >= 0 && write_all(fd, tail.bytes, tail.length, offset, &error);
    if (fd < 0 || (done && ftruncate(fd, (off_t)(offset + tail.length)))) {
        fail(&error, errno);
        done = false;
    }
    if (fd >= 0) {
        close(fd);
    }
    done = done && put_in_place(temporary, file, &error);
    if (!done) {
        unlink(temporary.fileSystemRepresentation);
        return failed(error);
    }
    return 0;
}

static int run_pmap(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no image specified");
    }
    NSError *error = nil;
    DiskImage *image = open_image(arguments.files[0], &error);
    PartitionMap *map = image ? [[PartitionMap alloc] initWithSource:image error:&error] : nil;
    if (!map) {
        return failed(error);
    }
    NSString *title = @{
        @"GUID" : @"GPT, \"GPT Partition Scheme\" [16]",
        @"Apple" : @"APM, \"Apple Partition Scheme\" [16]",
        @"MBR" : @"MBR, \"MBR Partition Scheme\" [16]",
    }[map.scheme];
    printf("\nMEDIA: \"\"; Size %s [%llu x %d]; Max Transfer Blocks 2048\n",
           size_text(image.sectors * SECTOR_SIZE).UTF8String, image.sectors, SECTOR_SIZE);
    if (title) {
        printf("SCHEME: 1 %s\n", title.UTF8String);
    }
    puts("ID Type                 Offset       Size         Name                      (1)\n"
         "-- -------------------- ------------ ------------ -------------------- --------");
    for (Region *region in map.regions) {
        if (region.kind == REGION_PARTITION) {
            printf("%2u %-20.20s %12llu %12llu %-20s\n", region.number, region.type.UTF8String, region.start,
                   region.sectors, region.name.UTF8String);
        }
    }
    putchar('\n');
    return 0;
}

#pragma mark makehybrid

static int write_iso(NSString *folder, NSString *path, NSString *name, bool joliet, Arguments *arguments) {
    struct archive *output = archive_write_new(), *input = archive_read_disk_new();
    struct archive_entry *entry = archive_entry_new();
    archive_write_set_format_iso9660(output);
    archive_write_set_format_option(output, "iso9660", "volume-id", name.UTF8String);
    archive_write_set_format_option(output, "iso9660", "joliet", joliet ? "1" : NULL);
    archive_write_set_format_option(output, "iso9660", "rockridge", "useful");
    archive_write_add_filter_none(output);
    // The size of an ISO image is a multiple of its sectors.
    archive_write_set_bytes_per_block(output, 32768);
    archive_write_set_bytes_in_last_block(output, 2048);
    NSDictionary *fields = @{@"publisher" : @"publisher", @"application" : @"application-id"};
    for (NSString *option in fields) {
        if (arguments.options[option]) {
            archive_write_set_format_option(output, "iso9660", [fields[option] UTF8String],
                                            arguments.options[option].UTF8String);
        }
    }
    archive_read_disk_set_symlink_physical(input);
    archive_read_disk_set_behavior(input, ARCHIVE_READDISK_NO_XATTR | ARCHIVE_READDISK_NO_ACL);
    int code = 0;
    struct archive *source = output;
    int result = archive_write_open_filename(output, path.fileSystemRepresentation);
    if (result == ARCHIVE_OK) {
        source = input;
        result = archive_read_disk_open(input, folder.fileSystemRepresentation);
    }
    const size_t prefix = strlen(folder.fileSystemRepresentation);
    while (result >= ARCHIVE_WARN) {
        source = input;
        result = archive_read_next_header2(input, entry);
        if (result < ARCHIVE_WARN || result == ARCHIVE_EOF) {
            break;
        }
        archive_read_disk_descend(input);
        const char *relative = archive_entry_pathname(entry) + prefix;
        while (*relative == '/') {
            ++relative;
        }
        if (!*relative) {
            continue;
        }
        NSString *item = @(relative);
        archive_entry_set_pathname(entry, item.UTF8String);
        source = output;
        result = archive_write_header(output, entry);
        if (result < ARCHIVE_WARN || archive_entry_filetype(entry) != AE_IFREG) {
            continue;
        }
        const void *data;
        size_t size;
        la_int64_t offset, position = 0;
        static const char zeros[65536];
        for (;;) {
            source = input;
            result = archive_read_data_block(input, &data, &size, &offset);
            if (result == ARCHIVE_EOF || result < ARCHIVE_WARN) {
                break;
            }
            source = output;
            for (; position < offset && result >= ARCHIVE_WARN;) {
                la_ssize_t written = archive_write_data(output, zeros, MIN(sizeof(zeros), (size_t)(offset - position)));
                result = written < 0 ? (int)written : ARCHIVE_OK;
                position += MAX(written, 0);
            }
            if (result >= ARCHIVE_WARN && archive_write_data(output, data, size) < 0) {
                result = ARCHIVE_FATAL;
            }
            if (result < ARCHIVE_WARN) {
                break;
            }
            position = offset + (la_int64_t)size;
        }
        if (result == ARCHIVE_EOF) {
            result = ARCHIVE_OK;
        }
    }
    if (result == ARCHIVE_EOF) {
        source = output;
        result = archive_write_close(output);
    }
    if (result < ARCHIVE_WARN) {
        code = archive_errno(source) > 0 && archive_errno(source) <= ELAST ? archive_errno(source) : EIO;
    }
    archive_entry_free(entry);
    archive_read_free(input);
    archive_write_free(output);
    return code;
}

static int run_makehybrid(Arguments *arguments) {
    if (!arguments.files.count) {
        return usage(@"no source specified");
    }
    NSString *output = arguments.options[@"o"];
    if (!output) {
        return usage(@"no output file specified");
    }
    bool hfs = has(arguments, @"hfs"), joliet = has(arguments, @"joliet"), iso = has(arguments, @"iso") || joliet;
    // A disk with several file systems over the same files, which is also the default, cannot be written.
    if (hfs == iso || has(arguments, @"udf") || unsupported(arguments)) {
        return failed_code(ENOSYS);
    }
    NSString *folder = resolved(arguments.files[0]), *path = absolute(output);
    NSString *name = arguments.options[hfs ? @"hfs-volume-name" : joliet ? @"joliet-volume-name" : @"iso-volume-name"]
                         ?: arguments.options[@"default-volume-name"]
                         ?: folder.lastPathComponent;
    struct stat info;
    if (stat(folder.fileSystemRepresentation, &info)) {
        return failed_code(errno);
    }
    if (!S_ISDIR(info.st_mode)) {
        return failed_code(ENOTDIR);
    }
    if (hfs) {
        path = with_extension(path, @"UDRW");
    } else if (!path.pathExtension.length) {
        path = [path stringByAppendingPathExtension:@"iso"];
    }
    if (!has(arguments, @"ov") && !lstat(path.fileSystemRepresentation, &info)) {
        return failed_code(EEXIST);
    }
    puts("Creating hybrid image…");
    NSError *error = nil;
    NSString *temporary = temporary_file(path);
    bool done;
    if (hfs) {
        FileSystem *system = [FileSystem named:@"HFS+"];
        system.volumeName = name;
        NSString *scratch = scratch_file(&error);
        build_options building = {.owners = true};
        DiskSource *source = scratch ? build_disk(system, folder, @"Apple", system.contentHint, 0, building, scratch, &error)
                                     : nil;
        done = source && image_write(source, temporary, @"UDRW", (write_options){}, &error);
        if (scratch) {
            unlink(scratch.fileSystemRepresentation);
        }
    } else {
        int code = write_iso(folder, temporary, name, joliet, arguments);
        done = !code;
        if (code) {
            fail(&error, code);
        }
    }
    done = done && put_in_place(temporary, path, &error);
    if (!done) {
        unlink(temporary.fileSystemRepresentation);
        return failed(error);
    }
    return 0;
}

// The drives, keychains and plugins that these work with don't exist.
static int run_unavailable(Arguments *arguments) {
    (void)arguments;
    return failed_code(ENOSYS);
}

static int run_help(Arguments *arguments);

#define SIZE_OPTIONS "size: sectors: megabytes: "
#define ATTACH_OPTIONS                                                                                                 \
    "readonly readwrite kernel nokernel mount: nomount nobrowse mountpoint: mountroot: mountrandom: verify noverify "  \
    "ignorebadchecksums noignorebadchecksums autofsck noautofsck autoopen noautoopen autoopenro noautoopenro "         \
    "autoopenrw noautoopenrw owners: drivekey: section: "

static const verb verbs[] = {
    {"help", "display more detailed help", "", "", run_help},
    {"attach", "attach disk image", "[options] <image>", ATTACH_OPTIONS, run_attach},
    {"detach", "detach disk image from system", "<devname>", "force timeout: ", run_detach},
    {"eject", "eject disk image", "<devname>", "force timeout: ", run_detach},
    {"verify", "compare data to internal image checksum", "[options] <image>", "cache nocache ", run_verify},
    {"create", "create a disk image image", "<sizespec> [options] <imagepath>",
     SIZE_OPTIONS ATTACH_OPTIONS "library: layout: partitionType: align: ov attach fs: volname: stretch: type: "
                                 "spotlight nospotlight srcfolder: srcdir: srcdevice: anyowners noanyowners "
                                 "skipunreadable noskipunreadable atomic noatomic crossdev nocrossdev scrub noscrub "
                                 "srcowners: format: fsargs: copyuid: ",
     run_create},
    {"compact", "compacts a SPARSE (UDSP) or SPARSEBUNDLE (UDSB) disk image", "[options] <image>",
     "batteryallowed sleepallowed ", run_compact},
    {"convert", "convert an image into a different format", "-format <format> -o <outfile> <image>",
     "format: o: ov align: pmap segmentSize: tasks: ", run_convert},
    {"burn", "burn image to an attached burning device", "[options] <image>", "", run_unavailable},
    {"info", "display information about attached images", "[options]", "s ", run_info},
    {"checksum", "calculate a checksum on the image", "-type <type> <image>", "type: ", run_checksum},
    {"chpass", "change passphrase for encrypted image", "[options] <image>", "oldstdinpass newstdinpass ",
     run_unavailable},
    {"erasekeys", "erase keys from encrypted image", "[options] <image>", "", run_unavailable},
    {"imageinfo", "print information about a given image", "[options] <image>", "format checksum ", run_imageinfo},
    {"isencrypted", "display whether an image is encrypted", "[options] <image>", "", run_isencrypted},
    {"makehybrid", "generate cross-platform hybrid images", "-o <outfile> [options] <source>",
     "o: ov hfs iso joliet udf hfs-volume-name: iso-volume-name: joliet-volume-name: udf-volume-name: "
     "default-volume-name: application: publisher: ",
     run_makehybrid},
    {"mount", "attach disk image", "[options] <image>", ATTACH_OPTIONS, run_attach},
    {"mountvol", "mount a volume", "<devname>", "whole timeout: notimeout ", run_mountvol},
    {"unmount", "unmount a mounted partition", "[options] <mountpoint>", "force whole timeout: notimeout ", run_unmount},
    {"plugins", "display information about plugins", "[options]", "", run_unavailable},
    {"resize", "resize partition or image", "<sizespec> [options] <image>",
     SIZE_OPTIONS "imageonly partitiononly partitionID: nofinalgap limits alllimits ", run_resize},
    {"segment", "segment a disk image", "[options] <image>", "o: segmentSize: segmentCount: firstSegmentSize: ",
     run_unavailable},
    {"pmap", "display a partition map", "[options] <image>", "simple standard complete ", run_pmap},
    {"udifderez", "list resources contained in UDIF disk image", "[options] <image>", "xml rez ", run_udifderez},
    {"udifrez", "embed resources in a disk image", "[options] <image>", "xml: replaceall ", run_udifrez},
};

static const verb *find_verb(const char *name) {
    for (size_t i = 0; i < sizeof(verbs) / sizeof(*verbs); ++i) {
        if (!strcmp(verbs[i].name, name)) {
            return &verbs[i];
        }
    }
    return NULL;
}

static int list_verbs(const char *problem, FILE *stream) {
    if (problem) {
        fprintf(stream, "hdiutil: %s\n", problem);
    }
    fputs("Usage: hdiutil <verb> <options>\n<verb> is one of the following:\n", stream);
    for (size_t i = 0; i < sizeof(verbs) / sizeof(*verbs); ++i) {
        fprintf(stream, "%s\n", verbs[i].name);
    }
    return problem != NULL;
}

static NSArray<NSString *> *verb_options(const verb *item) {
    NSString *text = [NSString stringWithFormat:@"%s%s", item->options, common_options];
    return [text componentsSeparatedByString:@" "];
}

static int show_help(const verb *item) {
    printf("hdiutil %s: %s\nUsage:\thdiutil %s %s\n", item->name, item->summary, item->name, item->usage);
    for (NSString *option in verb_options(item)) {
        bool value = [option hasSuffix:@":"];
        printf("\t    -%s%s\n", [option stringByReplacingOccurrencesOfString:@":" withString:@""].UTF8String,
               value ? " <value>" : "");
    }
    return 0;
}

static int run_help(Arguments *arguments) {
    const verb *item = arguments.files.count ? find_verb(arguments.files[0].UTF8String) : NULL;
    return item ? show_help(item) : list_verbs(NULL, stdout);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            return list_verbs("missing verb", stderr);
        }
        current = find_verb(argv[1]);
        if (!current) {
            NSString *problem = [NSString stringWithFormat:@"%s: verb not recognized", argv[1]];
            return list_verbs(problem.UTF8String, stderr);
        }
        Arguments *arguments = [Arguments new];
        arguments.verb = @(current->name);
        arguments.options = [NSMutableDictionary dictionary];
        arguments.files = [NSMutableArray array];
        arguments.keys = [NSMutableDictionary dictionary];
        NSArray *options = verb_options(current);
        NSDictionary<NSString *, NSString *> *opposites = @{
            @"readonly" : @"readwrite",
            @"readwrite" : @"readonly",
            @"verify" : @"noverify",
            @"noverify" : @"verify",
            @"mount" : @"nomount",
            @"nomount" : @"mount",
            @"skipunreadable" : @"noskipunreadable",
            @"noskipunreadable" : @"skipunreadable",
            @"ignorebadchecksums" : @"noignorebadchecksums",
            @"noignorebadchecksums" : @"ignorebadchecksums",
        };
        bool endOptions = false;
        for (int i = 2; i < argc; ++i) {
            NSString *argument = [NSFileManager.defaultManager stringWithFileSystemRepresentation:argv[i]
                                                                                           length:strlen(argv[i])];
            if (!endOptions && [argument isEqual:@"--"]) {
                endOptions = true;
                continue;
            }
            if (endOptions || ![argument hasPrefix:@"-"] || argument.length < 2) {
                if (argument.length) {
                    [arguments.files addObject:argument];
                }
                continue;
            }
            NSString *name = [argument substringFromIndex:1];
            if ([name isEqual:@"help"]) {
                return show_help(current);
            }
            if ([options containsObject:name]) {
                if (opposites[name]) {
                    [arguments.options removeObjectForKey:opposites[name]];
                }
                arguments.options[name] = @"";
                continue;
            }
            if (![options containsObject:[name stringByAppendingString:@":"]]) {
                return usage([NSString stringWithFormat:@"unknown option \"%@\"", argument]);
            }
            if (++i == argc) {
                return usage([NSString stringWithFormat:@"missing argument for \"%@\"", argument]);
            }
            NSString *value = [NSFileManager.defaultManager stringWithFileSystemRepresentation:argv[i]
                                                                                        length:strlen(argv[i])];
            if (opposites[name]) {
                [arguments.options removeObjectForKey:opposites[name]];
            }
            if ([name hasSuffix:@"imagekey"]) {
                NSRange split = [value rangeOfString:@"="];
                if (split.location == NSNotFound) {
                    return usage([NSString stringWithFormat:@"invalid image key \"%@\"", value]);
                }
                arguments.keys[[value substringToIndex:split.location]] = [value substringFromIndex:NSMaxRange(split)];
            }
            arguments.options[name] = value;
        }
        if (has(arguments, @"quiet") && (!freopen("/dev/null", "w", stdout) || !freopen("/dev/null", "w", stderr))) {
            return 1;
        }
        return current->run(arguments);
    }
}
