#import "disk.h"
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#ifndef __APPLE_API_PRIVATE
#define __APPLE_API_PRIVATE
#endif
#define KERNEL
#include "UCStringCompareData.h"
#undef KERNEL

enum {
    BLOCK_SIZE = 4096,
    FIRST_FILE = 16,
    CATALOG_NODE = 8192,
    EXTENTS_NODE = 4096,
    ATTRIBUTES_NODE = 8192,
    // The kernel keeps larger attributes of a file system with these nodes in extents.
    INLINE_ATTRIBUTE = 3802,
    FORK_SIZE = 80,
};

@interface HFSRecord : NSObject {
@public
    NSMutableData *key;
    NSMutableData *value;
}
@end

@implementation HFSRecord
@end

@interface HFSItem : NSObject {
@public
    NSString *path;
    NSData *name;
    NSData *link;
    NSMutableDictionary<NSString *, NSData *> *attributes;
    HFSItem *parent;
    // The file that a hard link refers to, and the links of such a file.
    HFSItem *target;
    NSMutableArray<HFSItem *> *links;
    HFSRecord *record;
    struct stat info;
    uint32_t identifier, children, folders;
    uint64_t dataSize, resourceSize;
    uint32_t dataBlock, resourceBlock;
    bool excluded;
}
@end

@implementation HFSItem
@end

static uint32_t blocks_of(uint64_t size) { return (uint32_t)((size + BLOCK_SIZE - 1) / BLOCK_SIZE); }

static NSData *hfs_string(const char *text, size_t length) {
    NSString *string = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    if (!string) {
        return nil;
    }
    // The representation is decomposed in the way of HFS+.
    string = [NSString stringWithUTF8String:string.fileSystemRepresentation];
    string = [string stringByReplacingOccurrencesOfString:@":" withString:@"/"];
    return string.length <= 255 ? [string dataUsingEncoding:NSUTF16BigEndianStringEncoding] : nil;
}

// Returns 0 for what the comparison ignores.
static uint16_t fold(uint16_t character) {
    if (character < 256) {
        return gLatinCaseFold[character];
    }
    uint16_t page = gLowerCaseTable[character >> 8];
    return page ? gLowerCaseTable[page + (character & 0xff)] : character;
}

static int compare_folded(const uint8_t *a, size_t left, const uint8_t *b, size_t right) {
    for (;;) {
        uint16_t c = 0, d = 0;
        for (; left && !c; --left, a += 2) {
            c = fold(get16(a, 0));
        }
        for (; right && !d; --right, b += 2) {
            d = fold(get16(b, 0));
        }
        if (c != d) {
            return c < d ? -1 : 1;
        }
        if (!c) {
            return 0;
        }
    }
}

static int compare_exact(const uint8_t *a, size_t left, const uint8_t *b, size_t right) {
    int result = memcmp(a, b, MIN(left, right) * 2);
    return result ?: (left > right) - (left < right);
}

static int compare_catalog(HFSRecord *a, HFSRecord *b, bool sensitive) {
    const uint8_t *left = a->key.bytes, *right = b->key.bytes;
    uint32_t parent = get32(left, 2), other = get32(right, 2);
    if (parent != other) {
        return parent < other ? -1 : 1;
    }
    return (sensitive ? compare_exact : compare_folded)(left + 8, get16(left, 6), right + 8, get16(right, 6));
}

static int compare_attributes(HFSRecord *a, HFSRecord *b) {
    const uint8_t *left = a->key.bytes, *right = b->key.bytes;
    uint32_t file = get32(left, 4), other = get32(right, 4);
    if (file != other) {
        return file < other ? -1 : 1;
    }
    return compare_exact(left + 14, get16(left, 12), right + 14, get16(right, 12));
}

typedef struct {
    uint32_t node_size;
    uint32_t attributes;
    uint16_t max_key;
    uint8_t compare;
} tree_format;

// Packs records of (key, value) data into nodes and returns the nodes as arrays of ranges.
static NSArray<NSValue *> *pack(NSArray<HFSRecord *> *records, uint32_t nodeSize) {
    NSMutableArray *nodes = [NSMutableArray array];
    NSUInteger first = 0;
    size_t used = 14 + 2;
    for (NSUInteger i = 0; i < records.count; ++i) {
        size_t size = records[i]->key.length + records[i]->value.length + 2;
        if (used + size > nodeSize) {
            [nodes addObject:[NSValue valueWithRange:NSMakeRange(first, i - first)]];
            first = i;
            used = 14 + 2;
        }
        used += size;
    }
    if (records.count > first) {
        [nodes addObject:[NSValue valueWithRange:NSMakeRange(first, records.count - first)]];
    }
    return nodes;
}

