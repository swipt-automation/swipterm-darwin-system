#import "disk.h"
#include <bzlib.h>
#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

typedef struct {
    const char *name;
    const char *description;
    uint32_t chunk;
} format_info;

static const format_info formats[] = {
    {"UDRO", "UDIF read-only", 1},
    {"UDCO", "UDIF read-only compressed (ADC)", 0x80000004},
    {"UDZO", "UDIF read-only compressed (zlib)", 0x80000005},
    {"UDBZ", "UDIF read-only compressed (bzip2)", 0x80000006},
    {"ULFO", "UDIF read-only compressed (lzfse)", 0x80000007},
    {"ULMO", "UDIF read-only compressed (lzma)", 0x80000008},
    {"UDRW", "raw read/write", 0},
    {"UDTO", "DVD/CD-R master for export", 0},
    {"UDSP", "sparse disk image", 0},
    {"UDSB", "sparse bundle disk image", 0},
};

static const format_info *find_format(NSString *format) {
    for (size_t i = 0; format && i < sizeof(formats) / sizeof(*formats); ++i) {
        if (!strcmp(formats[i].name, format.UTF8String)) {
            return &formats[i];
        }
    }
    return NULL;
}

NSString *format_description(NSString *format) {
    const format_info *info = find_format(format);
    return info ? @(info->description) : nil;
}

bool format_writable(NSString *format) { return [@[ @"UDRW", @"UDSP", @"UDSB" ] containsObject:format]; }

