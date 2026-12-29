#include <archive.h>
#include <archive_entry.h>
#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <libkern/OSByteOrder.h>
#include <limits.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <readpassphrase.h>
#include <regex.h>
#include <search.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

extern char **environ;

#define USAGE "Usage: ditto [ <options> ] src [ ... src ] dst\n"
#define SEQUESTER_DIRECTORY "__MACOSX"
#define SEQUESTER_PREFIX SEQUESTER_DIRECTORY "/"
#define BUFFER_SIZE (1 << 20)
#define ARCHITECTURES 32

// A member of an odc archive holds less than 8 GB.
#define CPIO_SIZE_LIMIT 0100000000000ll
#define CPIO_SEGMENT_SIZE 010000000000ll

static const char options_help[] =
    "\n"
    "    <options> are any of:\n"
    "    -h, --help                     print full usage\n"
    "    -v                             print a status line for each source copied\n"
    "    -V                             print a status line for every file copied\n"
    "    -X                             do not descend into directories with a\n"
    "                                   different device ID\n"
    "\n"
    "    -c                             create an archive at dst\n"
    "                                   The default format will be CPIO\n"
    "    -x                             src(s) are archives\n"
    "    -z                             Use gzip when compressing a CPIO archive\n"
    "    -j                             Use bzip2 when compressing a CPIO archive\n"
    "    -k                             create the archive in the PKZip format\n"
    "    --keepParent                   Embed the parent directory name of src in the\n"
    "                                   destination\n"
    "    --arch archVal                 fat files will be thinned to archVal\n"
    "                                   multiple --arch options can be specified\n"
    "                                   for example \"x86_86\", \"arm64\", etc\n"
    "    --bom bomFile                  only objects present in index bom are copied\n"
    "\n"
    "    --lang <lang>                  filter the index bom based on language\n"
    "                                   variants\n"
    "                                   multiple --lang options can be specified\n"
    "    --outBom bomFile               create an output bom representing the paths\n"
    "                                   that matched --arch or --lang variants\n"
    "\n"
    "    --rsrc                         preserve resource data\n"
    "    --norsrc                       do not preserve resource data\n"
    "    --extattr                      preserve extended attributes\n"
    "    --noextattr                    do not preserve extended attributes\n"
    "    --qtn                          preserve quarantine information\n"
    "    --noqtn                        do not preserve quarantine information\n"
    "    --acl                          preserve Access Control Lists (ACLs)\n"
    "    --noacl                        do not preserve ACLs\n"
    "\n"
    "    --sequesterRsrc                copy resources via polite __MACOSX directory\n"
    "                                   (this is for PKZip destinations only)\n"
    "    --zlibCompressionLevel <num>   use compression level 'num' when creating\n"
    "                                   a PKZip archive\n"
    "    --password                     request password for reading from encrypted\n"
    "                                   PKZip archive\n"
    "\n"
    "    --hfsCompression               compress files at destination if appropriate\n"
    "    --nohfsCompression             do not compress files at destination\n"
    "    --preserveHFSCompression       preserve filesystem compression when copying\n"
    "                                   files to HFS+ or APFS volumes\n"
    "    --nopreserveHFSCompression     do not preserve filesystem compression\n"
    "\n"
    "    --nocache                      do not use filesystem cache for reads/writes\n"
    "    --nonAtomicCopies              do not perform atomic copies when replacing\n"
    "                                   existing files\n"
    "    --segmentLargeFiles            when copying files to a CPIO archive, segment\n"
    "                                   files larger than 8GB into multiple entries\n"
    "                                   when copying files from a CPIO archive\n"
    "                                   reassemble segmented entries into a lone file\n"
    "\n"
    "    --persistRootless              persist the SF_RESTRICTED flag or the\n"
    "                                   com.apple.rootless extended attribute\n"
    "    --nopersistRootless            do not persist the SF_RESTRICTED flag or\n"
    "                                   com.apple.rootless extended attribute\n"
    "\n"
    "    --keepBinaries                 set aside the original Mach-O binary when it\n"
    "                                   is replaced by the source\n"
    "    --keepBinariesList <path>      record kept binaries in a text file at the\n"
    "                                   specified path\n"
    "    --keepBinariesPattern <regex>  only keep files that match the specified\n"
    "                                   regular expression\n"
    "\n"
    "    --clone                        attempt to clone files when copying\n"
    "    --noclone                      do not attempt to clone files\n"
    "\n"
    "Environment Variables:\n"
    "\n"
    "    DITTONORSRC                    Do not preserve any filesystem metadata\n"
    "\n"
    "    DITTOKEEPBINARIESPATTERN       This is the equivalent of --keepBinariesPattern\n"
    "\n"
    "The following options are enabled by default:\n"
    "    --rsrc                         preserve resource data\n"
    "    --extattr                      preserve extended attributes\n"
    "    --qtn                          preserve quarantine information\n"
    "    --acl                          preserve Access Control Lists (ACLs)\n"
    "    --preserveHFSCompression       preserve filesystem compression when copying\n"
    "                                   files to HFS+ or APFS volumes\n"
    "    --persistRootless              persist the SF_RESTRICTED flag or the\n"
    "                                   com.apple.rootless extended attribute\n"
    "\n"
    "Details on these options and their behaviors can be found in the ditto(1) manual\n";

static bool verbose_sources, verbose_files;
static bool one_device, create, extract, gzip, bzip2, zip;
static bool resources, attributes, quarantine, acls;
static bool keep_parent, sequester, segment, ask_password, atomic_copies = true, clone_files = true;
static bool keep_binaries;
static const char *compression_level, *keep_binaries_list, *bom, *output_bom;
static regex_t *keep_binaries_pattern;
static const struct architecture *architectures[ARCHITECTURES];
static size_t architecture_count;
static int exit_code;

__attribute__((format(printf, 1, 2))) static void complain(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    fputs("ditto: ", stderr);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
}

#define fail(...) (complain(__VA_ARGS__), exit_code = 1)

#define fail_usage(...) (complain(__VA_ARGS__), fputs(USAGE, stderr), exit(1))

static void *allocate(size_t size) {
    void *memory = calloc(1, size);
    if (!memory) {
        complain("%s", strerror(errno));
        exit(1);
    }
    return memory;
}

__attribute__((format(printf, 1, 2))) static char *format(const char *format, ...) {
    va_list arguments;
    char *string;
    va_start(arguments, format);
    if (vasprintf(&string, format, arguments) < 0) {
        complain("%s", strerror(errno));
        exit(1);
    }
    va_end(arguments);
    return string;
}

static char *join(const char *directory, const char *name) {
    size_t length = strlen(directory);
    return format("%s%s%s", directory, length && directory[length - 1] == '/' ? "" : "/", name);
}

static const char *last_component(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash && slash[1] ? slash + 1 : path;
}

static int compare_strings(const void *a, const void *b) {
    return strcmp(a, b);
}

struct inode {
    dev_t device;
    ino_t number;
    uint32_t archived_number;
    char *path;
};

static int compare_inodes(const void *a, const void *b) {
    const struct inode *left = a, *right = b;
    if (left->device != right->device) {
        return left->device < right->device ? -1 : 1;
    }
    return left->number < right->number ? -1 : left->number > right->number;
}

static struct inode *find_inode(void **inodes, dev_t device, ino_t number) {
    struct inode *inode = allocate(sizeof(*inode));
    inode->device = device;
    inode->number = number;
    struct inode **found = tsearch(inode, inodes, compare_inodes);
    if (*found != inode) {
        free(inode);
    }
    return *found;
}