static void write_node(uint8_t *node, uint32_t size, int8_t kind, uint8_t height, NSArray<HFSRecord *> *records) {
    node[8] = (uint8_t)kind;
    node[9] = height;
    put16(node, 10, (uint16_t)records.count);
    size_t offset = 14, index = 1;
    for (HFSRecord *record in records) {
        put16(node, size - 2 * index++, (uint16_t)offset);
        memcpy(node + offset, record->key.bytes, record->key.length);
        offset += record->key.length;
        memcpy(node + offset, record->value.bytes, record->value.length);
        offset += record->value.length;
    }
    put16(node, size - 2 * index, (uint16_t)offset);
}

// A B-tree file with the sorted `records`, of at least `minimum` bytes.
static NSData *tree_file(NSArray<HFSRecord *> *records, tree_format format, uint64_t minimum) {
    uint32_t size = format.node_size;
    NSMutableArray<NSArray<NSArray<HFSRecord *> *> *> *levels = [NSMutableArray array];
    uint32_t used = 1;
    for (NSArray<HFSRecord *> *level = records; level.count;) {
        NSMutableArray *nodes = [NSMutableArray array], *index = [NSMutableArray array];
        for (NSValue *range in pack(level, size)) {
            NSArray<HFSRecord *> *items = [level subarrayWithRange:range.rangeValue];
            [nodes addObject:items];
            HFSRecord *pointer = [HFSRecord new];
            pointer->key = items.firstObject->key;
            pointer->value = [NSMutableData dataWithLength:4];
            [index addObject:pointer];
        }
        [levels addObject:nodes];
        used += (uint32_t)nodes.count;
        if (nodes.count == 1) {
            break;
        }
        level = index;
    }
    const uint32_t headerBits = (size - 256) * 8, mapBits = (size - 20) * 8;
    uint32_t total = (uint32_t)MAX((minimum + size - 1) / size, used), maps = 0;
    for (;;) {
        total = MAX(total, used + maps);
        uint32_t needed = total > headerBits ? (total - headerBits + mapBits - 1) / mapBits : 0;
        if (needed <= maps) {
            break;
        }
        maps = needed;
    }
    // The file consists of whole blocks and nodes.
    uint32_t unit = MAX(size, BLOCK_SIZE) / size;
    total = (total + unit - 1) / unit * unit;
    NSMutableData *file = [NSMutableData dataWithLength:(size_t)total * size];
    uint8_t *bytes = file.mutableBytes;
    uint32_t next = 1 + maps, firstLeaf = 0, lastLeaf = 0, root = 0;
    NSMutableArray<HFSRecord *> *pointers = nil;
    for (NSUInteger depth = 0; depth < levels.count; ++depth) {
        NSMutableArray<HFSRecord *> *parents = [NSMutableArray array];
        NSArray<NSArray<HFSRecord *> *> *nodes = levels[depth];
        NSUInteger position = 0;
        for (NSUInteger i = 0; i < nodes.count; ++i) {
            uint32_t number = next + (uint32_t)i;
            uint8_t *node = bytes + (size_t)number * size;
            NSArray<HFSRecord *> *items = nodes[i];
            if (depth) {
                items = [pointers subarrayWithRange:NSMakeRange(position, items.count)];
                position += items.count;
            }
            write_node(node, size, depth ? 0 : -1, (uint8_t)(depth + 1), items);
            put32(node, 0, i + 1 < nodes.count ? number + 1 : 0);
            put32(node, 4, i ? number - 1 : 0);
            HFSRecord *pointer = [HFSRecord new];
            pointer->key = items.firstObject->key;
            pointer->value = [NSMutableData dataWithLength:4];
            put32(pointer->value.mutableBytes, 0, number);
            [parents addObject:pointer];
        }
        if (!depth) {
            firstLeaf = next;
            lastLeaf = next + (uint32_t)nodes.count - 1;
        }
        next += nodes.count;
        root = next - 1;
        pointers = parents;
    }
    put32(bytes, 0, maps ? 1 : 0);
    bytes[8] = 1;
    put16(bytes, 10, 3);
    uint8_t *header = bytes + 14;
    put16(header, 0, (uint16_t)levels.count);
    put32(header, 2, root);
    put32(header, 6, (uint32_t)records.count);
    put32(header, 10, firstLeaf);
    put32(header, 14, lastLeaf);
    put16(header, 18, (uint16_t)size);
    put16(header, 20, format.max_key);
    put32(header, 22, total);
    put32(header, 26, total - next);
    put32(header, 32, total * size);
    header[37] = format.compare;
    put32(header, 38, format.attributes);
    static const uint16_t offsets[] = {14, 120, 248};
    for (int i = 0; i < 3; ++i) {
        put16(bytes, size - 2 * (i + 1), offsets[i]);
    }
    put16(bytes, size - 8, (uint16_t)(size - 8));
    for (uint32_t i = 0; i < maps; ++i) {
        uint8_t *node = bytes + (size_t)(i + 1) * size;
        put32(node, 0, i + 1 < maps ? i + 2 : 0);
        node[8] = 2;
        put16(node, 10, 1);
        put16(node, size - 2, 14);
        put16(node, size - 4, (uint16_t)(size - 6));
    }
    for (uint32_t i = 0; i < next; ++i) {
        uint8_t *map = bytes + 248;
        uint32_t bit = i;
        if (i >= headerBits) {
            bit = (i - headerBits) % mapBits;
            map = bytes + (size_t)((i - headerBits) / mapBits + 1) * size + 14;
        }
        map[bit / 8] |= 0x80 >> (bit % 8);
    }
    return file;
}