NSString *temporary_file(NSString *path) {
    NSString *name = [NSString stringWithFormat:@".%@.%@", path.lastPathComponent, NSUUID.UUID.UUIDString];
    return [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
}

bool put_in_place(NSString *temporary, NSString *path, NSError **error) {
    const char *from = temporary.fileSystemRepresentation, *to = path.fileSystemRepresentation;
    struct stat info;
    bool directory = !lstat(to, &info) && S_ISDIR(info.st_mode);
    if (!directory) {
        directory = !lstat(from, &info) && S_ISDIR(info.st_mode) && !lstat(to, &info);
    }
    if (!directory) {
        if (rename(from, to)) {
            fail(error, errno);
            return false;
        }
        return true;
    }
    // A directory cannot be renamed over a file or a directory that is not empty.
    NSString *old = temporary_file(path);
    if (rename(to, old.fileSystemRepresentation)) {
        fail(error, errno);
        return false;
    }
    if (rename(from, to)) {
        fail(error, errno);
        rename(old.fileSystemRepresentation, to);
        return false;
    }
    return [NSFileManager.defaultManager removeItemAtPath:old error:error];
}

uint32_t crc_zeros(uint32_t crc, uint64_t size) {
    static const uint8_t zero[1];
    uint32_t power = (uint32_t)crc32(0, zero, 1);
    for (uint64_t length = 1; size; size >>= 1, length <<= 1) {
        if (size & 1) {
            crc = (uint32_t)crc32_combine(crc, power, (z_off_t)length);
        }
        power = (uint32_t)crc32_combine(power, power, (z_off_t)length);
    }
    return crc;
}

uint64_t piece_at(DiskSource *source, uint64_t sector, uint64_t end, bool *empty) {
    uint64_t length = MIN([source runAt:sector empty:empty], end - sector);
    if (*empty) {
        for (bool more; sector + length < end; ) {
            uint64_t next = [source runAt:sector + length empty:&more];
            if (!more) {
                break;
            }
            length = MIN(length + next, end - sector);
        }
        return length;
    }
    // Data that is stored in parts is read at once.
    for (bool gap; length < CHUNK_SECTORS && sector + length < end;) {
        uint64_t next = [source runAt:sector + length empty:&gap];
        if (gap) {
            break;
        }
        length = MIN(length + next, end - sector);
    }
    return MIN(length, CHUNK_SECTORS);
}

static size_t adc_literal(uint8_t *out, size_t done, const uint8_t *in, size_t size) {
    while (size) {
        size_t part = MIN(size, 128);
        out[done++] = (uint8_t)(0x80 | (part - 1));
        memcpy(out + done, in, part);
        done += part;
        in += part;
        size -= part;
    }
    return done;
}

// `out` has room for data that doesn't compress.
static size_t adc_encode(uint8_t *out, const uint8_t *in, size_t size) {
    uint32_t *heads = calloc(1 << 15, sizeof(uint32_t));
    size_t done = 0, literal = 0;
    for (size_t i = 0; i < size;) {
        size_t length = 0, distance = 0;
        if (size - i >= 4) {
            uint32_t hash = (OSReadLittleInt32(in, i) * 2654435761u) >> 17;
            size_t candidate = heads[hash];
            heads[hash] = (uint32_t)i + 1;
            if (candidate && i - (candidate - 1) <= 65536) {
                distance = i - (candidate - 1);
                size_t limit = MIN(size - i, 67);
                while (length < limit && in[i + length] == in[i + length - distance]) {
                    ++length;
                }
            }
        }
        if (length < 4) {
            ++i;
            continue;
        }
        done = adc_literal(out, done, in + literal, i - literal);
        out[done++] = (uint8_t)(0x40 | (length - 4));
        out[done++] = (uint8_t)((distance - 1) >> 8);
        out[done++] = (uint8_t)(distance - 1);
        i += length;
        literal = i;
    }
    free(heads);
    return adc_literal(out, done, in + literal, size - literal);
}

// Returns 0 if the data does not become smaller.
static size_t encode(uint32_t type, int level, const void *in, size_t size, void *out, size_t capacity) {
    switch (type) {
    case 0x80000004: {
        size_t length = adc_encode(out, in, size);
        return length < size ? length : 0;
    }
    case 0x80000005: {
        uLongf length = capacity;
        return compress2(out, &length, in, size, level ?: Z_DEFAULT_COMPRESSION) == Z_OK && length < size ? length : 0;
    }
    case 0x80000006: {
        unsigned length = (unsigned)capacity;
        return BZ2_bzBuffToBuffCompress(out, &length, (char *)in, (unsigned)size, 9, 0, 0) == BZ_OK && length < size
                   ? length
                   : 0;
    }
    case 0x80000007:
    case 0x80000008: {
        size_t length = compression_encode_buffer(out, capacity, in, size, NULL,
                                                  type == 0x80000007 ? COMPRESSION_LZFSE : COMPRESSION_LZMA);
        return length < size ? length : 0;
    }
    }
    return 0;
}

static void put_chunk(NSMutableData *table, uint32_t type, uint64_t sector, uint64_t count, uint64_t offset,
                      uint64_t length) {
    uint8_t entry[40] = {};
    put32(entry, 0, type);
    put64(entry, 8, sector);
    put64(entry, 16, count);
    put64(entry, 24, offset);
    put64(entry, 32, length);
    [table appendBytes:entry length:sizeof(entry)];
}

typedef struct {
    int fd;
    uint64_t offset;
    uint32_t crc;
} data_fork;

static bool append(data_fork *fork, const void *data, size_t size, NSError **error) {
    if (!write_all(fork->fd, data, size, fork->offset, error)) {
        return false;
    }
    fork->crc = (uint32_t)crc32(fork->crc, data, (uInt)size);
    fork->offset += size;
    return true;
}

typedef struct {
    uint64_t sector;
    uint64_t count;
    bool empty;
    size_t encoded;
} piece;

// Writes the chunks of a region and adds them to `table`. Returns the checksum of the region.
static bool write_region(DiskSource *source, Region *region, data_fork *fork, uint32_t type, write_options options,
                         NSMutableData *table, uint32_t *checksum, NSError **error) {
    const size_t unit = CHUNK_SECTORS * SECTOR_SIZE, room = unit + unit / 8 + 4096;
    const size_t batch = (size_t)NSProcessInfo.processInfo.activeProcessorCount * 2;
    NSMutableData *plain = [NSMutableData dataWithLength:batch * unit];
    NSMutableData *packed = type == 1 ? nil : [NSMutableData dataWithLength:batch * room];
    char *input = plain.mutableBytes, *output = packed.mutableBytes;
    uint64_t sector = region.start, end = region.start + region.sectors;
    // The chunk of stored sectors that the next ones may extend.
    uint64_t rawSector = 0, rawCount = 0, rawOffset = 0;
    uint32_t crc = 0;
    NSMutableData *list = [NSMutableData dataWithLength:batch * sizeof(piece)];
    piece *pieces = list.mutableBytes;
    while (sector < end) {
        size_t count = 0;
        for (; count < batch && sector < end; ++count) {
            piece *next = &pieces[count];
            next->sector = sector;
            next->count = piece_at(source, sector, end, &next->empty);
            if (!next->empty) {
                char *data = input + count * unit;
                if (![source read:data at:sector count:next->count error:error]) {
                    return false;
                }
                next->empty = all_zero(data, next->count * SECTOR_SIZE);
            }
            sector += next->count;
        }
        if (type != 1) {
            dispatch_apply(count, DISPATCH_APPLY_AUTO, ^(size_t i) {
                if (!pieces[i].empty) {
                    pieces[i].encoded = encode(type, options.level, input + i * unit, pieces[i].count * SECTOR_SIZE,
                                               output + i * room, room);
                }
            });
        }
        for (size_t i = 0; i < count; ++i) {
            const piece *item = &pieces[i];
            size_t size = item->count * SECTOR_SIZE;
            uint64_t position = item->sector - region.start;
            bool stored = !item->empty && (type == 1 || !item->encoded);
            if (rawCount && !stored) {
                put_chunk(table, 1, rawSector, rawCount, rawOffset, rawCount * SECTOR_SIZE);
                rawCount = 0;
            }
            if (item->empty) {
                crc = crc_zeros(crc, item->count * SECTOR_SIZE);
                put_chunk(table, 0, position, item->count, fork->offset, 0);
            } else {
                crc = (uint32_t)crc32(crc, (const Bytef *)input + i * unit, (uInt)size);
                if (stored) {
                    if (!rawCount) {
                        rawSector = position;
                        rawOffset = fork->offset;
                    }
                    rawCount += item->count;
                } else {
                    put_chunk(table, type, position, item->count, fork->offset, item->encoded);
                }
                if (!append(fork, stored ? input + i * unit : output + i * room, stored ? size : item->encoded,
                            error)) {
                    return false;
                }
            }
            if (options.progress) {
                options.progress(item->count);
            }
        }
    }
    if (rawCount) {
        put_chunk(table, 1, rawSector, rawCount, rawOffset, rawCount * SECTOR_SIZE);
    }
    *checksum = crc;
    return true;
}

static bool write_udif(DiskSource *source, int fd, uint32_t type, write_options options, NSError **error) {
    PartitionMap *map = [[PartitionMap alloc] initWithSource:source error:error];
    if (!map) {
        return false;
    }
    bool whole = [map.scheme isEqual:@"none"], apple = [map.scheme isEqual:@"Apple"];
    data_fork fork = {.fd = fd};
    NSMutableArray *tables = [NSMutableArray array];
    NSMutableData *checksums = [NSMutableData data];
    for (Region *region in map.regions) {
        @autoreleasepool {
            if (options.reading) {
                options.reading(region.title);
            }
            NSMutableData *chunks = [NSMutableData data];
            uint32_t crc = 0;
            if (region.kind == REGION_FREE) {
                // What is in free space is neither kept nor part of the checksum.
                put_chunk(chunks, 2, 0, region.sectors, fork.offset, 0);
                if (options.progress) {
                    options.progress(region.sectors);
                }
            } else if (!write_region(source, region, &fork, type, options, chunks, &crc, error)) {
                return false;
            }
            put_chunk(chunks, UINT32_MAX, region.sectors, 0, fork.offset, 0);
            NSMutableData *table = [NSMutableData dataWithLength:204];
            uint8_t *header = table.mutableBytes;
            put32(header, 0, 'mish');
            put32(header, 4, 1);
            put64(header, 8, region.start);
            put64(header, 16, region.sectors);
            put32(header, 32, type == 1 || region.kind == REGION_FREE ? 0 : CHUNK_SECTORS + 8);
            put32(header, 36, whole ? UINT32_MAX - 1 : region.index - apple);
            put32(header, 64, 2);
            put32(header, 68, 32);
            put32(header, 72, crc);
            put32(header, 200, (uint32_t)(chunks.length / 40));
            [table appendData:chunks];
            uint8_t word[4];
            put32(word, 0, crc);
            [checksums appendBytes:word length:4];
            [tables addObject:@{
                @"Attributes" : @"0x0050",
                @"CFName" : region.title,
                @"Data" : table,
                @"ID" : [NSString stringWithFormat:@"%d", whole ? 0 : (int)region.index - 1],
                @"Name" : region.title,
            }];
            if (options.checked) {
                options.checked(region.title, crc);
            }
        }
    }
    uint32_t master = (uint32_t)crc32(0, checksums.bytes, (uInt)checksums.length);
    NSMutableDictionary *resources = [options.resources mutableCopy] ?: [NSMutableDictionary dictionary];
    // These describe the partitions and files of the image that the resources are from.
    [resources removeObjectsForKeys:@[ @"cSum", @"nsiz", @"size" ]];
    resources[@"blkx"] = tables;
    resources[@"plst"] = resources[@"plst"] ?: @[ @{
        @"Attributes" : @"0x0050",
        @"Data" : [NSMutableData dataWithLength:1032],
        @"ID" : @"0",
        @"Name" : @"",
    } ];
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:@{@"resource-fork" : resources}
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:error];
    if (!xml || !write_all(fd, xml.bytes, xml.length, fork.offset, error)) {
        return false;
    }
    uint8_t trailer[SECTOR_SIZE] = {};
    put32(trailer, 0, 'koly');
    put32(trailer, 4, 4);
    put32(trailer, 8, SECTOR_SIZE);
    put32(trailer, 12, 1);
    put64(trailer, 32, fork.offset);
    put32(trailer, 56, 1);
    put32(trailer, 60, 1);
    [NSUUID.UUID getUUIDBytes:trailer + 64];
    put32(trailer, 80, 2);
    put32(trailer, 84, 32);
    put32(trailer, 88, fork.crc);
    put64(trailer, 216, fork.offset);
    put64(trailer, 224, xml.length);
    put32(trailer, 352, 2);
    put32(trailer, 356, 32);
    put32(trailer, 360, master);
    put32(trailer, 488, whole ? 2 : 1);
    put64(trailer, 492, source.sectors);
    if (options.finished) {
        options.finished(master);
    }
    return write_all(fd, trailer, sizeof(trailer), fork.offset + xml.length, error);
}