static bool make_directories(const char *path) {
    char *copy = format("%s", path);
    for (char *slash = strchr(copy + 1, '/'); slash; slash = strchr(slash + 1, '/')) {
        *slash = 0;
        if (mkdir(copy, 0777) && errno != EEXIST && errno != EISDIR) {
            fail("%s: %s", copy, strerror(errno));
            free(copy);
            return false;
        }
        *slash = '/';
    }
    free(copy);
    return true;
}

static void print_source(const char *source) {
    static bool printed;
    if (verbose_files) {
        fprintf(stderr, "%s>>> Copying %s \n", printed ? "\n" : "", source);
    } else if (verbose_sources) {
        fprintf(stderr, "Copying %s \n", source);
    }
    printed = true;
}

__attribute__((format(printf, 1, 2))) static void print_file(const char *format, ...) {
    if (verbose_files) {
        va_list arguments;
        va_start(arguments, format);
        vfprintf(stderr, format, arguments);
        va_end(arguments);
    }
}

// Architectures

static const struct architecture {
    const char *name;
    cpu_type_t type;
    cpu_subtype_t subtype;
} known_architectures[] = {
    {"i386", CPU_TYPE_X86, CPU_SUBTYPE_X86_ALL},
    {"x86_64", CPU_TYPE_X86_64, CPU_SUBTYPE_X86_64_ALL},
    {"x86_64h", CPU_TYPE_X86_64, CPU_SUBTYPE_X86_64_H},
    {"arm64", CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL},
    {"arm64e", CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64E},
    {"arm64_32", CPU_TYPE_ARM64_32, CPU_SUBTYPE_ARM64_32_V8},
    {"arm", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_ALL},
    {"armv4t", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V4T},
    {"armv5", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V5TEJ},
    {"armv6", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V6},
    {"armv6m", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V6M},
    {"armv7", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7},
    {"armv7em", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7EM},
    {"armv7f", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7F},
    {"armv7k", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7K},
    {"armv7m", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7M},
    {"armv7s", CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7S},
    {"ppc", CPU_TYPE_POWERPC, CPU_SUBTYPE_POWERPC_ALL},
    {"ppc7400", CPU_TYPE_POWERPC, CPU_SUBTYPE_POWERPC_7400},
    {"ppc970", CPU_TYPE_POWERPC, CPU_SUBTYPE_POWERPC_970},
    {"ppc64", CPU_TYPE_POWERPC64, CPU_SUBTYPE_POWERPC_ALL},
};

static void add_architecture(const char *name) {
    if (architecture_count == ARCHITECTURES) {
        complain("ERROR - maximum number (%d) of archs exceeded\n", ARCHITECTURES);
        exit(1);
    }
    for (size_t i = 0; i < sizeof(known_architectures) / sizeof(*known_architectures); i++) {
        if (!strcmp(known_architectures[i].name, name)) {
            architectures[architecture_count++] = &known_architectures[i];
            return;
        }
    }
    complain("can't get arch info for '%s'", name);
    complain("Could not parse the Mach-O architectures to copy");
    exit(1);
}

static bool wants_architecture(uint32_t type, uint32_t subtype) {
    for (size_t i = 0; i < architecture_count; i++) {
        if ((uint32_t)architectures[i]->type == type &&
            (uint32_t)architectures[i]->subtype == (subtype & ~(uint32_t)CPU_SUBTYPE_MASK)) {
            return true;
        }
    }
    return false;
}

static int open_temporary(void) {
    char *path = format("%s/ditto.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(path);
    if (fd >= 0) {
        unlink(path);
    }
    free(path);
    return fd;
}

static int copy_range(int from, int to, off_t from_offset, off_t to_offset, off_t size) {
    static char buffer[BUFFER_SIZE];
    while (size) {
        ssize_t count = pread(from, buffer, (size_t)MIN(size, (off_t)sizeof(buffer)), from_offset);
        if (count <= 0) {
            errno = count ? errno : EIO;
            return -1;
        }
        if (pwrite(to, buffer, (size_t)count, to_offset) != count) {
            return -1;
        }
        from_offset += count;
        to_offset += count;
        size -= count;
    }
    return 0;
}

enum thinning {
    THIN_FAILED = -1,
    THIN_UNCHANGED,
    THIN_REDUCED,
    THIN_EXCLUDED,
};

// Writes the wanted slices of the universal file from to to, as a universal file if there are several.
static enum thinning thin(int from, int to) {
    union {
        struct fat_header fat;
        struct mach_header mach;
        uint8_t bytes[8 + ARCHITECTURES * sizeof(struct fat_arch_64)];
    } header;
    ssize_t length = pread(from, &header, sizeof(header), 0);
    if (length < (ssize_t)sizeof(struct mach_header)) {
        return length < 0 ? THIN_FAILED : THIN_UNCHANGED;
    }
    if (header.mach.magic == MH_MAGIC || header.mach.magic == MH_MAGIC_64) {
        return wants_architecture((uint32_t)header.mach.cputype, (uint32_t)header.mach.cpusubtype) ? THIN_UNCHANGED
                                                                                                  : THIN_EXCLUDED;
    }
    if (header.mach.magic == MH_CIGAM || header.mach.magic == MH_CIGAM_64) {
        return wants_architecture(OSSwapInt32((uint32_t)header.mach.cputype), OSSwapInt32((uint32_t)header.mach.cpusubtype))
                   ? THIN_UNCHANGED
                   : THIN_EXCLUDED;
    }
    uint32_t magic = OSSwapBigToHostInt32(header.fat.magic), count = OSSwapBigToHostInt32(header.fat.nfat_arch);
    size_t entry_size = magic == FAT_MAGIC_64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
    if ((magic != FAT_MAGIC && magic != FAT_MAGIC_64) || count > ARCHITECTURES ||
        (size_t)length < sizeof(struct fat_header) + count * entry_size) {
        return THIN_UNCHANGED;
    }
    struct fat_arch_64 slices[ARCHITECTURES];
    uint32_t wanted = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *entry = header.bytes + sizeof(struct fat_header) + i * entry_size;
        struct fat_arch_64 slice = {
            .cputype = (cpu_type_t)OSReadBigInt32(entry, 0),
            .cpusubtype = (cpu_subtype_t)OSReadBigInt32(entry, 4),
            .offset = magic == FAT_MAGIC_64 ? OSReadBigInt64(entry, 8) : OSReadBigInt32(entry, 8),
            .size = magic == FAT_MAGIC_64 ? OSReadBigInt64(entry, 16) : OSReadBigInt32(entry, 12),
            .align = magic == FAT_MAGIC_64 ? OSReadBigInt32(entry, 24) : OSReadBigInt32(entry, 16),
        };
        if (wants_architecture((uint32_t)slice.cputype, (uint32_t)slice.cpusubtype)) {
            slices[wanted++] = slice;
        }
    }
    if (wanted == count || !wanted) {
        return wanted ? THIN_UNCHANGED : THIN_EXCLUDED;
    }
    if (wanted == 1) {
        return copy_range(from, to, (off_t)slices[0].offset, 0, (off_t)slices[0].size) ? THIN_FAILED : THIN_REDUCED;
    }
    size_t header_size = sizeof(struct fat_header) + wanted * entry_size;
    uint64_t offset = header_size;
    memset(&header, 0, sizeof(header));
    header.fat = (struct fat_header){OSSwapHostToBigInt32(magic), OSSwapHostToBigInt32(wanted)};
    for (uint32_t i = 0; i < wanted; i++) {
        uint8_t *entry = header.bytes + sizeof(struct fat_header) + i * entry_size;
        uint64_t alignment = 1ull << MIN(slices[i].align, 31);
        offset = (offset + alignment - 1) & ~(alignment - 1);
        OSWriteBigInt32(entry, 0, slices[i].cputype);
        OSWriteBigInt32(entry, 4, slices[i].cpusubtype);
        if (magic == FAT_MAGIC_64) {
            OSWriteBigInt64(entry, 8, offset);
            OSWriteBigInt64(entry, 16, slices[i].size);
            OSWriteBigInt32(entry, 24, slices[i].align);
        } else {
            OSWriteBigInt32(entry, 8, offset);
            OSWriteBigInt32(entry, 12, slices[i].size);
            OSWriteBigInt32(entry, 16, slices[i].align);
        }
        if (copy_range(from, to, (off_t)slices[i].offset, (off_t)offset, (off_t)slices[i].size)) {
            return THIN_FAILED;
        }
        offset += slices[i].size;
    }
    return pwrite(to, &header, header_size, 0) == (ssize_t)header_size ? THIN_REDUCED : THIN_FAILED;
}

