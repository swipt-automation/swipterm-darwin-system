#import "disk.h"
#include <bzlib.h>
#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

id image_failure(NSError **error, image_error code) {
    static NSString *const text[] = {
        [IMAGE_NOT_RECOGNIZED] = @"image not recognized",
        [IMAGE_CORRUPT] = @"corrupt image",
        [IMAGE_NO_CHECKSUM] = @"no checksum",
        [IMAGE_TOO_SMALL] = @"error -5344",
        [IMAGE_NO_FILE_SYSTEM] = @"no mountable file systems",
    };
    if (error) {
        *error = [NSError errorWithDomain:IMAGE_ERROR_DOMAIN
                                     code:code
                                 userInfo:@{NSLocalizedDescriptionKey : text[code]}];
    }
    return nil;
}

bool read_all(int fd, void *buffer, size_t size, uint64_t offset, NSError **error) {
    for (size_t done = 0; done < size;) {
        ssize_t n = pread(fd, (char *)buffer + done, size - done, (off_t)(offset + done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            fail(error, n ? errno : EIO);
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

bool write_all(int fd, const void *buffer, size_t size, uint64_t offset, NSError **error) {
    for (size_t done = 0; done < size;) {
        ssize_t n = pwrite(fd, (const char *)buffer + done, size - done, (off_t)(offset + done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            fail(error, n ? errno : EIO);
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

bool all_zero(const void *data, size_t size) {
    const char *bytes = data;
    return !size || (!bytes[0] && !memcmp(bytes, bytes + 1, size - 1));
}

@implementation DiskSource
- (uint64_t)sectors {
    return 0;
}

- (bool)read:(void *)buffer at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    (void)sector;
    memset(buffer, 0, count * SECTOR_SIZE);
    (void)error;
    return true;
}

- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty {
    *empty = true;
    return self.sectors - sector;
}
@end

@implementation FileSource {
    int fd;
    uint64_t sectors;
}

- (instancetype)initWithPath:(NSString *)path error:(NSError **)error {
    self = [super init];
    fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    struct stat info;
    if (fd < 0 || fstat(fd, &info)) {
        return fail(error, errno);
    }
    if (!S_ISREG(info.st_mode)) {
        return fail(error, S_ISDIR(info.st_mode) ? EISDIR : EINVAL);
    }
    sectors = (uint64_t)info.st_size / SECTOR_SIZE;
    return self;
}

- (void)dealloc {
    if (fd >= 0) {
        close(fd);
    }
}

- (uint64_t)sectors {
    return sectors;
}

- (bool)read:(void *)buffer at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    return read_all(fd, buffer, count * SECTOR_SIZE, sector * SECTOR_SIZE, error);
}

- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty {
    off_t start = (off_t)(sector * SECTOR_SIZE), end = (off_t)(sectors * SECTOR_SIZE);
    off_t data = lseek(fd, start, SEEK_DATA);
    if (data < 0 && errno == ENXIO) {
        data = end;
    }
    uint64_t hole = data > start ? (uint64_t)(data - start) / SECTOR_SIZE : 0;
    *empty = hole > 0;
    if (hole) {
        return MIN(hole, sectors - sector);
    }
    off_t next = data < 0 ? end : lseek(fd, start, SEEK_HOLE);
    if (next <= start || next > end) {
        next = end;
    }
    return (uint64_t)(next - start + SECTOR_SIZE - 1) / SECTOR_SIZE;
}
@end

@implementation SliceSource {
    DiskSource *source;
    uint64_t start, sectors, available;
}

- (instancetype)initWithSource:(DiskSource *)original start:(uint64_t)first sectors:(uint64_t)count {
    self = [super init];
    source = original;
    start = first;
    sectors = count;
    available = first < original.sectors ? MIN(count, original.sectors - first) : 0;
    return self;
}

- (uint64_t)sectors {
    return sectors;
}

- (bool)read:(void *)buffer at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    uint64_t present = sector < available ? MIN(count, available - sector) : 0;
    memset((char *)buffer + present * SECTOR_SIZE, 0, (count - present) * SECTOR_SIZE);
    return !present || [source read:buffer at:start + sector count:present error:error];
}

- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty {
    if (sector >= available) {
        *empty = true;
        return sectors - sector;
    }
    return MIN([source runAt:start + sector empty:empty], available - sector);
}
@end

enum {
    CHUNK_ZERO = 0,
    CHUNK_RAW = 1,
    CHUNK_IGNORE = 2,
    CHUNK_ADC = 0x80000004,
    CHUNK_ZLIB = 0x80000005,
    CHUNK_BZIP2 = 0x80000006,
    CHUNK_LZFSE = 0x80000007,
    CHUNK_LZMA = 0x80000008,
    CHUNK_COMMENT = 0x7ffffffe,
    CHUNK_END = 0xffffffff,
};

typedef struct {
    uint32_t type;
    uint64_t sector;
    uint64_t count;
    uint64_t offset;
    uint64_t length;
} chunk;

static int compare_chunks(const void *a, const void *b) {
    uint64_t left = ((const chunk *)a)->sector, right = ((const chunk *)b)->sector;
    return left < right ? -1 : left > right;
}

static size_t adc_decode(uint8_t *out, size_t capacity, const uint8_t *in, size_t size) {
    size_t done = 0;
    for (size_t i = 0; i < size;) {
        uint8_t control = in[i++];
        if (control & 0x80) {
            size_t count = (control & 0x7f) + 1u;
            if (count > size - i || count > capacity - done) {
                return 0;
            }
            memcpy(out + done, in + i, count);
            i += count;
            done += count;
            continue;
        }
        size_t count, distance;
        if (control & 0x40) {
            if (size - i < 2) {
                return 0;
            }
            count = (control & 0x3f) + 4u;
            distance = ((size_t)in[i] << 8 | in[i + 1]) + 1;
            i += 2;
        } else {
            if (i == size) {
                return 0;
            }
            count = (control >> 2 & 0xf) + 3u;
            distance = ((size_t)(control & 3) << 8 | in[i++]) + 1;
        }
        if (distance > done || count > capacity - done) {
            return 0;
        }
        for (; count; --count, ++done) {
            out[done] = out[done - distance];
        }
    }
    return done;
}

static bool decode(const chunk *item, const void *in, void *out) {
    size_t size = item->count * SECTOR_SIZE;
    switch (item->type) {
    case CHUNK_ADC:
        return adc_decode(out, size, in, item->length) == size;
    case CHUNK_ZLIB: {
        uLongf length = size;
        return uncompress(out, &length, in, item->length) == Z_OK && length == size;
    }
    case CHUNK_BZIP2: {
        unsigned length = (unsigned)size;
        return BZ2_bzBuffToBuffDecompress(out, &length, (char *)in, (unsigned)item->length, 0, 0) == BZ_OK &&
               length == size;
    }
    case CHUNK_LZFSE:
        return compression_decode_buffer(out, size, in, item->length, NULL, COMPRESSION_LZFSE) == size;
    case CHUNK_LZMA:
        return compression_decode_buffer(out, size, in, item->length, NULL, COMPRESSION_LZMA) == size;
    default:
        return false;
    }
}

@implementation DiskImage {
    int fd;
    uint64_t sectors;
    // UDIF
    NSMutableData *chunks;
    NSMutableData *decoded;
    size_t decodedChunk;
    // The file offset of each band of a sparse image, or 0.
    NSMutableData *bands;
}

- (void)dealloc {
    if (fd >= 0) {
        close(fd);
    }
}

- (uint64_t)sectors {
    return sectors;
}

- (bool)parseTrailer:(NSData *)trailer size:(uint64_t)size error:(NSError **)error {
    const void *koly = trailer.bytes;
    uint64_t base = get64(koly, 24), length = get64(koly, 32), offset = get64(koly, 216), count = get64(koly, 224);
    if (get32(koly, 60) > 1) {
        // The other segments of the image are separate files.
        fail(error, ENOTSUP);
        return false;
    }
    if (offset > size || count > size - offset || !count || count > INT32_MAX) {
        image_failure(error, count ? IMAGE_CORRUPT : IMAGE_NOT_RECOGNIZED);
        return false;
    }
    NSMutableData *xml = [NSMutableData dataWithLength:count];
    if (!read_all(fd, xml.mutableBytes, count, offset, error)) {
        return false;
    }
    NSDictionary *list = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:NULL];
    _resources = [list isKindOfClass:NSDictionary.class] ? list[@"resource-fork"] : nil;
    NSArray *tables = [_resources isKindOfClass:NSDictionary.class] ? _resources[@"blkx"] : nil;
    if (![tables isKindOfClass:NSArray.class] || !tables.count) {
        image_failure(error, IMAGE_CORRUPT);
        return false;
    }
    _trailer = trailer;
    _dataLength = length;
    sectors = get64(koly, 492);
    chunks = [NSMutableData data];
    uint32_t kind = CHUNK_RAW;
    for (NSDictionary *table in tables) {
        if (![table isKindOfClass:NSDictionary.class]) {
            image_failure(error, IMAGE_CORRUPT);
            return false;
        }
        NSData *data = table[@"Data"];
        if (![data isKindOfClass:NSData.class]) {
            image_failure(error, IMAGE_CORRUPT);
            return false;
        }
        const void *mish = data.bytes;
        if (data.length < 204 || get32(mish, 0) != 'mish' || get32(mish, 200) > (data.length - 204) / 40) {
            image_failure(error, IMAGE_CORRUPT);
            return false;
        }
        uint64_t tableSector = get64(mish, 8), tableOffset = get64(mish, 24);
        for (uint32_t i = 0; i < get32(mish, 200); ++i) {
            const char *entry = (const char *)mish + 204 + i * 40;
            uint64_t itemSector, itemOffset, tmpOffset;
            if (__builtin_add_overflow(tableSector, get64(entry, 8), &itemSector) ||
                __builtin_add_overflow(base, tableOffset, &tmpOffset) ||
                __builtin_add_overflow(tmpOffset, get64(entry, 24), &itemOffset)) {
                image_failure(error, IMAGE_CORRUPT);
                return false;
            }
            chunk item = {get32(entry, 0), itemSector, get64(entry, 16), itemOffset, get64(entry, 32)};
            if (item.type == CHUNK_END || item.type == CHUNK_COMMENT || !item.count) {
                continue;
            }
            bool stored = item.type != CHUNK_ZERO && item.type != CHUNK_IGNORE;
            if (item.sector > sectors || item.count > sectors - item.sector ||
                (stored && (item.offset > size || item.length > size - item.offset || item.length > INT32_MAX)) ||
                (item.type == CHUNK_RAW && item.length != item.count * SECTOR_SIZE) ||
                (item.type >= CHUNK_ADC && item.count > 1 << 20)) {
                image_failure(error, IMAGE_CORRUPT);
                return false;
            }
            kind = MAX(kind, item.type);
            [chunks appendBytes:&item length:sizeof(item)];
        }
    }
    NSDictionary *formats = @{
        @(CHUNK_RAW) : @"UDRO",
        @(CHUNK_IGNORE) : @"UDRO",
        @(CHUNK_ADC) : @"UDCO",
        @(CHUNK_ZLIB) : @"UDZO",
        @(CHUNK_BZIP2) : @"UDBZ",
        @(CHUNK_LZFSE) : @"ULFO",
        @(CHUNK_LZMA) : @"ULMO",
    };
    _format = formats[@(kind)];
    if (!_format) {
        fail(error, ENOTSUP);
        return false;
    }
    size_t totalChunks = chunks.length / sizeof(chunk);
    qsort(chunks.mutableBytes, totalChunks, sizeof(chunk), compare_chunks);
    const chunk *sorted = chunks.bytes;
    for (size_t i = 1; i < totalChunks; ++i) {
        if (sorted[i].sector < sorted[i - 1].sector + sorted[i - 1].count) {
            image_failure(error, IMAGE_CORRUPT);
            return false;
        }
    }
    decodedChunk = SIZE_MAX;
    return true;
}

- (bool)parseSparse:(const void *)header size:(uint64_t)size error:(NSError **)error {
    _bandSize = (uint64_t)get32(header, 8) * SECTOR_SIZE;
    sectors = get32(header, 16);
    if (!_bandSize || !sectors) {
        image_failure(error, IMAGE_CORRUPT);
        return false;
    }
    uint64_t count = (sectors * SECTOR_SIZE + _bandSize - 1) / _bandSize;
    bands = [NSMutableData dataWithLength:count * sizeof(uint64_t)];
    uint64_t *offsets = bands.mutableBytes;
    char node[4096];
    uint64_t position = 0;
    // The bands follow the node that lists them. The nodes after the first have a shorter header.
    do {
        if (position > size || size - position < sizeof(node) || !read_all(fd, node, sizeof(node), position, error) ||
            get32(node, 0) != 'sprs') {
            image_failure(error, IMAGE_CORRUPT);
            return false;
        }
        uint64_t next = get64(node, position ? 0x10 : 0x14), data = position + sizeof(node);
        for (size_t i = position ? 0x38 : 0x40; i < sizeof(node); i += 4, data += _bandSize) {
            uint32_t band = get32(node, i);
            if (!band) {
                continue;
            }
            if (band > count || data >= size) {
                image_failure(error, IMAGE_CORRUPT);
                return false;
            }
            offsets[band - 1] = data;
        }
        if (next && next <= position) {
            image_failure(error, IMAGE_CORRUPT);
            return false;
        }
        position = next;
    } while (position);
    return true;
}

static uint64_t encrypted_version(int fd, uint64_t size) {
    char magic[8];
    if (size > 8 && read_all(fd, magic, 8, 0, NULL) && !memcmp(magic, "encrcdsa", 8)) {
        return 2;
    }
    return size > 8 && read_all(fd, magic, 8, size - 8, NULL) && !memcmp(magic, "cdsaencr", 8) ? 1 : 0;
}

+ (bool)isEncrypted:(NSString *)path information:(NSDictionary **)information error:(NSError **)error {
    NSString *token = [path stringByAppendingPathComponent:@"token"];
    bool directory = false;
    [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory];
    int fd = open((directory ? token : path).fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    struct stat info;
    if (fd < 0 || fstat(fd, &info)) {
        int code = errno;
        if (fd >= 0) {
            close(fd);
        }
        if (directory && code == ENOENT &&
            [NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingPathComponent:@"Info.plist"]]) {
            if (information) {
                *information = nil;
            }
            return false;
        }
        fail(error, code);
        return false;
    }
    uint64_t version = encrypted_version(fd, (uint64_t)info.st_size);
    char header[72];
    if (information) {
        *information = nil;
        if (version == 2 && info.st_size >= (off_t)sizeof(header) && read_all(fd, header, sizeof(header), 0, NULL)) {
            NSUUID *identifier = [[NSUUID alloc] initWithUUIDBytes:(const uint8_t *)header + 36];
            *information = @{
                @"blocksize" : @(get32(header, 52)),
                @"uuid" : identifier.UUIDString,
            };
        }
    }
    close(fd);
    return version > 0;
}

+ (instancetype)open:(NSString *)path error:(NSError **)error {
    DiskImage *image = [DiskImage new];
    return [image load:path error:error] ? image : nil;
}

- (instancetype)init {
    self = [super init];
    fd = -1;
    return self;
}

- (bool)loadBundle:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfFile:[_path stringByAppendingPathComponent:@"Info.plist"]];
    NSDictionary *info =
        data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
    if (![info isKindOfClass:NSDictionary.class] ||
        ![info[@"diskimage-bundle-type"] isEqual:@"com.apple.diskimage.sparsebundle"]) {
        image_failure(error, IMAGE_NOT_RECOGNIZED);
        return false;
    }
    _bandSize = [info[@"band-size"] unsignedLongLongValue];
    sectors = [info[@"size"] unsignedLongLongValue] / SECTOR_SIZE;
    if (!_bandSize || _bandSize % SECTOR_SIZE || !sectors) {
        image_failure(error, IMAGE_CORRUPT);
        return false;
    }
    if ([DiskImage isEncrypted:_path information:NULL error:NULL]) {
        fail(error, EAUTH);
        return false;
    }
    _kind = KIND_BUNDLE;
    _format = @"UDSB";
    return true;
}

- (bool)load:(NSString *)path error:(NSError **)error {
    _path = path;
    fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    struct stat info;
    if (fd < 0 || fstat(fd, &info)) {
        fail(error, errno);
        return false;
    }
    if (S_ISDIR(info.st_mode)) {
        return [self loadBundle:error];
    }
    if (!S_ISREG(info.st_mode)) {
        fail(error, EINVAL);
        return false;
    }
    uint64_t size = (uint64_t)info.st_size;
    if (encrypted_version(fd, size)) {
        fail(error, EAUTH);
        return false;
    }
    if (size < SECTOR_SIZE) {
        image_failure(error, IMAGE_NOT_RECOGNIZED);
        return false;
    }
    NSMutableData *trailer = [NSMutableData dataWithLength:SECTOR_SIZE];
    if (!read_all(fd, trailer.mutableBytes, SECTOR_SIZE, size - SECTOR_SIZE, error)) {
        return false;
    }
    if (get32(trailer.bytes, 0) == 'koly') {
        _kind = KIND_UDIF;
        return [self parseTrailer:trailer size:size error:error];
    }
    char header[SECTOR_SIZE];
    if (!read_all(fd, header, sizeof(header), 0, error)) {
        return false;
    }
    if (get32(header, 0) == 'sprs') {
        _kind = KIND_SPARSE;
        _format = @"UDSP";
        return [self parseSparse:header size:size error:error];
    }
    sectors = size / SECTOR_SIZE;
    NSString *extension = path.pathExtension.lowercaseString;
    _format = [extension isEqual:@"cdr"] ? @"UDTO" : @"UDRW";
    if (![@[ @"dmg", @"cdr", @"iso", @"img", @"toast", @"smi", @"image" ] containsObject:extension]) {
        PartitionMap *map = [[PartitionMap alloc] initWithSource:self error:NULL];
        if ([map.scheme isEqual:@"none"] && ![FileSystem probe:self]) {
            image_failure(error, IMAGE_NOT_RECOGNIZED);
            return false;
        }
    }
    return true;
}

- (size_t)chunkAt:(uint64_t)sector {
    const chunk *items = chunks.bytes;
    size_t low = 0, high = chunks.length / sizeof(chunk);
    while (low < high) {
        size_t middle = (low + high) / 2;
        if (items[middle].sector + items[middle].count <= sector) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return low;
}

- (bool)readUDIF:(char *)buffer at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    const chunk *items = chunks.bytes;
    size_t total = chunks.length / sizeof(chunk);
    for (size_t index = [self chunkAt:sector]; count; ++index) {
        uint64_t gap = index < total ? items[index].sector : UINT64_MAX;
        if (gap > sector) {
            uint64_t empty = MIN(gap - sector, count);
            memset(buffer, 0, empty * SECTOR_SIZE);
            buffer += empty * SECTOR_SIZE;
            sector += empty;
            count -= empty;
            if (!count) {
                break;
            }
        }
        const chunk *item = &items[index];
        uint64_t skip = sector - item->sector, part = MIN(item->count - skip, count);
        if (item->type == CHUNK_ZERO || item->type == CHUNK_IGNORE) {
            memset(buffer, 0, part * SECTOR_SIZE);
        } else if (item->type == CHUNK_RAW) {
            if (!read_all(fd, buffer, part * SECTOR_SIZE, item->offset + skip * SECTOR_SIZE, error)) {
                return false;
            }
        } else {
            bool whole = part == item->count;
            if (decodedChunk != index) {
                NSMutableData *stored = [NSMutableData dataWithLength:item->length];
                if (!read_all(fd, stored.mutableBytes, item->length, item->offset, error)) {
                    return false;
                }
                if (!whole) {
                    decodedChunk = SIZE_MAX;
                    decoded = [NSMutableData dataWithLength:item->count * SECTOR_SIZE];
                }
                if (!decode(item, stored.bytes, whole ? buffer : decoded.mutableBytes)) {
                    image_failure(error, IMAGE_CORRUPT);
                    return false;
                }
                if (!whole) {
                    decodedChunk = index;
                }
            }
            if (decodedChunk == index) {
                memcpy(buffer, (const char *)decoded.bytes + skip * SECTOR_SIZE, part * SECTOR_SIZE);
            }
        }
        buffer += part * SECTOR_SIZE;
        sector += part;
        count -= part;
    }
    return true;
}

- (NSString *)band:(uint64_t)index {
    return [NSString stringWithFormat:@"%@/bands/%llx", _path, index];
}

- (bool)readBand:(uint64_t)index into:(char *)buffer offset:(uint64_t)offset size:(size_t)size error:(NSError **)error {
    int file = fd;
    if (bands) {
        uint64_t data = ((const uint64_t *)bands.bytes)[index];
        if (!data) {
            memset(buffer, 0, size);
            return true;
        }
        offset += data;
    } else {
        file = open([self band:index].fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (file < 0) {
            if (errno == ENOENT) {
                memset(buffer, 0, size);
                return true;
            }
            fail(error, errno);
            return false;
        }
    }
    int code = 0;
    // A band may end before its last sector that is not zero.
    for (size_t done = 0; done < size;) {
        ssize_t n = pread(file, buffer + done, size - done, (off_t)(offset + done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0) {
            code = errno;
            break;
        }
        if (!n) {
            memset(buffer + done, 0, size - done);
            break;
        }
        done += (size_t)n;
    }
    if (file != fd) {
        close(file);
    }
    if (code) {
        fail(error, code);
    }
    return !code;
}

- (bool)read:(void *)output at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    char *buffer = output;
    if (sector > sectors || count > sectors - sector) {
        fail(error, EINVAL);
        return false;
    }
    if (_kind == KIND_UDIF) {
        return [self readUDIF:buffer at:sector count:count error:error];
    }
    if (_kind == KIND_RAW) {
        return read_all(fd, buffer, count * SECTOR_SIZE, sector * SECTOR_SIZE, error);
    }
    uint64_t perBand = _bandSize / SECTOR_SIZE;
    while (count) {
        uint64_t skip = sector % perBand, part = MIN(perBand - skip, count);
        if (![self readBand:sector / perBand
                       into:buffer
                     offset:skip * SECTOR_SIZE
                       size:part * SECTOR_SIZE
                      error:error]) {
            return false;
        }
        buffer += part * SECTOR_SIZE;
        sector += part;
        count -= part;
    }
    return true;
}

- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty {
    if (_kind == KIND_UDIF) {
        const chunk *items = chunks.bytes;
        size_t index = [self chunkAt:sector];
        if (index == chunks.length / sizeof(chunk)) {
            *empty = true;
            return sectors - sector;
        }
        if (items[index].sector > sector) {
            *empty = true;
            return items[index].sector - sector;
        }
        *empty = items[index].type == CHUNK_ZERO || items[index].type == CHUNK_IGNORE;
        return items[index].sector + items[index].count - sector;
    }
    if (_kind == KIND_RAW) {
        off_t start = (off_t)(sector * SECTOR_SIZE), data = lseek(fd, start, SEEK_DATA);
        if (data < 0 && errno == ENXIO) {
            data = (off_t)(sectors * SECTOR_SIZE);
        }
        uint64_t hole = data > start ? (uint64_t)(data - start) / SECTOR_SIZE : 0;
        *empty = hole > 0;
        if (hole) {
            return MIN(hole, sectors - sector);
        }
        off_t next = data < 0 ? -1 : lseek(fd, start, SEEK_HOLE);
        uint64_t end = next > start ? ((uint64_t)next + SECTOR_SIZE - 1) / SECTOR_SIZE : sectors;
        return MIN(end, sectors) - sector;
    }
    uint64_t perBand = _bandSize / SECTOR_SIZE, index = sector / perBand;
    *empty = bands ? !((const uint64_t *)bands.bytes)[index]
                   : access([self band:index].fileSystemRepresentation, F_OK) != 0 && errno == ENOENT;
    return MIN((index + 1) * perBand, sectors) - sector;
}
@end