static bool copy_sectors(DiskSource *source, write_options options, NSError **error,
                         bool (^write)(const char *data, uint64_t sector, uint64_t count)) {
    NSMutableData *buffer = [NSMutableData dataWithLength:CHUNK_SECTORS * SECTOR_SIZE];
    uint64_t end = source.sectors;
    for (uint64_t sector = 0; sector < end;) {
        bool empty;
        uint64_t count = piece_at(source, sector, end, &empty);
        if (!empty) {
            if (![source read:buffer.mutableBytes at:sector count:count error:error]) {
                return false;
            }
            if (!all_zero(buffer.bytes, count * SECTOR_SIZE) && !write(buffer.bytes, sector, count)) {
                return false;
            }
        }
        sector += count;
        if (options.progress) {
            options.progress(count);
        }
    }
    return true;
}

static bool write_raw(DiskSource *source, int fd, write_options options, NSError **error) {
    if (ftruncate(fd, (off_t)(source.sectors * SECTOR_SIZE))) {
        fail(error, errno);
        return false;
    }
    __block NSError *failure = nil;
    bool result = copy_sectors(source, options, error, ^bool(const char *data, uint64_t sector, uint64_t count) {
        return write_all(fd, data, count * SECTOR_SIZE, sector * SECTOR_SIZE, &failure);
    });
    if (failure && error) {
        *error = failure;
    }
    return result;
}