// Traversal

struct item {
    const char *source;
    // Relative to the destination, starting with "."
    const char *path;
    struct stat status;
};

struct destination {
    bool (*enter_directory)(const struct item *item);
    void (*leave_directory)(const struct item *item);
    void (*add)(const struct item *item);
};

static void *bom_paths;
static dev_t source_device;
static struct stat excluded;

static void visit(const struct destination *destination, const char *source, const char *path) {
    struct item item = {source, path, {}};
    if (lstat(source, &item.status)) {
        fail("%s: %s", source, strerror(errno));
        return;
    }
    if (item.status.st_dev == excluded.st_dev && item.status.st_ino == excluded.st_ino) {
        return;
    }
    switch (item.status.st_mode & S_IFMT) {
    case S_IFREG:
    case S_IFLNK:
    case S_IFBLK:
    case S_IFCHR:
        destination->add(&item);
        return;
    case S_IFSOCK:
        complain("%s: %s", source, "Operation not supported on socket");
        return;
    case S_IFDIR:
        break;
    default:
        return;
    }
    if ((one_device && item.status.st_dev != source_device) || !destination->enter_directory(&item)) {
        return;
    }
    DIR *directory = opendir(source);
    if (!directory) {
        fail("%s: %s", source, strerror(errno));
        return;
    }
    for (struct dirent *entry; (entry = readdir(directory));) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..") || !strncmp(entry->d_name, ".nfs", 4) ||
            !strncmp(entry->d_name, ".afpDeleted", 11)) {
            continue;
        }
        char *child_path = join(path, entry->d_name);
        if (!bom_paths || tfind(child_path, &bom_paths, compare_strings)) {
            char *child_source = join(source, entry->d_name);
            visit(destination, child_source, child_path);
            free(child_source);
        }
        free(child_path);
    }
    closedir(directory);
    destination->leave_directory(&item);
}

