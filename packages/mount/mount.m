#import "storage.h"

#include <fstab.h>
#include <paths.h>
#include <pwd.h>
#include <sys/mount.h>
#include <sysexits.h>
#include <unistd.h>

static const struct {
    uint32_t flag;
    const char *name;
} mount_flags[] = {
    {MNT_LOCAL, "local"},
    {MNT_RDONLY, "read-only"},
    {MNT_SYNCHRONOUS, "synchronous"},
    {MNT_NOEXEC, "noexec"},
    {MNT_NOSUID, "nosuid"},
    {MNT_NODEV, "nodev"},
    {MNT_UNION, "union"},
    {MNT_ASYNC, "asynchronous"},
    {MNT_EXPORTED, "NFS exported"},
    {MNT_QUOTA, "with quotas"},
    {MNT_JOURNALED, "journaled"},
    {MNT_NOUSERXATTR, "nouserxattr"},
    {MNT_DEFWRITE, "defwrite"},
    {MNT_MULTILABEL, "multilabel"},
    {MNT_NOATIME, "noatime"},
    {MNT_STRICTATIME, "strictatime"},
    {MNT_DONTBROWSE, "nobrowse"},
    {MNT_IGNORE_OWNERSHIP, "noowners"},
    {MNT_AUTOMOUNTED, "automounted"},
    {MNT_QUARANTINE, "quarantine"},
    {MNT_CPROTECT, "protect"},
};

static bool matches_type_filter(const char *fstype, const char *filter) {
    if (filter == nullptr) {
        return true;
    }
    bool negate = strncmp(filter, "no", 2) == 0;
    const char *list = negate ? filter + 2 : filter;
    bool listed = false;
    const char *cursor = list;
    while (*cursor != '\0') {
        const char *comma = strchr(cursor, ',');
        size_t len = comma ? (size_t)(comma - cursor) : strlen(cursor);
        if (strlen(fstype) == len && strncmp(fstype, cursor, len) == 0) {
            listed = true;
            break;
        }
        cursor = comma ? comma + 1 : cursor + len;
    }
    return negate ? !listed : listed;
}

static void print_mount(const struct statfs *fs) {
    printf("%s on %s (%s", fs->f_mntfromname, fs->f_mntonname, fs->f_fstypename);
    for (size_t i = 0; i < sizeof(mount_flags) / sizeof(mount_flags[0]); i++) {
        if ((fs->f_flags & mount_flags[i].flag) != 0) {
            printf(", %s", mount_flags[i].name);
        }
    }
    if ((fs->f_flags_ext & MNT_EXT_ROOT_DATA_VOL) != 0) {
        fputs(", root data", stdout);
    }
    if (fs->f_owner != 0) {
        struct passwd *pw = getpwuid(fs->f_owner);
        if (pw != nullptr) {
            printf(", mounted by %s", pw->pw_name);
        } else {
            printf(", mounted by %u", (unsigned)fs->f_owner);
        }
    }
    puts(")");
}

typedef struct {
    bool verbose;
    bool dry_run;
    bool update;
    bool has_rw;
    bool read_only;
    bool has_browse;
    bool no_browse;
} mount_options;

static int mount_usage(void) {
    fputs("usage: mount [-dfruvw] [-o options] [-t external_type] special mount_point\n"
          "       mount [-adfruvw] [-t external_type]\n"
          "       mount [-dfruvw] special | mount_point\n",
          stderr);
    return EX_USAGE;
}

static int mount_error(const char *target, int code) {
    fprintf(stderr, "mount: %s: %s\n", target, strerror(code));
    return 1;
}

static bool parse_options(const char *list, mount_options *options) {
    for (NSString *option in [@(list) componentsSeparatedByString:@","]) {
        if ([@[ @"ro", @"rdonly", @"norw" ] containsObject:option]) {
            options->has_rw = true;
            options->read_only = true;
        } else if ([@[ @"rw", @"nordonly" ] containsObject:option]) {
            options->has_rw = true;
            options->read_only = false;
        } else if ([option isEqual:@"nobrowse"]) {
            options->has_browse = true;
            options->no_browse = true;
        } else if ([option isEqual:@"browse"]) {
            options->has_browse = true;
            options->no_browse = false;
        } else if ([option isEqual:@"update"]) {
            options->update = true;
        } else if (![@[ @"", @"nosuid", @"noauto", @"force" ] containsObject:option]) {
            mount_error(option.UTF8String, ENOTSUP);
            return false;
        }
    }
    return true;
}

// Mounts an attached disk image, the only device that the container has a file system of.
static int mount_volume(const char *special, const char *node, const char *type, mount_options options) {
    if (options.update) {
        return mount_error(node, ENOTSUP);
    }
    if (type && strcmp(type, "apfs") && strcmp(type, "hfs")) {
        return mount_error(type, ENOTSUP);
    }
    char path[PATH_MAX];
    if (!realpath(node, path)) {
        return mount_error(node, errno);
    }
    if (strncmp(special, _PATH_DEV, strlen(_PATH_DEV))) {
        return mount_error(special, ENOTBLK);
    }
    NSError *error = nil;
    NSDictionary *image = storage_image(@(special + strlen(_PATH_DEV)), nil, &error);
    if (!image) {
        return mount_error(special, (int)error.code);
    }
    if (type && image[@"kind"] && ![image[@"kind"] isEqual:@(type)]) {
        return mount_error(node, EINVAL);
    }
    if (!options.dry_run) {
        NSMutableDictionary *request = [@{
            @"operation" : @"mount",
            @"source" : image[@"source"],
            @"device" : image[@"device"],
            @"mount" : @(path),
            @"nobrowse" : @(options.no_browse),
        } mutableCopy];
        if (options.has_rw) {
            request[@"readonly"] = @(options.read_only);
        }
        if (!storage_request(request, nil, &error)) {
            return mount_error(node, (int)error.code);
        }
    }
    if (options.verbose) {
        printf("%s on %s\n", special, path);
    }
    return 0;
}