static uint32_t hfs_time(struct timespec time) {
    int64_t value = (int64_t)time.tv_sec + 2082844800;
    return value < 0 ? 0 : (uint32_t)MIN(value, UINT32_MAX);
}

static void put_fork(uint8_t *fork, uint64_t size, uint32_t clump, uint32_t block) {
    put64(fork, 0, size);
    put32(fork, 8, clump);
    put32(fork, 12, blocks_of(size));
    if (size) {
        put32(fork, 16, block);
        put32(fork, 20, blocks_of(size));
    }
}

static HFSRecord *catalog_record(uint32_t parent, NSData *name, size_t size) {
    HFSRecord *record = [HFSRecord new];
    record->key = [NSMutableData dataWithLength:8 + name.length];
    uint8_t *key = record->key.mutableBytes;
    put16(key, 0, (uint16_t)(6 + name.length));
    put32(key, 2, parent);
    put16(key, 6, (uint16_t)(name.length / 2));
    memcpy(key + 8, name.bytes, name.length);
    record->value = [NSMutableData dataWithLength:size];
    return record;
}

static HFSRecord *thread_record(uint32_t identifier, uint32_t parent, NSData *name, bool folder) {
    HFSRecord *record = catalog_record(identifier, NSData.data, 10 + name.length);
    uint8_t *value = record->value.mutableBytes;
    put16(value, 0, folder ? 3 : 4);
    put32(value, 4, parent);
    put16(value, 8, (uint16_t)(name.length / 2));
    memcpy(value + 10, name.bytes, name.length);
    return record;
}

static HFSRecord *attribute_record(uint32_t identifier, NSData *name, NSData *data) {
    HFSRecord *record = [HFSRecord new];
    record->key = [NSMutableData dataWithLength:14 + name.length];
    uint8_t *key = record->key.mutableBytes;
    put16(key, 0, (uint16_t)(12 + name.length));
    put32(key, 4, identifier);
    put16(key, 12, (uint16_t)(name.length / 2));
    memcpy(key + 14, name.bytes, name.length);
    if (data.length > INLINE_ATTRIBUTE) {
        record->value = [NSMutableData dataWithLength:8 + FORK_SIZE];
        put32(record->value.mutableBytes, 0, 0x20);
        return record;
    }
    record->value = [NSMutableData dataWithLength:16 + ((data.length + 1) & ~1ul)];
    uint8_t *value = record->value.mutableBytes;
    put32(value, 0, 0x10);
    put32(value, 12, (uint32_t)data.length);
    memcpy(value + 16, data.bytes, data.length);
    return record;
}

static bool read_attributes(HFSItem *item, NSError **error) {
    const char *path = item->path.fileSystemRepresentation;
    ssize_t size = listxattr(path, NULL, 0, XATTR_NOFOLLOW);
    if (size <= 0) {
        return true;
    }
    NSMutableData *names = [NSMutableData dataWithLength:(size_t)size];
    size = listxattr(path, names.mutableBytes, names.length, XATTR_NOFOLLOW);
    const char *name = names.bytes, *end = name + MAX(size, 0);
    item->attributes = [NSMutableDictionary dictionary];
    for (; name < end; name += strlen(name) + 1) {
        if (!strncmp(name, "com.apple.system.", 17)) {
            continue;
        }
        ssize_t length = getxattr(path, name, NULL, 0, 0, XATTR_NOFOLLOW);
        if (length >= 0 && !strcmp(name, XATTR_RESOURCEFORK_NAME)) {
            item->resourceSize = (uint64_t)length;
            continue;
        }
        NSMutableData *value = [NSMutableData dataWithLength:(size_t)MAX(length, 0)];
        if (length < 0 || (length && getxattr(path, name, value.mutableBytes, value.length, 0, XATTR_NOFOLLOW) < 0)) {
            if (errno == ENOATTR) {
                continue;
            }
            fail(error, errno);
            return false;
        }
        item->attributes[@(name)] = value;
    }
    return true;
}