static bool read_bom(void) {
    int descriptors[2];
    pid_t process;
    if (access(bom, R_OK)) {
        fail("ERROR: Can't access %s: %s", bom, strerror(errno));
        return false;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (pipe(descriptors)) {
        fail("%s", strerror(errno));
        return false;
    }
    posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, descriptors[0]);
    posix_spawn_file_actions_addclose(&actions, descriptors[1]);
    int error = posix_spawn(&process, "/usr/bin/lsbom", &actions, NULL,
                            (char *const[]){"lsbom", "-s", "--", (char *)bom, NULL}, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(descriptors[1]);
    if (error) {
        fail("/usr/bin/lsbom: %s", strerror(error));
        return false;
    }
    FILE *output = fdopen(descriptors[0], "r");
    char *line = NULL;
    size_t capacity = 0;
    for (ssize_t length; (length = getline(&line, &capacity, output)) > 0;) {
        line[strcspn(line, "\n")] = 0;
        tsearch(format("%s", line), &bom_paths, compare_strings);
    }
    free(line);
    fclose(output);
    waitpid(process, NULL, 0);
    if (!bom_paths) {
        complain("WARNING: bom %s contains no files, nothing copied", bom);
        return false;
    }
    if (output_bom && copyfile(bom, output_bom, NULL, COPYFILE_DATA)) {
        fail("%s: %s", output_bom, strerror(errno));
    }
    return true;
}

// Copying

static const char *copy_root;
static bool copy_root_is_file;
static void *copied_inodes;

static char *copy_path(const struct item *item) {
    if (copy_root_is_file || !item->path[1]) {
        return format("%s", copy_root);
    }
    return join(copy_root, item->path + 2);
}

static bool keeps_attribute(const char *name) {
    if (!strcmp(name, XATTR_RESOURCEFORK_NAME) || !strcmp(name, XATTR_FINDERINFO_NAME)) {
        return resources;
    }
    return attributes;
}

static bool copy_metadata(const char *source, const char *target) {
    copyfile_flags_t flags = COPYFILE_STAT | COPYFILE_NOFOLLOW;
    if (resources || attributes) {
        flags |= COPYFILE_XATTR;
    }
    if (acls) {
        flags |= COPYFILE_ACL;
    }
    if (copyfile(source, target, NULL, flags) && errno != ENOTSUP) {
        return false;
    }
    if (resources != attributes) {
        ssize_t length = listxattr(target, NULL, 0, XATTR_NOFOLLOW);
        char *names = allocate(length > 0 ? (size_t)length : 1);
        length = listxattr(target, names, length > 0 ? (size_t)length : 0, XATTR_NOFOLLOW);
        for (char *name = names; name < names + length; name += strlen(name) + 1) {
            if (!keeps_attribute(name)) {
                removexattr(target, name, XATTR_NOFOLLOW);
            }
        }
        free(names);
    }
    return true;
}

static off_t copied_size(const struct item *item) {
    ssize_t resource_size = resources ? getxattr(item->source, XATTR_RESOURCEFORK_NAME, NULL, 0, 0, XATTR_NOFOLLOW) : 0;
    return item->status.st_size + (resource_size > 0 ? resource_size : 0);
}

enum production {
    PRODUCE_FAILED,
    PRODUCE_SKIPPED,
    PRODUCE_COPIED,
    PRODUCE_CLONED,
};

static enum production produce(const struct item *item, const char *target) {
    if (S_ISBLK(item->status.st_mode) || S_ISCHR(item->status.st_mode)) {
        if (mknod(target, item->status.st_mode, item->status.st_rdev)) {
            return PRODUCE_FAILED;
        }
        return copy_metadata(item->source, target) ? PRODUCE_COPIED : PRODUCE_FAILED;
    }
    if (architecture_count && S_ISREG(item->status.st_mode)) {
        int from = open(item->source, O_RDONLY);
        if (from < 0) {
            return PRODUCE_FAILED;
        }
        int to = open(target, O_WRONLY | O_CREAT | O_EXCL, 0600);
        enum thinning result = to < 0 ? THIN_FAILED : thin(from, to);
        int error = errno;
        close(from);
        close(to);
        errno = error;
        if (result == THIN_FAILED) {
            return PRODUCE_FAILED;
        }
        if (result == THIN_REDUCED) {
            return copy_metadata(item->source, target) ? PRODUCE_COPIED : PRODUCE_FAILED;
        }
        unlink(target);
        if (result == THIN_EXCLUDED) {
            return PRODUCE_SKIPPED;
        }
    }
    if (clone_files && !architecture_count && resources && attributes && quarantine && acls &&
        !clonefile(item->source, target, CLONE_NOFOLLOW | CLONE_ACL)) {
        return PRODUCE_CLONED;
    }
    if (copyfile(item->source, target, NULL, COPYFILE_DATA | COPYFILE_NOFOLLOW | COPYFILE_EXCL)) {
        return PRODUCE_FAILED;
    }
    return copy_metadata(item->source, target) ? PRODUCE_COPIED : PRODUCE_FAILED;
}

static void keep_binary(const char *path) {
    static unsigned count;
    uint32_t magic;
    int fd = open(path, O_RDONLY);
    ssize_t length = read(fd, &magic, sizeof(magic));
    close(fd);
    if (length != sizeof(magic) || !(magic == MH_MAGIC || magic == MH_CIGAM || magic == MH_MAGIC_64 ||
                                     magic == MH_CIGAM_64 || magic == FAT_CIGAM || magic == FAT_CIGAM_64)) {
        return;
    }
    if (keep_binaries_pattern && regexec(keep_binaries_pattern, path, 0, NULL, 0)) {
        return;
    }
    char *kept = format("%s.dittoKeptBinary.%d.%u", path, getpid(), count++);
    if (link(path, kept)) {
        fail("%s: %s", kept, strerror(errno));
    } else if (keep_binaries_list) {
        FILE *list = fopen(keep_binaries_list, "a");
        if (list) {
            fprintf(list, "%s\n", kept);
            fclose(list);
        } else {
            fail("%s: %s", keep_binaries_list, strerror(errno));
        }
    }
    free(kept);
}

static void copy_item(const struct item *item) {
    static unsigned count;
    char *target = copy_path(item), *temporary = NULL;
    struct stat existing;
    bool exists = !lstat(target, &existing);
    if (exists && S_ISDIR(existing.st_mode)) {
        fail("%s: %s", target, strerror(EISDIR));
        free(target);
        return;
    }
    if (exists && existing.st_dev == item->status.st_dev && existing.st_ino == item->status.st_ino) {
        fail("%s and %s are identical (not copied).", item->source, target);
        free(target);
        return;
    }
    print_file("copying %s %s ... \n", S_ISLNK(item->status.st_mode)   ? "symlink"
                                       : S_ISREG(item->status.st_mode) ? "file"
                                                                       : "device",
               item->path);
    if (exists && keep_binaries && S_ISREG(existing.st_mode)) {
        keep_binary(target);
    }
    const char *output = target;
    if (exists && atomic_copies) {
        output = temporary = format("%.*s.ditto.%d.%u", (int)(strrchr(target, '/') - target) + 1, target, getpid(), count++);
    } else if (exists && unlink(target)) {
        fail("%s: %s", target, strerror(errno));
        free(target);
        return;
    }
    struct inode *inode = NULL;
    if (S_ISREG(item->status.st_mode) && item->status.st_nlink > 1) {
        inode = find_inode(&copied_inodes, item->status.st_dev, item->status.st_ino);
    }
    enum production production;
    bool linked = inode && inode->path;
    if (linked) {
        production = link(inode->path, output) ? PRODUCE_FAILED : PRODUCE_COPIED;
    } else {
        production = produce(item, output);
    }
    if (production >= PRODUCE_COPIED && temporary && rename(temporary, target)) {
        production = PRODUCE_FAILED;
    }
    if (production == PRODUCE_FAILED) {
        fail("%s: %s", errno == EACCES && access(item->source, R_OK) ? item->source : target, strerror(errno));
        unlink(output);
    } else if (linked) {
        print_file("hardlinked %s\n", item->path);
    } else if (production != PRODUCE_SKIPPED) {
        if (S_ISLNK(item->status.st_mode)) {
            print_file("linked %s\n", item->path);
        } else if (production == PRODUCE_CLONED) {
            print_file("cloned %s\n", item->path);
        } else {
            print_file("%lld bytes for %s\n", copied_size(item), item->path);
        }
        if (inode) {
            inode->path = format("%s", target);
        }
    }
    free(temporary);
    free(target);
}

static void *created_directories;

static bool enter_copied_directory(const struct item *item) {
    char *target = copy_path(item);
    struct stat existing;
    if (!mkdir(target, 0700)) {
        if (!lstat(target, &existing)) {
            find_inode(&created_directories, existing.st_dev, existing.st_ino);
            if (!item->path[1]) {
                excluded = existing;
            }
        }
    } else if (errno != EEXIST) {
        fail("%s: %s", target, strerror(errno));
        free(target);
        return false;
    } else if ((item->path[1] ? lstat : stat)(target, &existing) || !S_ISDIR(existing.st_mode)) {
        complain("%s: %s", target, strerror(ENOTDIR));
        free(target);
        return false;
    }
    free(target);
    return true;
}

static void leave_copied_directory(const struct item *item) {
    char *target = copy_path(item);
    struct stat status;
    struct inode key;
    // The metadata comes last as filling the directory changes its times. A directory that was there keeps its own.
    if (!lstat(target, &status)) {
        key.device = status.st_dev;
        key.number = status.st_ino;
        if (tfind(&key, &created_directories, compare_inodes) && !copy_metadata(item->source, target)) {
            fail("%s: %s", target, strerror(errno));
        }
    }
    free(target);
}

static const struct destination file_system = {enter_copied_directory, leave_copied_directory, copy_item};

static void copy(char **sources, int source_count, const char *target) {
    for (int i = 0; i < source_count; i++) {
        char source[PATH_MAX], resolved[PATH_MAX];
        struct stat status, existing;
        if (!realpath(sources[i], source) || stat(source, &status)) {
            fail("Cannot get the real path for source '%s'", sources[i]);
            continue;
        }
        bool exists = !stat(target, &existing);
        if (exists && existing.st_dev == status.st_dev && existing.st_ino == status.st_ino) {
            fail("%s and %s are identical (not copied).", source, target);
            continue;
        }
        if (S_ISDIR(status.st_mode) && exists && !S_ISDIR(existing.st_mode)) {
            fail("Can't copy directory %s into a file %s.", source, target);
            continue;
        }
        print_source(sources[i]);
        if (!make_directories(target)) {
            continue;
        }
        bool into_directory = exists ? S_ISDIR(existing.st_mode) : target[strlen(target) - 1] == '/';
        char *root;
        if (exists && S_ISDIR(existing.st_mode) && realpath(target, resolved)) {
            root = format("%s", resolved);
        } else {
            char *directory = format("%s", target);
            while (strlen(directory) > 1 && directory[strlen(directory) - 1] == '/') {
                directory[strlen(directory) - 1] = 0;
            }
            char *slash = strrchr(directory, '/');
            char *parent = slash ? format("%.*s", (int)MAX(slash - directory, 1), directory) : format(".");
            root = realpath(parent, resolved) ? join(resolved, slash ? slash + 1 : directory) : format("%s", directory);
            free(parent);
            free(directory);
        }
        source_device = status.st_dev;
        copy_root = root;
        copy_root_is_file = false;
        memset(&excluded, 0, sizeof(excluded));
        if (S_ISDIR(status.st_mode)) {
            if (exists) {
                excluded = existing;
            }
            visit(&file_system, source, ".");
        } else {
            char *path = format("./%s", last_component(source));
            if (into_directory) {
                mkdir(root, 0777);
                char *name = format("%s", sources[i]);
                while (strlen(name) > 1 && name[strlen(name) - 1] == '/') {
                    name[strlen(name) - 1] = 0;
                }
                char *directory = root;
                copy_root = root = join(directory, last_component(name));
                free(directory);
                free(name);
            }
            copy_root_is_file = true;
            if (!bom_paths || tfind(path, &bom_paths, compare_strings)) {
                visit(&file_system, source, path);
            }
            free(path);
        }
        free(root);
    }
}

// Archive creation

static struct archive *output;
static const char *output_path;
static void *archived_inodes, *sequester_directories;
static uint32_t last_archived_number;
static off_t written_size;
static bool archive_has_entries, archive_root_is_directory;

static void write_output(const void *data, size_t length) {
    if (length && archive_write_data(output, data, length) < 0) {
        complain("%s: %s", output_path, archive_error_string(output));
        exit(1);
    }
    written_size += length;
}

static uint32_t archived_number(const struct stat *status) {
    if (status->st_nlink < 2 || !S_ISREG(status->st_mode)) {
        return last_archived_number++;
    }
    struct inode *inode = find_inode(&archived_inodes, status->st_dev, status->st_ino);
    if (!inode->archived_number) {
        inode->archived_number = ++last_archived_number;
    }
    return inode->archived_number - 1;
}

static void write_cpio_header(const char *path, const struct stat *status, uint32_t number, uint32_t links, off_t size) {
    char header[77];
    snprintf(header, sizeof(header), "070707%06o%06o%06o%06o%06o%06o%06o%011llo%06zo%011llo", number >> 18 & 0777777,
             number & 0777777, status->st_mode & 0177777, status->st_uid & 0777777, status->st_gid & 0777777,
             MIN(links, 0777777), status->st_rdev & 0777777, MAX(status->st_mtimespec.tv_sec, 0) & 077777777777ll,
             strlen(path) + 1, size);
    write_output(header, sizeof(header) - 1);
    write_output(path, strlen(path) + 1);
}

static void write_contents(const char *path, int fd, off_t offset, off_t size) {
    static char buffer[BUFFER_SIZE];
    while (size) {
        ssize_t length = pread(fd, buffer, (size_t)MIN(size, (off_t)sizeof(buffer)), offset);
        if (length <= 0) {
            fail("%s: %s", path, length ? strerror(errno) : "file changed size while archiving");
            memset(buffer, 0, sizeof(buffer));
            length = (ssize_t)MIN(size, (off_t)sizeof(buffer));
        }
        write_output(buffer, (size_t)length);
        offset += length;
        size -= length;
    }
}

static void write_entry(const char *source, const char *path, const struct stat *status, uint32_t number, const char *link,
                        int fd) {
    if (zip) {
        struct archive_entry *entry = archive_entry_new();
        archive_entry_copy_stat(entry, status);
        archive_entry_copy_pathname(entry, path);
        if (link) {
            archive_entry_copy_symlink(entry, link);
        }
        archive_entry_set_size(entry, fd < 0 ? 0 : status->st_size);
        if (archive_write_header(output, entry) < ARCHIVE_WARN) {
            complain("%s: %s", output_path, archive_error_string(output));
            exit(1);
        }
        archive_entry_free(entry);
        if (fd >= 0) {
            write_contents(source, fd, 0, status->st_size);
        }
        archive_has_entries = true;
    } else if (link) {
        write_cpio_header(path, status, number, status->st_nlink, (off_t)strlen(link));
        write_output(link, strlen(link));
    } else if (fd < 0 || status->st_size < CPIO_SIZE_LIMIT) {
        write_cpio_header(path, status, number, status->st_nlink, fd < 0 ? 0 : status->st_size);
        write_contents(source, fd, 0, fd < 0 ? 0 : status->st_size);
    } else {
        for (off_t offset = 0; offset < status->st_size; offset += CPIO_SEGMENT_SIZE) {
            off_t size = MIN(status->st_size - offset, CPIO_SEGMENT_SIZE);
            write_cpio_header(path, status, offset ? last_archived_number++ : number, 1, size);
            write_contents(source, fd, offset, size);
        }
    }
}

static char *archived_path(const struct item *item) {
    return format("%s", zip ? item->path + 2 : item->path);
}

static void write_sequester_directories(const char *path) {
    for (const char *slash = path; (slash = strchr(slash, '/')); slash++) {
        char *directory = format("%.*s", (int)(slash - path) + 1, path);
        if (tfind(directory, &sequester_directories, compare_strings)) {
            free(directory);
            continue;
        }
        tsearch(directory, &sequester_directories, compare_strings);
        struct stat status = {.st_mode = S_IFDIR | 0775, .st_nlink = 1, .st_uid = getuid(), .st_gid = getgid()};
        status.st_mtimespec.tv_sec = status.st_atimespec.tv_sec = time(NULL);
        write_entry(directory, directory, &status, 0, NULL, -1);
    }
}

static void write_metadata(const struct item *item, uint32_t number) {
    copyfile_flags_t flags = COPYFILE_NOFOLLOW | COPYFILE_XATTR | (acls ? COPYFILE_ACL : 0);
    if (!(resources || attributes) || copyfile(item->source, NULL, NULL, flags | COPYFILE_CHECK) <= 0) {
        return;
    }
    char *temporary = format("%s/ditto.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(temporary);
    struct stat status = item->status, packed;
    if (fd < 0 || copyfile(item->source, temporary, NULL, flags | COPYFILE_PACK) || fstat(fd, &packed)) {
        fail("%s: %s", item->source, strerror(errno));
    } else if (packed.st_size) {
        char *archived = archived_path(item);
        const char *name = last_component(archived);
        char *path = format("%s%.*s._%s", zip && sequester ? SEQUESTER_PREFIX : "", (int)(name - archived), archived, name);
        status.st_mode = S_IFREG | (status.st_mode & 0666);
        status.st_size = packed.st_size;
        status.st_rdev = 0;
        if (zip && sequester) {
            write_sequester_directories(path);
        }
        write_entry(temporary, path, &status, number, NULL, fd);
        free(path);
        free(archived);
    }
    if (fd >= 0) {
        close(fd);
        unlink(temporary);
    }
    free(temporary);
}

static bool enter_archived_directory(const struct item *item) {
    if (zip) {
        if (item->path[1]) {
            char *path = join(item->path + 2, "");
            write_entry(item->source, path, &item->status, 0, NULL, -1);
            free(path);
        }
    } else if (item->path[1] || last_archived_number == 0) {
        write_entry(item->source, item->path, &item->status, last_archived_number++, NULL, -1);
    }
    return true;
}

static void leave_archived_directory(const struct item *item) {
    if (item->path[1] && !(archive_root_is_directory && !strchr(item->path + 2, '/') && keep_parent)) {
        write_metadata(item, zip ? 0 : last_archived_number++);
    }
}

static void archive_item(const struct item *item) {
    bool is_link = S_ISLNK(item->status.st_mode);
    char *path = archived_path(item), link[PATH_MAX] = "";
    struct stat status = item->status;
    int fd = -1;
    print_file("copying %s %s ... \n", is_link ? "symlink" : S_ISREG(status.st_mode) ? "file" : "device", item->path);
    if (is_link) {
        if (readlink(item->source, link, sizeof(link) - 1) < 0) {
            fail("%s: %s", item->source, strerror(errno));
            free(path);
            return;
        }
    } else if (S_ISREG(status.st_mode)) {
        fd = open(item->source, O_RDONLY);
        if (fd < 0) {
            fail("%s: %s", item->source, strerror(errno));
            free(path);
            return;
        }
        enum thinning result = THIN_UNCHANGED;
        if (architecture_count) {
            int thinned = open_temporary();
            result = thinned < 0 ? THIN_FAILED : thin(fd, thinned);
            if (result == THIN_REDUCED) {
                close(fd);
                fd = thinned;
                status.st_size = lseek(fd, 0, SEEK_END);
            } else {
                close(thinned);
            }
        }
        if (!zip && status.st_size >= CPIO_SIZE_LIMIT && !segment) {
            complain("%s:%s: %s", output_path, item->path + 1, strerror(EFBIG));
            result = THIN_EXCLUDED;
        } else if (result == THIN_FAILED) {
            fail("%s: %s", item->source, strerror(errno));
        }
        if (result == THIN_FAILED || result == THIN_EXCLUDED) {
            close(fd);
            free(path);
            return;
        }
    }
    uint32_t number = zip ? 0 : archived_number(&status);
    write_entry(item->source, path, &status, number, is_link ? link : NULL, fd);
    if (fd >= 0) {
        close(fd);
    }
    if (is_link) {
        print_file("linked %s\n", item->path);
    } else {
        print_file("%lld bytes for %s\n", copied_size(item), item->path);
    }
    write_metadata(item, zip || status.st_nlink > 1 ? number : last_archived_number++);
    free(path);
}

static const struct destination archive_destination = {enter_archived_directory, leave_archived_directory, archive_item};

static void create_archive(const char *operand, const char *target) {
    char source[PATH_MAX];
    struct stat status;
    if (!realpath(operand, source) || stat(source, &status)) {
        fail("Cannot get the real path for source '%s'", operand);
        return;
    }
    output = archive_write_new();
    output_path = target;
    if (zip) {
        archive_write_set_format_zip(output);
        if (compression_level) {
            archive_write_set_format_option(output, "zip", "compression-level", compression_level);
        }
    } else {
        archive_write_set_format_raw(output);
        if (gzip) {
            archive_write_add_filter_gzip(output);
        } else if (bzip2) {
            archive_write_add_filter_bzip2(output);
        }
        archive_write_set_bytes_in_last_block(output, 1);
    }
    int fd = STDOUT_FILENO;
    if (strcmp(target, "-")) {
        if (!make_directories(target)) {
            return;
        }
        fd = open(target, O_WRONLY | O_CREAT | O_TRUNC, 0666);
        if (fd < 0) {
            fail("%s: %s", target, strerror(errno));
            return;
        }
        fstat(fd, &excluded);
    }
    if (archive_write_open_fd(output, fd)) {
        fail("%s: %s", target, archive_error_string(output));
        return;
    }
    if (!zip) {
        struct archive_entry *entry = archive_entry_new();
        archive_entry_set_pathname(entry, "data");
        archive_entry_set_filetype(entry, AE_IFREG);
        archive_write_header(output, entry);
        archive_entry_free(entry);
    }
    print_source(operand);
    source_device = status.st_dev;
    archive_root_is_directory = S_ISDIR(status.st_mode);
    char *path = NULL, *directory = format("%.*s", (int)MAX(strrchr(source, '/') - source, 1), source);
    if (!archive_root_is_directory && keep_parent) {
        path = format("./%s/%s", last_component(directory), last_component(source));
    } else if (!archive_root_is_directory || keep_parent) {
        path = format("./%s", last_component(source));
    }
    if (path && !zip) {
        struct item root = {source, ".", status};
        if (!archive_root_is_directory) {
            stat(directory, &root.status);
        }
        enter_archived_directory(&root);
    }
    visit(&archive_destination, source, path ?: ".");
    free(path);
    free(directory);
    if (zip) {
        if (!archive_has_entries) {
            fail("No files for PKZip archive");
            archive_write_free(output);
            unlink(target);
            return;
        }
    } else {
        static const struct stat trailer;
        write_cpio_header("TRAILER!!!", &trailer, last_archived_number, 1, 0);
        // cpio pads an archive to whole blocks.
        static const char padding[512];
        write_output(padding, (size_t)(-written_size & 511));
    }
    if (archive_write_close(output)) {
        fail("%s: %s", target, archive_error_string(output));
    }
    archive_write_free(output);
}

// Extraction

struct pending {
    char *path, *link;
    void *data;
    size_t length;
    struct stat status;
    struct pending *next;
};

static const char *extraction_root;
static bool extraction_root_created, modes_unknown;
static void *extracted_inodes;
static struct pending *pending_directories, *pending_links, *pending_metadata;

static struct pending *defer(struct pending **list, const char *path, const struct stat *status) {
    struct pending *pending = allocate(sizeof(*pending));
    pending->path = format("%s", path);
    pending->status = *status;
    pending->next = *list;
    *list = pending;
    return pending;
}

// Drops empty and "." components, and lets ".." remove the previous component up to the destination.
static char *normalize(const char *path) {
    char *result = allocate(strlen(path) + 1);
    size_t length = 0;
    while (*path) {
        size_t component = strcspn(path, "/");
        if (component == 2 && !strncmp(path, "..", 2)) {
            while (length && result[--length] != '/') {
            }
        } else if (component && !(component == 1 && *path == '.')) {
            if (length) {
                result[length++] = '/';
            }
            memcpy(result + length, path, component);
            length += component;
        }
        path += component;
        path += strspn(path, "/");
    }
    result[length] = 0;
    return result;
}

static bool is_metadata(const char *path) {
    const char *name = last_component(path);
    return !strncmp(name, "._", 2) && name[2];
}

static char *metadata_owner(const char *path) {
    if (!strncmp(path, SEQUESTER_PREFIX, strlen(SEQUESTER_PREFIX))) {
        path += strlen(SEQUESTER_PREFIX);
    }
    const char *name = last_component(path);
    return format("%s/%.*s%s", extraction_root, (int)(name - path), path, name + 2);
}

static void set_status(const char *path, const struct stat *status) {
    struct timespec times[] = {status->st_mtimespec, status->st_mtimespec};
    if (!geteuid()) {
        lchown(path, status->st_uid, status->st_gid);
    }
    lchmod(path, status->st_mode & (geteuid() ? 01777 : 07777));
    utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW);
}

static void apply_metadata(const char *owner, const void *data, size_t length) {
    if (length < 4 || OSReadBigInt32(data, 0) != 0x00051607) {
        if (zip) {
            complain("%s: %s", owner, strerror(EINVAL));
        }
        return;
    }
    char *temporary = format("%s/ditto.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(temporary);
    struct stat status;
    if (lstat(owner, &status) || fd < 0 || write(fd, data, length) != (ssize_t)length) {
        fail("%s: %s", owner, strerror(errno));
    } else {
        copyfile_flags_t flags = COPYFILE_UNPACK | COPYFILE_NOFOLLOW | COPYFILE_XATTR | (acls ? COPYFILE_ACL : 0);
        if (!S_ISLNK(status.st_mode)) {
            chmod(owner, 0700);
        }
        if (copyfile(temporary, owner, NULL, flags) && errno != ENOTSUP) {
            complain("%s: %s", owner, strerror(errno));
        }
        set_status(owner, &status);
    }
    if (fd >= 0) {
        close(fd);
        unlink(temporary);
    }
    free(temporary);
}

static bool make_parents(const char *path) {
    char *copy = format("%s", path);
    for (char *slash = copy + strlen(extraction_root) + 1; (slash = strchr(slash, '/')); *slash++ = '/') {
        struct stat status;
        *slash = 0;
        if (mkdir(copy, 0777) && (lstat(copy, &status) || !S_ISDIR(status.st_mode))) {
            complain("%s: %s", copy, strerror(ENOTDIR));
            free(copy);
            return false;
        }
    }
    free(copy);
    return true;
}

static void *read_data(struct archive *input, size_t *length) {
    char *data = NULL, buffer[16384];
    *length = 0;
    for (la_ssize_t count; (count = archive_read_data(input, buffer, sizeof(buffer))) > 0; *length += (size_t)count) {
        data = realloc(data, *length + (size_t)count);
        if (!data) {
            complain("%s", strerror(errno));
            exit(1);
        }
        memcpy(data + *length, buffer, (size_t)count);
    }
    return data;
}

static bool write_data(struct archive *input, const char *path, int fd) {
    const void *data;
    size_t length;
    la_int64_t offset, start = lseek(fd, 0, SEEK_END);
    int result;
    while ((result = archive_read_data_block(input, &data, &length, &offset)) == ARCHIVE_OK) {
        for (size_t written = 0; written < length;) {
            ssize_t count = pwrite(fd, (const char *)data + written, length - written, start + offset + (off_t)written);
            if (count < 0) {
                fail("%s: %s", path, strerror(errno));
                return false;
            }
            written += (size_t)count;
        }
    }
    if (result != ARCHIVE_EOF) {
        fail("%s: %s", path, archive_error_string(input));
        return false;
    }
    return true;
}

static void extract_file(struct archive *input, struct archive_entry *entry, const char *path, const struct stat *status) {
    static char *last_path;
    struct inode *inode = NULL;
    // Consecutive members with the same path are the segments of one file.
    bool continues = segment && last_path && !strcmp(last_path, path);
    if (!zip && status->st_nlink > 1) {
        inode = find_inode(&extracted_inodes, status->st_dev, status->st_ino);
    }
    if (!continues) {
        free(last_path);
        last_path = format("%s", path);
        if (unlink(path) && errno != ENOENT) {
            fail("%s: %s", path, strerror(errno));
            return;
        }
    }
    int fd;
    if (inode && inode->path && !link(inode->path, path)) {
        if (!archive_entry_size(entry)) {
            return;
        }
        chmod(path, 0600);
        fd = open(path, O_WRONLY | O_TRUNC);
    } else {
        fd = open(path, O_WRONLY | O_CREAT | (continues ? 0 : O_EXCL), 0600);
    }
    if (fd < 0) {
        fail("%s: %s", path, strerror(errno));
        return;
    }
    if (write_data(input, path, fd) && inode && !inode->path) {
        inode->path = format("%s", path);
    }
    close(fd);
    set_status(path, status);
}

static void extract_entry(struct archive *input, struct archive_entry *entry) {
    const char *name = archive_entry_pathname(entry);
    char *relative = normalize(name), *path = join(extraction_root, relative);
    struct stat status = *archive_entry_stat(entry), existing;
    bool is_directory = S_ISDIR(status.st_mode), is_link = S_ISLNK(status.st_mode);
    if (modes_unknown) {
        status.st_mode &= ~022;
    }
    if (!*relative) {
        if (extraction_root_created) {
            chmod(extraction_root, status.st_mode & 0777);
        }
    } else if (is_directory) {
        if ((resources || attributes) && zip &&
            (!strcmp(relative, SEQUESTER_DIRECTORY) || !strncmp(relative, SEQUESTER_PREFIX, strlen(SEQUESTER_PREFIX)))) {
        } else if (!make_parents(path)) {
        } else if (!mkdir(path, 0700)) {
            defer(&pending_directories, path, &status);
        } else if (lstat(path, &existing) || !S_ISDIR(existing.st_mode)) {
            complain("%s: %s", path, strerror(ENOTDIR));
        }
    } else if (is_link) {
        print_file("copying %s %s ... \n", zip ? "file" : "symlink", name);
        if (make_parents(path)) {
            const char *link = archive_entry_symlink(entry) ?: "";
            defer(&pending_links, path, &status)->link = format("%s", link);
            if (zip) {
                print_file("%zu bytes for %s\n", strlen(link), name);
            } else {
                pending_links->data = format("%s", name);
            }
        }
    } else if (S_ISREG(status.st_mode) && (resources || attributes) && is_metadata(relative)) {
        size_t length;
        print_file("copying file %s ... \n", name);
        void *data = read_data(input, &length);
        char *owner = metadata_owner(relative);
        if (!lstat(owner, &existing) && !S_ISLNK(existing.st_mode)) {
            apply_metadata(owner, data, length);
            free(data);
        } else {
            struct pending *metadata = defer(&pending_metadata, owner, &status);
            metadata->data = data;
            metadata->length = length;
        }
        free(owner);
        print_file("%zu bytes for %s__\n", length, name);
    } else if (S_ISREG(status.st_mode)) {
        print_file("copying file %s ... \n", name);
        if (make_parents(path)) {
            extract_file(input, entry, path, &status);
            print_file("%lld bytes for %s\n", (long long)status.st_size, name);
        }
    } else if (S_ISBLK(status.st_mode) || S_ISCHR(status.st_mode)) {
        print_file("copying device %s ... \n", name);
        if (make_parents(path)) {
            unlink(path);
            if (mknod(path, status.st_mode, archive_entry_rdev(entry))) {
                fail("%s: %s", path, strerror(errno));
            }
        }
    }
    free(path);
    free(relative);
}

static void finish_extraction(void) {
    for (struct pending *link = pending_links; link; link = link->next) {
        if ((unlink(link->path) && errno != ENOENT) || symlink(link->link, link->path)) {
            fail("%s: %s", link->path, strerror(errno));
        } else {
            set_status(link->path, &link->status);
            if (link->data) {
                print_file("linked %s\n", (char *)link->data);
            }
        }
    }
    struct stat status;
    for (struct pending *metadata = pending_metadata; metadata; metadata = metadata->next) {
        if (!lstat(metadata->path, &status)) {
            apply_metadata(metadata->path, metadata->data, metadata->length);
        }
    }
    for (struct pending *directory = pending_directories; directory; directory = directory->next) {
        set_status(directory->path, &directory->status);
    }
    pending_links = pending_metadata = pending_directories = NULL;
    extracted_inodes = NULL;
}

static const char *read_password(struct archive *, void *context) {
    static char password[1024];
    static bool asked;
    char *prompt = format("Please enter the password for file %s: ", (const char *)context);
    char *result = asked ? NULL : readpassphrase(prompt, password, sizeof(password), 0);
    asked = true;
    free(prompt);
    return result;
}

static void extract_archive(const char *source) {
    bool is_input = !strcmp(source, "-");
    int fd = is_input ? STDIN_FILENO : open(source, O_RDONLY);
    struct stat status;
    if (fd < 0 || fstat(fd, &status)) {
        fail("%s: %s", source, strerror(errno));
        return;
    }
    if (S_ISDIR(status.st_mode)) {
        fail("%s: %s", source, strerror(EISDIR));
        close(fd);
        return;
    }
    print_source(source);
    if (mkdir(extraction_root, 0777)) {
        if (stat(extraction_root, &status) || !S_ISDIR(status.st_mode)) {
            fail("%s: %s", extraction_root, strerror(ENOTDIR));
            return;
        }
    } else {
        extraction_root_created = true;
    }
    // The modes are in the central directory of a PKZip archive, which is out of reach in a stream.
    modes_unknown = zip && lseek(fd, 0, SEEK_CUR) < 0;
    struct archive *input = archive_read_new();
    archive_read_support_filter_all(input);
    if (zip) {
        archive_read_support_format_zip(input);
        archive_read_set_options(input, "zip:!mac-ext");
        if (ask_password) {
            archive_read_set_passphrase_callback(input, (void *)source, read_password);
        }
    } else {
        archive_read_support_format_cpio(input);
    }
    struct archive_entry *entry;
    int result = archive_read_open_fd(input, fd, BUFFER_SIZE);
    bool started = false;
    while (result >= ARCHIVE_WARN && (result = archive_read_next_header(input, &entry)) >= ARCHIVE_WARN &&
           result != ARCHIVE_EOF) {
        started = true;
        if (archive_entry_is_encrypted(entry) && !ask_password) {
            fail("No password was provided and the client did not provide a callback for retrieving the PKZip encryption key");
            break;
        }
        extract_entry(input, entry);
    }
    if (result < ARCHIVE_WARN) {
        if (!started) {
            fail("%s", zip ? "Couldn't read PKZip signature" : "cpio read error: bad file format");
        } else if (zip) {
            fail("%s", archive_error_string(input));
        } else {
            fail("cpio read error: %s", archive_error_string(input));
        }
    }
    archive_read_free(input);
    if (!is_input) {
        close(fd);
    }
    finish_extraction();
}

// Options

static bool parse_boolean(int option, bool enabled) {
    return option < 0 ? enabled : option;
}

int main(int argc, char **argv) {
    // This runs in the C locale, where libarchive passes the names of the entries through. In a UTF-8 one it decomposes
    // those that are marked as UTF-8.
    // The options that ditto accepted with one dash before getopt_long(3).
    static const char *const legacy_options[] = {"-arch",         "-lang",          "-bom",
                                                 "-outBom",       "-keepBinariesList", "-keepBinariesPattern",
                                                 "-keepBinaries", "-bomThin",       "-rsrc"};
    for (int i = 1; i < argc && strcmp(argv[i], "--"); i++) {
        for (size_t j = 0; j < sizeof(legacy_options) / sizeof(*legacy_options); j++) {
            if (!strcmp(argv[i], legacy_options[j])) {
                argv[i] = format("-%s", argv[i]);
            }
        }
        if (!strcmp(argv[i], "-rsrcFork")) {
            argv[i] = "--rsrc";
        }
    }
    int resources_option = -1, attributes_option = -1, quarantine_option = -1, acls_option = -1;
    enum {
        ARCH = 256,
        BOM,
        OUT_BOM,
        LEVEL,
        KEEP_LIST,
        KEEP_PATTERN,
        COPIER_OPTION,
        IGNORED,
    };
    int flag = 0, keep_parent_option = 0, sequester_option = 0, segment_option = 0, password_option = 0;
    int non_atomic_option = 0, clone_option = 1, keep_binaries_option = 0;
    const struct option long_options[] = {
        {"help", no_argument, NULL, 'h'},
        {"keepParent", no_argument, &keep_parent_option, 1},
        {"arch", required_argument, NULL, ARCH},
        {"lang", required_argument, NULL, IGNORED},
        {"bom", required_argument, NULL, BOM},
        {"outBom", required_argument, NULL, OUT_BOM},
        {"rsrc", no_argument, &resources_option, 1},
        {"norsrc", no_argument, &resources_option, 0},
        {"extattr", no_argument, &attributes_option, 1},
        {"noextattr", no_argument, &attributes_option, 0},
        {"qtn", no_argument, &quarantine_option, 1},
        {"noqtn", no_argument, &quarantine_option, 0},
        {"acl", no_argument, &acls_option, 1},
        {"noacl", no_argument, &acls_option, 0},
        {"hfsCompression", no_argument, &flag, 0},
        {"nohfsCompression", no_argument, &flag, 0},
        {"preserveHFSCompression", no_argument, &flag, 0},
        {"nopreserveHFSCompression", no_argument, &flag, 0},
        {"sequesterRsrc", no_argument, &sequester_option, 1},
        {"zlibCompressionLevel", required_argument, NULL, LEVEL},
        {"nocache", no_argument, &flag, 0},
        {"password", no_argument, &password_option, 1},
        {"nonAtomicCopies", no_argument, &non_atomic_option, 1},
        {"segmentLargeFiles", no_argument, &segment_option, 1},
        {"persistRootless", no_argument, &flag, 0},
        {"nopersistRootless", no_argument, &flag, 0},
        {"keepBinaries", no_argument, &keep_binaries_option, 1},
        {"keepBinariesList", required_argument, NULL, KEEP_LIST},
        {"keepBinariesPattern", required_argument, NULL, KEEP_PATTERN},
        {"options", required_argument, NULL, COPIER_OPTION},
        {"clone", no_argument, &clone_option, 1},
        {"noclone", no_argument, &clone_option, 0},
        {NULL, 0, NULL, 0},
    };
    const char *pattern = getenv("DITTOKEEPBINARIESPATTERN");
    for (int option; (option = getopt_long(argc, argv, "hcjxzkVvX", long_options, NULL)) != -1;) {
        switch (option) {
        case 0:
        case IGNORED:
            break;
        case 'c':
            create = true;
            break;
        case 'j':
            bzip2 = true;
            break;
        case 'x':
            extract = true;
            break;
        case 'z':
            gzip = true;
            break;
        case 'k':
            zip = true;
            break;
        case 'V':
            verbose_files = true;
            break;
        case 'v':
            verbose_sources = true;
            break;
        case 'X':
            one_device = true;
            break;
        case ARCH:
            add_architecture(optarg);
            break;
        case BOM:
            bom = optarg;
            break;
        case OUT_BOM:
            output_bom = optarg;
            break;
        case LEVEL:
            compression_level = optarg;
            break;
        case KEEP_LIST:
            keep_binaries_list = optarg;
            break;
        case KEEP_PATTERN:
            pattern = optarg;
            break;
        case COPIER_OPTION:
            if (!strchr(optarg, '=')) {
                fprintf(stderr, "I expect options in the form of key=value: %s\n", optarg);
                return 1;
            }
            break;
        case 'h':
            fputs(USAGE, stderr);
            fputs(options_help, stderr);
            return 1;
        default:
            fputs(USAGE, stderr);
            return 1;
        }
    }
    keep_parent = keep_parent_option;
    sequester = sequester_option;
    segment = segment_option;
    ask_password = password_option;
    atomic_copies = !non_atomic_option;
    clone_files = clone_option;
    keep_binaries = keep_binaries_option;
    bool preserve = !getenv("DITTONORSRC") && resources_option != 0;
    resources = parse_boolean(resources_option, preserve);
    attributes = parse_boolean(attributes_option, preserve);
    quarantine = parse_boolean(quarantine_option, preserve);
    acls = parse_boolean(acls_option, preserve);
    if (pattern) {
        keep_binaries_pattern = allocate(sizeof(*keep_binaries_pattern));
        int error = regcomp(keep_binaries_pattern, pattern, REG_EXTENDED | REG_NOSUB);
        if (error) {
            char message[256];
            regerror(error, keep_binaries_pattern, message, sizeof(message));
            fail_usage("%s: %s", pattern, message);
        }
    }
    int operands = argc - optind;
    if (!operands) {
        fputs(USAGE, stderr);
        fputs(options_help, stderr);
        return 1;
    }
    if (operands < 2) {
        fail_usage("No destination");
    }
    if (create && operands > 2) {
        fail_usage("Can't archive multiple sources");
    }
    if (!create && !extract) {
        if (gzip || bzip2 || zip) {
            fail_usage("-%c requires -x or -c", gzip ? 'z' : bzip2 ? 'j' : 'k');
        }
    }
    if (keep_parent && !create) {
        fail_usage("--keepParent only works with -c");
    }
    if (zip && (gzip || bzip2)) {
        fail_usage("-%c is only for cpio archives", gzip ? 'z' : 'j');
    }
    if (sequester && !zip) {
        fail_usage("--sequesterRsrc is only for PKZip archives");
    }
    if (segment && !create && !extract) {
        fail_usage("--segmentLargeFiles is only for cpio archives");
    }
    if (compression_level && create && zip) {
        char *end;
        long level = strtol(compression_level, &end, 10);
        if (!*compression_level || *end) {
            complain("Invalid zlib compression level argument: %s", compression_level);
            return 1;
        }
        if (level > 9 || level < -1) {
            complain("Invalid zlib compression level: %ld", level);
            return 1;
        }
        if (level < 0) {
            compression_level = NULL;
        }
    }
    if (bom && !read_bom()) {
        return exit_code;
    }
    char **sources = argv + optind;
    const char *target = argv[argc - 1];
    if (extract) {
        size_t length = strlen(target);
        while (length > 1 && target[length - 1] == '/') {
            length--;
        }
        extraction_root = format("%.*s", (int)length, target);
        if (make_directories(extraction_root)) {
            for (int i = 0; i < operands - 1; i++) {
                extract_archive(sources[i]);
            }
        }
    } else if (create) {
        create_archive(sources[0], target);
    } else {
        copy(sources, operands - 1, target);
    }
    return exit_code;
}