// getfsent(3) reads the file of the host.
static NSArray<NSArray<NSString *> *> *fstab_entries(void) {
    NSMutableArray *entries = [NSMutableArray array];
    NSString *content = [NSString stringWithContentsOfFile:@_PATH_FSTAB encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [content componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSArray *fields = [[line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
            filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
        if (fields.count >= 4 && ![fields[0] hasPrefix:@"#"]) {
            [entries addObject:fields];
        }
    }
    return entries;
}

static int mount_entry(NSArray<NSString *> *entry, const char *type, mount_options cli) {
    mount_options options = {.verbose = cli.verbose, .dry_run = cli.dry_run, .update = cli.update};
    if (!parse_options(entry[3].UTF8String, &options)) {
        return 1;
    }
    if (cli.has_rw) {
        options.has_rw = true;
        options.read_only = cli.read_only;
    }
    if (cli.has_browse) {
        options.has_browse = true;
        options.no_browse = cli.no_browse;
    }
    return mount_volume(entry[0].UTF8String, entry[1].UTF8String, type ?: entry[2].UTF8String, options);
}

static int mount_all(const char *filter, mount_options options) {
    int status = 0;
    for (NSArray<NSString *> *entry in fstab_entries()) {
        NSArray *listed = [entry[3] componentsSeparatedByString:@","];
        if (([listed containsObject:@"ro"] || [listed containsObject:@"rw"]) &&
            ![listed containsObject:@"noauto"] && matches_type_filter(entry[2].UTF8String, filter)) {
            status |= mount_entry(entry, nullptr, options);
        }
    }
    return status;
}

static int run_mount(int argc, char **argv) {
    const char *type = nullptr;
    mount_options options = {};
    bool all = false;
    int option;
    while ((option = getopt(argc, argv, "adfo:rt:uvw")) != -1) {
        switch (option) {
        case 'a':
            all = true;
            break;
        case 'd':
            options.dry_run = true;
            break;
        case 'f':
            break;
        case 'o':
            if (!parse_options(optarg, &options)) {
                return 1;
            }
            break;
        case 'r':
            options.has_rw = true;
            options.read_only = true;
            break;
        case 't':
            type = optarg;
            break;
        case 'u':
            options.update = true;
            break;
        case 'v':
            options.verbose = true;
            break;
        case 'w':
            options.has_rw = true;
            options.read_only = false;
            break;
        default:
            return mount_usage();
        }
    }
    argc -= optind;
    argv += optind;
    if (all) {
        return argc ? mount_usage() : mount_all(type, options);
    }
    if (argc == 2) {
        return mount_volume(argv[0], argv[1], type, options);
    }
    if (argc == 1) {
        if (options.update) {
            return mount_error(argv[0], ENOTSUP);
        }
        for (NSArray<NSString *> *entry in fstab_entries()) {
            if ([entry[0] isEqual:@(argv[0])] || [entry[1] isEqual:@(argv[0])]) {
                return mount_entry(entry, type, options);
            }
        }
        fprintf(stderr, "mount: %s: unknown special file or file system.\n", argv[0]);
        return 1;
    }
    if (argc) {
        return mount_usage();
    }
    struct statfs *mounts = nullptr;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    if (count < 0) {
        fprintf(stderr, "mount: %s\n", strerror(errno));
        return 1;
    }
    for (int i = 0; i < count; i++) {
        if (matches_type_filter(mounts[i].f_fstypename, type)) {
            print_mount(&mounts[i]);
        }
    }
    return 0;
}

static int run_umount(int argc, char **argv) {
    int flags = 0;
    bool verbose = false;
    int option;
    while ((option = getopt(argc, argv, "fv")) != -1) {
        switch (option) {
        case 'f':
            flags |= MNT_FORCE;
            break;
        case 'v':
            verbose = true;
            break;
        default:
            fputs("usage: umount [-fv] special | node ...\n", stderr);
            return EX_USAGE;
        }
    }
    if (optind >= argc) {
        fputs("usage: umount [-fv] special | node ...\n", stderr);
        return EX_USAGE;
    }
    struct statfs *mounts = nullptr;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    int status = 0;
    bool cleanup = false;
    for (; optind < argc; optind++) {
        const char *target = argv[optind];
        const char *path = target;
        for (int i = 0; i < count; i++) {
            if (strcmp(mounts[i].f_mntfromname, target) == 0) {
                path = mounts[i].f_mntonname;
                break;
            }
        }
        struct statfs info = {};
        bool has_info = statfs(path, &info) == 0;
        if (unmount(path, flags) != 0) {
            fprintf(stderr, "umount: %s: %s\n", target, strerror(errno));
            status = 1;
        } else {
            if (has_info && info.f_fsid.val[0] >= 0x01008000 && info.f_fsid.val[0] < 0x01010000) {
                cleanup = true;
            }
            if (verbose) {
                printf("%s: unmount succeeded\n", path);
            }
        }
    }
    if (cleanup) {
        storage_request(@{@"operation" : @"images"}, nil, NULL);
    }
    return status;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        return strcmp(getprogname(), "umount") == 0 ? run_umount(argc, argv) : run_mount(argc, argv);
    }
}