static bool write_sparse(DiskSource *source, int fd, write_options options, NSError **error) {
    const uint64_t perBand = options.band_size ? options.band_size / SECTOR_SIZE : 2048;
    const uint64_t band = perBand * SECTOR_SIZE, node = 4096;
    if (!perBand || perBand > UINT32_MAX || source.sectors > UINT32_MAX) {
        fail(error, source.sectors > UINT32_MAX ? EFBIG : EINVAL);
        return false;
    }
    __block NSError *failure = nil;
    __block uint64_t position = 0, slot = 0, current = UINT64_MAX, base = 0;
    uint8_t header[4096] = {};
    put32(header, 0, 'sprs');
    put32(header, 4, 3);
    put32(header, 8, (uint32_t)perBand);
    put32(header, 12, 1);
    put32(header, 16, (uint32_t)source.sectors);
    put32(header, 32, (uint32_t)source.sectors);
    if (!write_all(fd, header, sizeof(header), 0, error)) {
        return false;
    }
    __block uint32_t nodes = 0;
    bool result = copy_sectors(source, options, error, ^bool(const char *data, uint64_t sector, uint64_t count) {
        while (count) {
            uint64_t index = sector / perBand, skip = sector % perBand, part = MIN(perBand - skip, count);
            if (index != current) {
                // The first node lists 1008 bands, the others 1010.
                if (slot == (position ? 1010 : 1008)) {
                    uint64_t next = position + node + slot * band;
                    uint8_t link[8], start[4096] = {};
                    put64(link, 0, next);
                    put32(start, 0, 'sprs');
                    put32(start, 8, ++nodes);
                    if (!write_all(fd, link, 8, position + (position ? 0x10 : 0x14), &failure) ||
                        !write_all(fd, start, sizeof(start), next, &failure)) {
                        return false;
                    }
                    position = next;
                    slot = 0;
                }
                uint8_t entry[4];
                put32(entry, 0, (uint32_t)index + 1);
                base = position + node + slot * band;
                if (!write_all(fd, entry, 4, position + (position ? 0x38 : 0x40) + slot * 4, &failure)) {
                    return false;
                }
                if (ftruncate(fd, (off_t)(base + band))) {
                    fail(&failure, errno);
                    return false;
                }
                ++slot;
                current = index;
            }
            if (!write_all(fd, data, part * SECTOR_SIZE, base + skip * SECTOR_SIZE, &failure)) {
                return false;
            }
            data += part * SECTOR_SIZE;
            sector += part;
            count -= part;
        }
        return true;
    });
    if (failure && error) {
        *error = failure;
    }
    return result;
}