@interface HFSBuilder : NSObject {
@public
    FileSystem *system;
    build_options options;
    NSMutableArray<HFSItem *> *items;
    HFSItem *root, *metadata;
    uint32_t nextIdentifier, now;
    int fd;
    uint64_t nextBlock;
}
@end

@implementation HFSBuilder

- (void)add:(HFSItem *)item to:(HFSItem *)parent {
    item->parent = parent;
    item->identifier = nextIdentifier++;
    ++parent->children;
    parent->folders += S_ISDIR(item->info.st_mode) != 0;
    [items addObject:item];
}

- (HFSItem *)metadataFolder {
    if (!metadata) {
        metadata = [HFSItem new];
        // The name starts with four characters U+0000.
        NSMutableData *name = [NSMutableData dataWithLength:8];
        [name appendData:[@"HFS+ Private Data" dataUsingEncoding:NSUTF16BigEndianStringEncoding]];
        metadata->name = name;
        metadata->info.st_mode = S_IFDIR | 0777;
        metadata->attributes = [NSMutableDictionary dictionary];
        [self add:metadata to:root];
    }
    return metadata;
}

- (bool)scan:(NSString *)folder error:(NSError **)error {
    char *paths[] = {(char *)folder.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (!stream) {
        fail(error, errno);
        return false;
    }
    NSMutableDictionary<NSString *, HFSItem *> *files = [NSMutableDictionary dictionary];
    NSMutableArray<HFSItem *> *parents = [NSMutableArray array];
    int code = 0;
    FTSENT *entry;
    while (errno = 0, !code && (entry = fts_read(stream))) {
        if (entry->fts_info == FTS_DP) {
            [parents removeLastObject];
            continue;
        }
        if (system.journaled && entry->fts_level == 1 &&
            (!strcmp(entry->fts_name, ".journal") || !strcmp(entry->fts_name, ".journal_info_block"))) {
            if (entry->fts_info == FTS_D) {
                fts_set(stream, entry, FTS_SKIP);
            }
            continue;
        }
        bool folderEntry = entry->fts_info == FTS_D, failed = false;
        if (entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS) {
            code = entry->fts_errno;
            failed = true;
        } else if (S_ISREG(entry->fts_statp->st_mode) && faccessat(AT_FDCWD, entry->fts_accpath, R_OK, AT_EACCESS)) {
            code = errno;
            failed = true;
        }
        if (failed) {
            if (options.skip_unreadable && entry->fts_level) {
                code = 0;
                if (entry->fts_info == FTS_DNR) {
                    fts_set(stream, entry, FTS_SKIP);
                }
                continue;
            }
            break;
        }
        HFSItem *item = [HFSItem new];
        item->path = @(entry->fts_path);
        item->info = *entry->fts_statp;
        if (!read_attributes(item, error)) {
            fts_close(stream);
            return false;
        }
        if (S_ISREG(item->info.st_mode)) {
            item->dataSize = (uint64_t)item->info.st_size;
        } else if (S_ISLNK(item->info.st_mode)) {
            char target[PATH_MAX];
            ssize_t length = readlink(entry->fts_path, target, sizeof(target));
            if (length < 0) {
                code = errno;
                break;
            }
            item->link = [NSData dataWithBytes:target length:(size_t)length];
            item->dataSize = (uint64_t)length;
        }
        if (entry->fts_level == FTS_ROOTLEVEL) {
            if (!folderEntry) {
                code = ENOTDIR;
                break;
            }
            item->name = root->name;
            root = item;
            root->identifier = 2;
            [items replaceObjectAtIndex:0 withObject:root];
            [parents addObject:root];
            continue;
        }
        item->name = hfs_string(entry->fts_name, entry->fts_namelen);
        if (!item->name) {
            code = EILSEQ;
            break;
        }
        [self add:item to:parents.lastObject];
        if (options.copied) {
            options.copied(item->path);
        }
        if (folderEntry) {
            [parents addObject:item];
        } else if (S_ISREG(item->info.st_mode) && item->info.st_nlink > 1) {
            NSString *key = [NSString stringWithFormat:@"%d:%llu", item->info.st_dev, item->info.st_ino];
            HFSItem *first = files[key];
            if (!first) {
                files[key] = item;
                continue;
            }
            if (!first->target) {
                HFSItem *file = [HFSItem new];
                file->path = first->path;
                file->info = first->info;
                file->attributes = first->attributes;
                file->dataSize = first->dataSize;
                file->resourceSize = first->resourceSize;
                [self add:file to:self.metadataFolder];
                file->name = [[NSString stringWithFormat:@"iNode%u", file->identifier]
                    dataUsingEncoding:NSUTF16BigEndianStringEncoding];
                file->links = [NSMutableArray arrayWithObject:first];
                first->target = file;
            }
            item->target = first->target;
            [item->target->links addObject:item];
        }
    }
    if (!code && !entry && errno) {
        code = errno;
    }
    fts_close(stream);
    if (code) {
        fail(error, code);
    }
    return !code;
}

- (void)fill:(HFSItem *)item {
    bool folder = S_ISDIR(item->info.st_mode), symlink = S_ISLNK(item->info.st_mode);
    uint8_t *value = item->record->value.mutableBytes;
    NSData *finder = item->attributes[@XATTR_FINDERINFO_NAME];
    if (item->target) {
        NSUInteger index = [item->target->links indexOfObjectIdenticalTo:item];
        NSArray<HFSItem *> *links = item->target->links;
        put16(value, 0, 2);
        put16(value, 2, 0x22);
        put32(value, 8, item->identifier);
        for (int i = 0; i < 4; ++i) {
            put32(value, 12 + i * 4, now);
        }
        put32(value, 32, index ? links[index - 1]->identifier : 0);
        put32(value, 36, index + 1 < links.count ? links[index + 1]->identifier : 0);
        // The immutable flag keeps systems that don't know hard links from changing the file.
        value[41] = 2;
        put16(value, 42, S_IFREG | 0444);
        put32(value, 44, item->target->identifier);
        put32(value, 48, 'hlnk');
        put32(value, 52, 'hfs+');
        put16(value, 56, 0x100);
        return;
    }
    bool attributes = false;
    for (NSString *name in item->attributes) {
        attributes |= ![name isEqual:@XATTR_FINDERINFO_NAME];
    }
    put16(value, 0, folder ? 1 : 2);
    uint16_t flags = (folder ? 0 : 2) | (attributes ? 4 : 0) | (item->links ? 0x20 : 0);
    if (folder && system.caseSensitive) {
        flags |= 0x10;
        put32(value, 84, item->folders);
    }
    put16(value, 2, flags);
    if (folder) {
        put32(value, 4, item->children);
    } else if (item->links) {
        put32(value, 4, item->links.firstObject->identifier);
    }
    put32(value, 8, item->identifier);
    put32(value, 12, item->path ? hfs_time(item->info.st_birthtimespec) : now);
    put32(value, 16, item->path ? hfs_time(item->info.st_mtimespec) : now);
    put32(value, 20, item->path ? hfs_time(item->info.st_ctimespec) : now);
    put32(value, 24, item->path ? hfs_time(item->info.st_atimespec) : now);
    put32(value, 32, options.owners ? item->info.st_uid : 99);
    put32(value, 36, options.owners ? item->info.st_gid : 99);
    uint32_t state = item->info.st_flags & ~(uint32_t)UF_COMPRESSED;
    value[40] = (uint8_t)(state >> 16);
    value[41] = (uint8_t)state;
    put16(value, 42, item->info.st_mode);
    if (S_ISBLK(item->info.st_mode) || S_ISCHR(item->info.st_mode)) {
        put32(value, 44, (uint32_t)item->info.st_rdev);
    } else if (!folder) {
        put32(value, 44, item->links ? (uint32_t)item->links.count : 1);
    }
    memcpy(value + 48, finder.bytes, MIN(finder.length, 32));
    if (item == metadata) {
        put16(value, 56, 0x5000);
        put16(value, 58, 22460);
        put16(value, 60, 22460);
    }
    if (state & UF_HIDDEN) {
        put16(value, 56, get16(value, 56) | 0x4000);
    }
    if (symlink) {
        put32(value, 48, 'slnk');
        put32(value, 52, 'rhap');
    }
    if (!folder) {
        put_fork(value + 88, item->dataSize, 0, item->dataBlock);
        put_fork(value + 168, item->resourceSize, 0, item->resourceBlock);
    }
}

- (uint32_t)allocate:(uint64_t)size {
    uint32_t block = (uint32_t)nextBlock;
    nextBlock += (size + BLOCK_SIZE - 1) / BLOCK_SIZE;
    return block;
}

- (bool)copy:(HFSItem *)item error:(NSError **)error {
    if (item->link) {
        return write_all(fd, item->link.bytes, item->link.length, (uint64_t)item->dataBlock * BLOCK_SIZE, error);
    }
    size_t capacity = 1 << 20;
    static NSMutableData *buffer;
    if (!buffer) {
        buffer = [NSMutableData dataWithLength:capacity];
    }
    if (item->dataSize) {
        int file = open(item->path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (file < 0) {
            fail(error, errno);
            return false;
        }
        uint64_t base = (uint64_t)item->dataBlock * BLOCK_SIZE;
        for (uint64_t offset = 0; offset < item->dataSize;) {
            ssize_t n = pread(file, buffer.mutableBytes, MIN(capacity, item->dataSize - offset), (off_t)offset);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n < 0) {
                fail(error, errno);
                close(file);
                return false;
            }
            // A file that became shorter ends with zeros.
            if (!n) {
                break;
            }
            if (!all_zero(buffer.bytes, (size_t)n) &&
                !write_all(fd, buffer.bytes, (size_t)n, base + offset, error)) {
                close(file);
                return false;
            }
            offset += (uint64_t)n;
        }
        close(file);
    }
    uint64_t base = (uint64_t)item->resourceBlock * BLOCK_SIZE;
    for (uint64_t offset = 0; offset < item->resourceSize;) {
        ssize_t n = getxattr(item->path.fileSystemRepresentation, XATTR_RESOURCEFORK_NAME, buffer.mutableBytes,
                             MIN(capacity, item->resourceSize - offset), (uint32_t)offset, XATTR_NOFOLLOW);
        if (n < 0) {
            fail(error, errno);
            return false;
        }
        if (!n) {
            break;
        }
        if (!write_all(fd, buffer.bytes, (size_t)n, base + offset, error)) {
            return false;
        }
        offset += (uint64_t)n;
    }
    return true;
}

// The journal is created by the first system that mounts the volume to write to it.
- (bool)writeJournal:(uint32_t)block size:(uint64_t)size error:(NSError **)error {
    uint8_t info[52] = {};
    put32(info, 0, 5);
    put64(info, 36, (uint64_t)(block + 1) * BLOCK_SIZE);
    put64(info, 44, size);
    return write_all(fd, info, sizeof(info), (uint64_t)block * BLOCK_SIZE, error);
}

- (HFSItem *)journalItem:(NSString *)name size:(uint64_t)size {
    HFSItem *item = [HFSItem new];
    item->name = [name dataUsingEncoding:NSUTF16BigEndianStringEncoding];
    item->info.st_mode = S_IFREG;
    item->info.st_flags = UF_NODUMP;
    uint8_t finder[32] = {};
    put32(finder, 0, 'jrnl');
    put32(finder, 4, 'hfs+');
    put16(finder, 8, 0x5000);
    item->attributes = [@{@XATTR_FINDERINFO_NAME : [NSData dataWithBytes:finder length:32]} mutableCopy];
    item->dataSize = size;
    [self add:item to:root];
    return item;
}

- (bool)build:(NSString *)folder sectors:(uint64_t)sectors error:(NSError **)error {
    now = (uint32_t)MIN(time(NULL) + 2082844800, UINT32_MAX);
    nextIdentifier = FIRST_FILE;
    items = [NSMutableArray array];
    root = [HFSItem new];
    root->identifier = 2;
    root->info.st_mode = S_IFDIR | 0755;
    root->info.st_uid = getuid();
    root->info.st_gid = getgid();
    root->attributes = [NSMutableDictionary dictionary];
    const char *name = system.volumeName.UTF8String;
    root->name = name && *name ? hfs_string(name, strlen(name)) : nil;
    if (!root->name.length) {
        fail(error, EINVAL);
        return false;
    }
    [items addObject:root];
    uint64_t journalSize = 0;
    HFSItem *journal = nil, *journalInfo = nil;
    if (folder && ![self scan:folder error:error]) {
        return false;
    }
    if (system.journaled) {
        uint64_t scale = sectors / (100ull << 30 >> 9);
        journalSize = sectors < (128 << 20 >> 9) ? 512 << 10 : MIN((scale + 1) * (8 << 20), 512ull << 20);
        journal = [self journalItem:@".journal" size:journalSize];
        journalInfo = [self journalItem:@".journal_info_block" size:BLOCK_SIZE];
    }
    NSMutableArray<HFSRecord *> *catalog = [NSMutableArray array], *attributes = [NSMutableArray array];
    NSMutableArray<HFSRecord *> *large = [NSMutableArray array];
    NSMutableArray<NSData *> *largeData = [NSMutableArray array];
    uint32_t folders = 0;
    for (HFSItem *item in items) {
        bool isFolder = S_ISDIR(item->info.st_mode);
        folders += isFolder;
        uint32_t parent = item->parent ? item->parent->identifier : 1;
        item->record = catalog_record(parent, item->name, isFolder ? 88 : 248);
        [catalog addObject:item->record];
        [catalog addObject:thread_record(item->identifier, parent, item->name, isFolder)];
        if (item->target) {
            continue;
        }
        for (NSString *attribute in item->attributes) {
            if ([attribute isEqual:@XATTR_FINDERINFO_NAME]) {
                continue;
            }
            NSData *data = item->attributes[attribute];
            NSData *title = [attribute dataUsingEncoding:NSUTF16BigEndianStringEncoding];
            HFSRecord *record = attribute_record(item->identifier, title, data);
            [attributes addObject:record];
            if (data.length > INLINE_ATTRIBUTE) {
                [large addObject:record];
                [largeData addObject:data];
            }
        }
    }
    bool sensitive = system.caseSensitive;
    __block bool duplicate = false;
    [catalog sortUsingComparator:^NSComparisonResult(HFSRecord *a, HFSRecord *b) {
        int result = compare_catalog(a, b, sensitive);
        duplicate |= !result && a != b;
        return result < 0 ? NSOrderedAscending : result > 0;
    }];
    // Names that only differ in case cannot be in the same folder.
    if (duplicate) {
        fail(error, EEXIST);
        return false;
    }
    [attributes sortUsingComparator:^NSComparisonResult(HFSRecord *a, HFSRecord *b) {
        int result = compare_attributes(a, b);
        return result < 0 ? NSOrderedAscending : result > 0;
    }];
    uint64_t clump = MIN(sectors * 4, 64ull << 20);
    tree_format catalogFormat = {CATALOG_NODE, 6, 516, sensitive ? 0xbc : 0};
    tree_format attributesFormat = {ATTRIBUTES_NODE, 6, 266, 0};
    tree_format extentsFormat = {EXTENTS_NODE, 2, 10, 0};
    uint64_t catalogMinimum = MAX(clump, 8 * CATALOG_NODE), attributesMinimum = MAX(clump, 8 * ATTRIBUTES_NODE);
    NSData *extentsFile = tree_file(@[], extentsFormat, MAX(MIN(clump, 16 << 20), 8 * EXTENTS_NODE));
    // The records don't change their size when the blocks are known.
    NSData *catalogFile = tree_file(catalog, catalogFormat, catalogMinimum);
    NSData *attributesFile = tree_file(attributes, attributesFormat, attributesMinimum);
    uint64_t needed = 2 + (system.journaled ? 1 + journalSize / BLOCK_SIZE : 0);
    needed += (extentsFile.length + catalogFile.length + attributesFile.length) / BLOCK_SIZE;
    for (HFSItem *item in items) {
        if (!item->target && item != journal && item != journalInfo) {
            needed += (item->dataSize + BLOCK_SIZE - 1) / BLOCK_SIZE;
            needed += (item->resourceSize + BLOCK_SIZE - 1) / BLOCK_SIZE;
        }
    }
    for (NSData *data in largeData) {
        needed += blocks_of(data.length);
    }
    if (!sectors) {
        uint64_t fit = needed + MAX(needed / 50, 64);
        uint64_t bitmap = (fit + BLOCK_SIZE * 8 - 1) / (BLOCK_SIZE * 8);
        sectors = MAX((fit + bitmap) * (BLOCK_SIZE / SECTOR_SIZE), 1024);
    }
    uint64_t total = sectors / (BLOCK_SIZE / SECTOR_SIZE);
    uint64_t bitmapBlocks = (total + BLOCK_SIZE * 8 - 1) / (BLOCK_SIZE * 8);
    if (total > UINT32_MAX) {
        fail(error, EFBIG);
        return false;
    }
    if (sectors < 1024) {
        image_failure(error, IMAGE_TOO_SMALL);
        return false;
    }
    if (needed + bitmapBlocks > total) {
        if (folder) {
            fail(error, ENOSPC);
        } else {
            image_failure(error, IMAGE_TOO_SMALL);
        }
        return false;
    }
    nextBlock = 1;
    uint32_t bitmapBlock = [self allocate:bitmapBlocks * BLOCK_SIZE], journalBlock = 0;
    if (system.journaled) {
        journalBlock = [self allocate:BLOCK_SIZE + journalSize];
        journalInfo->dataBlock = journalBlock;
        journal->dataBlock = journalBlock + 1;
    }
    uint32_t extentsBlock = [self allocate:extentsFile.length];
    uint32_t attributesBlock = [self allocate:attributesFile.length];
    uint32_t catalogBlock = [self allocate:catalogFile.length];
    if (ftruncate(fd, (off_t)(sectors * SECTOR_SIZE))) {
        fail(error, errno);
        return false;
    }
    if (journal && ![self writeJournal:journalBlock size:journalSize error:error]) {
        return false;
    }
    for (HFSItem *item in items) {
        @autoreleasepool {
            if (!item->target && item != journal && item != journalInfo) {
                item->dataBlock = [self allocate:item->dataSize];
                item->resourceBlock = [self allocate:item->resourceSize];
                if (![self copy:item error:error]) {
                    return false;
                }
            }
            [self fill:item];
        }
    }
    for (NSUInteger i = 0; i < large.count; ++i) {
        NSData *data = largeData[i];
        uint32_t block = [self allocate:data.length];
        put_fork((uint8_t *)large[i]->value.mutableBytes + 8, data.length, 0, block);
        if (!write_all(fd, data.bytes, data.length, (uint64_t)block * BLOCK_SIZE, error)) {
            return false;
        }
    }
    catalogFile = tree_file(catalog, catalogFormat, catalogMinimum);
    attributesFile = tree_file(attributes, attributesFormat, attributesMinimum);
    // The last 1024 bytes hold the copy of the header.
    uint64_t copyOffset = sectors * SECTOR_SIZE - 1024;
    NSMutableData *bitmap = [NSMutableData dataWithLength:bitmapBlocks * BLOCK_SIZE];
    uint8_t *bits = bitmap.mutableBytes;
    uint64_t used = nextBlock;
    memset(bits, 0xff, nextBlock / 8);
    for (uint64_t block = nextBlock & ~7ull; block < nextBlock; ++block) {
        bits[block / 8] |= 0x80 >> (block % 8);
    }
    for (uint64_t block = MAX(copyOffset / BLOCK_SIZE, nextBlock); block < total; ++block, ++used) {
        bits[block / 8] |= 0x80 >> (block % 8);
    }
    uint8_t header[SECTOR_SIZE] = {};
    time_t local = time(NULL);
    struct tm localTime = {};
    localtime_r(&local, &localTime);
    put16(header, 0, sensitive ? 'HX' : 'H+');
    put16(header, 2, sensitive ? 5 : 4);
    put32(header, 4, 0x80000100 | (system.journaled ? 0x2000 : 0));
    put32(header, 8, system.journaled ? 'HFSJ' : '10.0');
    put32(header, 12, journalBlock);
    // The creation date of the volume is in local time.
    put32(header, 16, now + (uint32_t)localTime.tm_gmtoff);
    put32(header, 20, now);
    put32(header, 28, now);
    put32(header, 32, (uint32_t)(items.count - folders));
    put32(header, 36, folders - 1);
    put32(header, 40, BLOCK_SIZE);
    put32(header, 44, (uint32_t)total);
    put32(header, 48, (uint32_t)(total - used));
    put32(header, 52, (uint32_t)nextBlock);
    put32(header, 56, 65536);
    put32(header, 60, 65536);
    put32(header, 64, nextIdentifier);
    put64(header, 72, 1);
    arc4random_buf(header + 104, 8);
    put_fork(header + 112, bitmap.length, BLOCK_SIZE, bitmapBlock);
    put_fork(header + 192, extentsFile.length, (uint32_t)extentsFile.length, extentsBlock);
    put_fork(header + 272, catalogFile.length, (uint32_t)catalogFile.length, catalogBlock);
    put_fork(header + 352, attributesFile.length, (uint32_t)attributesFile.length, attributesBlock);
    return write_all(fd, bitmap.bytes, bitmap.length, (uint64_t)bitmapBlock * BLOCK_SIZE, error) &&
           write_all(fd, extentsFile.bytes, extentsFile.length, (uint64_t)extentsBlock * BLOCK_SIZE, error) &&
           write_all(fd, catalogFile.bytes, catalogFile.length, (uint64_t)catalogBlock * BLOCK_SIZE, error) &&
           write_all(fd, attributesFile.bytes, attributesFile.length, (uint64_t)attributesBlock * BLOCK_SIZE, error) &&
           write_all(fd, header, sizeof(header), 1024, error) &&
           write_all(fd, header, sizeof(header), copyOffset, error);
}
@end

bool hfs_build(FileSystem *system, NSString *folder, NSString *path, uint64_t sectors, build_options options,
               NSError **error) {
    HFSBuilder *builder = [HFSBuilder new];
    builder->system = system;
    builder->options = options;
    builder->fd = open(path.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
    if (builder->fd < 0) {
        fail(error, errno);
        return false;
    }
    bool result = [builder build:folder sectors:sectors error:error];
    close(builder->fd);
    return result;
}