static bool write_bundle(DiskSource *source, NSString *path, write_options options, NSError **error) {
    uint64_t band = options.band_size ?: 8 << 20;
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *bands = [path stringByAppendingPathComponent:@"bands"];
    if (![manager createDirectoryAtPath:bands withIntermediateDirectories:YES attributes:nil error:error]) {
        return false;
    }
    NSDictionary *info = @{
        @"CFBundleInfoDictionaryVersion" : @"6.0",
        @"band-size" : @(band),
        @"bundle-backingstore-version" : @1,
        @"diskimage-bundle-type" : @"com.apple.diskimage.sparsebundle",
        @"size" : @(source.sectors * SECTOR_SIZE),
    };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:info
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:error];
    for (NSString *name in @[ @"Info.plist", @"Info.bckup", @"lock", @"token" ]) {
        NSData *content = [name hasPrefix:@"Info"] ? data : NSData.data;
        if (![content writeToFile:[path stringByAppendingPathComponent:name] options:0 error:error]) {
            return false;
        }
    }
    __block NSError *failure = nil;
    __block int fd = -1;
    __block uint64_t current = UINT64_MAX;
    uint64_t perBand = band / SECTOR_SIZE, size = source.sectors * SECTOR_SIZE;
    bool result = copy_sectors(source, options, error, ^bool(const char *bytes, uint64_t sector, uint64_t count) {
        while (count) {
            uint64_t index = sector / perBand, skip = sector % perBand, part = MIN(perBand - skip, count);
            if (index != current) {
                if (fd >= 0) {
                    close(fd);
                }
                NSString *file = [NSString stringWithFormat:@"%@/%llx", bands, index];
                fd = open(file.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
                if (fd < 0 || ftruncate(fd, (off_t)MIN(band, size - index * band))) {
                    fail(&failure, errno);
                    return false;
                }
                current = index;
            }
            if (!write_all(fd, bytes, part * SECTOR_SIZE, skip * SECTOR_SIZE, &failure)) {
                return false;
            }
            bytes += part * SECTOR_SIZE;
            sector += part;
            count -= part;
        }
        return true;
    });
    if (fd >= 0) {
        close(fd);
    }
    if (failure && error) {
        *error = failure;
    }
    return result;
}

bool image_write(DiskSource *source, NSString *path, NSString *format, write_options options, NSError **error) {
    const format_info *info = find_format(format);
    if (!info) {
        fail(error, ENOTSUP);
        return false;
    }
    NSString *temporary = temporary_file(path);
    bool result;
    if (!strcmp(info->name, "UDSB")) {
        result = write_bundle(source, temporary, options, error);
    } else {
        int fd = open(temporary.fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
        if (fd < 0) {
            fail(error, errno);
            return false;
        }
        result = info->chunk                      ? write_udif(source, fd, info->chunk, options, error)
                 : !strcmp(info->name, "UDSP") ? write_sparse(source, fd, options, error)
                                                 : write_raw(source, fd, options, error);
        if (close(fd) && result) {
            fail(error, errno);
            result = false;
        }
    }
    result = result && put_in_place(temporary, path, error);
    if (!result) {
        [NSFileManager.defaultManager removeItemAtPath:temporary error:NULL];
    }
    return result;
}

bool image_verify(DiskImage *image, verify_options options, uint32_t *calculated, uint32_t *expected,
                  NSError **error) {
    const void *trailer = image.trailer.bytes;
    if (!trailer || !get32(trailer, 352)) {
        image_failure(error, IMAGE_NO_CHECKSUM);
        return false;
    }
    if (get32(trailer, 352) != 2) {
        fail(error, ENOTSUP);
        return false;
    }
    NSMutableData *buffer = [NSMutableData dataWithLength:CHUNK_SECTORS * SECTOR_SIZE];
    NSMutableData *checksums = [NSMutableData data];
    for (NSDictionary *table in image.resources[@"blkx"]) {
        const uint8_t *header = [table[@"Data"] bytes];
        NSString *name = table[@"Name"] ?: @"";
        if (options.started) {
            options.started(name);
        }
        uint32_t crc = 0, count = get32(header, 200);
        for (uint32_t i = 0; i < count; ++i) {
            const uint8_t *entry = header + 204 + i * 40;
            uint32_t type = get32(entry, 0);
            uint64_t sector = get64(header, 8) + get64(entry, 8), left = get64(entry, 16);
            // Ignored sectors are not part of the checksum.
            if (type == 2 || type == 0x7ffffffe || type == UINT32_MAX) {
                continue;
            }
            if (!type) {
                crc = crc_zeros(crc, left * SECTOR_SIZE);
                continue;
            }
            while (left) {
                uint64_t part = MIN(left, CHUNK_SECTORS);
                if (![image read:buffer.mutableBytes at:sector count:part error:error]) {
                    return false;
                }
                crc = (uint32_t)crc32(crc, buffer.bytes, (uInt)(part * SECTOR_SIZE));
                sector += part;
                left -= part;
            }
        }
        bool matches = get32(header, 64) != 2 || get32(header, 72) == crc;
        uint8_t word[4];
        put32(word, 0, crc);
        [checksums appendBytes:word length:4];
        if (options.checked) {
            options.checked(name, matches, crc);
        }
    }
    *calculated = (uint32_t)crc32(0, checksums.bytes, (uInt)checksums.length);
    *expected = get32(trailer, 360);
    return true;
}
