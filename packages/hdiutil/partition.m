#import "disk.h"
#include <time.h>
#include <zlib.h>

static NSString *const efi_type = @"C12A7328-F81F-11D2-BA4B-00A0C93EC93B";

static NSDictionary<NSString *, NSString *> *partition_types(void) {
    return @{
        @"48465300-0000-11AA-AA11-00306543ECAC" : @"Apple_HFS",
        @"7C3457EF-0000-11AA-AA11-00306543ECAC" : @"Apple_APFS",
        @"426F6F74-0000-11AA-AA11-00306543ECAC" : @"Apple_Boot",
        @"52414944-0000-11AA-AA11-00306543ECAC" : @"Apple_RAID",
        @"53746F72-6167-11AA-AA11-00306543ECAC" : @"Apple_CoreStorage",
        @"55465300-0000-11AA-AA11-00306543ECAC" : @"Apple_UFS",
        @"EBD0A0A2-B9E5-4433-87C0-68B6B72699C7" : @"Microsoft Basic Data",
        @"E3C9E316-0B5C-4DB8-817D-F92DF00215AE" : @"Microsoft Reserved",
        @"0FC63DAF-8483-4772-8E79-3D69D8477DE4" : @"Linux Filesystem",
        efi_type : @"EFI",
    };
}

@implementation Region
- (NSString *)title {
    return [NSString stringWithFormat:@"%@ (%@ : %u)", _name, _type, _index];
}
@end

static NSUUID *read_guid(const uint8_t *data) {
    const uint8_t bytes[16] = {data[3], data[2], data[1],  data[0],  data[5],  data[4],  data[7],  data[6],
                               data[8], data[9], data[10], data[11], data[12], data[13], data[14], data[15]};
    return [[NSUUID alloc] initWithUUIDBytes:bytes];
}

static void write_guid(uint8_t *data, NSUUID *identifier) {
    uuid_t bytes;
    [identifier getUUIDBytes:bytes];
    static const int order[16] = {3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15};
    for (int i = 0; i < 16; ++i) {
        data[i] = bytes[order[i]];
    }
}

@implementation PartitionMap {
    NSMutableArray<Region *> *list;
}

- (NSArray<Region *> *)regions {
    return list;
}

- (NSString *)contentHint {
    return @{
        @"GUID" : @"GUID_partition_scheme",
        @"Apple" : @"Apple_partition_scheme",
        @"MBR" : @"FDisk_partition_scheme",
    }[_scheme] ?: list.firstObject.type;
}

- (Region *)add:(region_kind)kind name:(NSString *)name type:(NSString *)type start:(uint64_t)start end:(uint64_t)end {
    Region *region = [Region new];
    region.kind = kind;
    region.name = name;
    region.type = type;
    region.start = start;
    region.sectors = end - start;
    [list addObject:region];
    return region;
}

// Fills the gaps up to `end` with free space.
- (void)finish:(uint64_t)end {
    [list sortUsingComparator:^NSComparisonResult(Region *a, Region *b) {
        return a.start < b.start ? NSOrderedAscending : a.start > b.start;
    }];
    uint64_t position = 0;
    for (Region *region in [list copy]) {
        if (region.start > position) {
            [self add:REGION_FREE name:@"" type:@"Apple_Free" start:position end:region.start];
        }
        position = MAX(position, region.start + region.sectors);
    }
    if (position < end) {
        [self add:REGION_FREE name:@"" type:@"Apple_Free" start:position end:end];
    }
    [list sortUsingComparator:^NSComparisonResult(Region *a, Region *b) {
        return a.start < b.start ? NSOrderedAscending : a.start > b.start;
    }];
    unsigned index = 0;
    for (Region *region in list) {
        region.index = index++;
    }
}

- (bool)parseGUID:(DiskSource *)source error:(NSError **)error {
    uint8_t header[SECTOR_SIZE];
    uint64_t total = source.sectors;
    if (total < 68 || ![source read:header at:1 count:1 error:error] || memcmp(header, "EFI PART", 8)) {
        return false;
    }
    uint64_t table = OSReadLittleInt64(header, 72);
    uint32_t count = OSReadLittleInt32(header, 80), size = OSReadLittleInt32(header, 84);
    if (size < 128 || size > 4096 || !count || count > 4096 || table < 2 || table >= total) {
        return false;
    }
    uint64_t length = ((uint64_t)count * size + SECTOR_SIZE - 1) / SECTOR_SIZE;
    if (table + length > total || length > (total - 3) / 2) {
        return false;
    }
    NSMutableData *entries = [NSMutableData dataWithLength:length * SECTOR_SIZE];
    if (![source read:entries.mutableBytes at:table count:length error:error]) {
        return false;
    }
    _scheme = @"GUID";
    [self add:REGION_STRUCTURE name:@"Protective Master Boot Record" type:@"MBR" start:0 end:1];
    [self add:REGION_STRUCTURE name:@"GPT Header" type:@"Primary GPT Header" start:1 end:2];
    [self add:REGION_STRUCTURE name:@"GPT Partition Data" type:@"Primary GPT Table" start:table end:table + length];
    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t *entry = (const uint8_t *)entries.bytes + i * size;
        uint64_t first = OSReadLittleInt64(entry, 32), last = OSReadLittleInt64(entry, 40);
        if (all_zero(entry, 16) || first > last || last >= total) {
            continue;
        }
        size_t characters = 0;
        while (characters < 36 && OSReadLittleInt16(entry, 56 + characters * 2)) {
            ++characters;
        }
        NSString *name = [[NSString alloc] initWithBytes:entry + 56
                                                  length:characters * 2
                                                encoding:NSUTF16LittleEndianStringEncoding];
        NSUUID *type = read_guid(entry);
        Region *region = [self add:REGION_PARTITION
                              name:name ?: @""
                              type:partition_types()[type.UUIDString] ?: type.UUIDString
                             start:first
                               end:last + 1];
        region.typeUUID = type;
        region.UUID = read_guid(entry + 16);
        region.number = i + 1;
    }
    [self add:REGION_STRUCTURE
         name:@"GPT Partition Data"
         type:@"Backup GPT Table"
        start:total - 1 - length
          end:total - 1];
    [self add:REGION_STRUCTURE name:@"GPT Header" type:@"Backup GPT Header" start:total - 1 end:total];
    [self finish:total];
    return true;
}

static NSString *padded_string(const char *data, size_t size) {
    return [[NSString alloc] initWithBytes:data length:strnlen(data, size) encoding:NSMacOSRomanStringEncoding];
}

- (bool)parseApple:(DiskSource *)source error:(NSError **)error {
    char block[SECTOR_SIZE];
    if (source.sectors < 3 || ![source read:block at:0 count:1 error:error] || get16(block, 0) != 'ER' ||
        ![source read:block at:1 count:1 error:error] || get16(block, 0) != 'PM') {
        return false;
    }
    _scheme = @"Apple";
    [self add:REGION_STRUCTURE name:@"Driver Descriptor Map" type:@"DDM" start:0 end:1];
    uint32_t count = get32(block, 4);
    for (uint32_t i = 0; i < count && i + 1 < source.sectors; ++i) {
        if (![source read:block at:i + 1 count:1 error:error]) {
            return false;
        }
        uint64_t start = get32(block, 8), length = get32(block, 12);
        if (get16(block, 0) != 'PM' || !length || start + length > source.sectors) {
            break;
        }
        NSString *type = padded_string(block + 48, 32);
        bool map = [type isEqual:@"Apple_partition_map"], empty = [type isEqual:@"Apple_Free"];
        Region *region = [self add:map     ? REGION_STRUCTURE
                                   : empty ? REGION_FREE
                                           : REGION_PARTITION
                              name:padded_string(block + 16, 32)
                              type:type
                             start:start
                               end:start + length];
        region.number = i + 1;
    }
    [self finish:source.sectors];
    return true;
}

- (bool)parseMaster:(DiskSource *)source error:(NSError **)error {
    uint8_t block[SECTOR_SIZE];
    if (![source read:block at:0 count:1 error:error] || get16(block, 510) != 0x55aa || !memcmp(block + 3, "EXFAT", 5) ||
        !memcmp(block + 54, "FAT", 3) || !memcmp(block + 82, "FAT32", 5) || !memcmp(block + 3, "NTFS", 4)) {
        return false;
    }
    NSDictionary *types = @{
        @0x01 : @"DOS_FAT_12",
        @0x04 : @"DOS_FAT_16",
        @0x06 : @"DOS_FAT_16",
        @0x07 : @"Windows_NTFS",
        @0x0b : @"DOS_FAT_32",
        @0x0c : @"DOS_FAT_32",
        @0x0e : @"DOS_FAT_16",
        @0x82 : @"Linux_Swap",
        @0x83 : @"Linux",
        @0xa8 : @"Apple_UFS",
        @0xab : @"Apple_Boot",
        @0xaf : @"Apple_HFS",
    };
    for (unsigned i = 0; i < 4; ++i) {
        const uint8_t *entry = block + 446 + i * 16;
        uint64_t start = OSReadLittleInt32(entry, 8), length = OSReadLittleInt32(entry, 12);
        if (!entry[4]) {
            continue;
        }
        if ((entry[0] & 0x7f) || !start || !length || start + length > source.sectors) {
            [list removeAllObjects];
            return false;
        }
        Region *region = [self add:REGION_PARTITION
                              name:@""
                              type:types[@(entry[4])] ?: [NSString stringWithFormat:@"0x%02X", entry[4]]
                             start:start
                               end:start + length];
        region.number = i + 1;
    }
    if (!list.count) {
        return false;
    }
    _scheme = @"MBR";
    [self add:REGION_STRUCTURE name:@"Master Boot Record" type:@"MBR" start:0 end:1];
    [self finish:source.sectors];
    return true;
}

- (instancetype)initWithSource:(DiskSource *)source error:(NSError **)error {
    self = [super init];
    list = [NSMutableArray array];
    NSError *failure = nil;
    if ([self parseGUID:source error:&failure] || (!failure && [self parseApple:source error:&failure]) ||
        (!failure && [self parseMaster:source error:&failure])) {
        return self;
    }
    if (failure) {
        if (error) {
            *error = failure;
        }
        return nil;
    }
    _scheme = @"none";
    [list removeAllObjects];
    [self add:REGION_PARTITION
         name:@"whole disk"
         type:[FileSystem probe:source].contentHint ?: @"unknown partition"
        start:0
          end:source.sectors];
    return self;
}
@end

partition_geometry partition_layout(NSString *scheme, uint64_t sectors, uint64_t contents) {
    // The backup of a GUID partition map takes 33 sectors.
    uint64_t start = [scheme isEqual:@"GUID"] ? 40 : [scheme isEqual:@"Apple"] ? 64 : [scheme isEqual:@"MBR"] ? 1 : 0;
    uint64_t end = [scheme isEqual:@"GUID"] ? 33 : 0;
    if (!sectors) {
        return (partition_geometry){start + contents + (end ? end + 4 : 0), start, contents};
    }
    if (sectors <= start + end) {
        return (partition_geometry){sectors, start, 0};
    }
    uint64_t length = sectors - start - end;
    return (partition_geometry){sectors, start, end ? length & ~7ull : length};
}

@interface PartitionedSource : DiskSource
- (instancetype)initWithSectors:(uint64_t)sectors;
- (void)add:(DiskSource *)source at:(uint64_t)start;
@end

@interface DataSource : DiskSource
- (instancetype)initWithData:(NSData *)data;
@end

@implementation DataSource {
    NSData *data;
}
- (instancetype)initWithData:(NSData *)contents {
    self = [super init];
    data = contents;
    return self;
}

- (uint64_t)sectors {
    return data.length / SECTOR_SIZE;
}

- (bool)read:(void *)buffer at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    (void)error;
    memcpy(buffer, (const char *)data.bytes + sector * SECTOR_SIZE, count * SECTOR_SIZE);
    return true;
}

- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty {
    *empty = false;
    return self.sectors - sector;
}
@end

@implementation PartitionedSource {
    uint64_t sectors;
    // Sorted by where they start.
    NSMutableArray<DiskSource *> *parts;
    NSMutableArray<NSNumber *> *starts;
}

- (instancetype)initWithSectors:(uint64_t)count {
    self = [super init];
    sectors = count;
    parts = [NSMutableArray array];
    starts = [NSMutableArray array];
    return self;
}

- (void)add:(DiskSource *)source at:(uint64_t)start {
    [parts addObject:source];
    [starts addObject:@(start)];
}

- (uint64_t)sectors {
    return sectors;
}

- (uint64_t)partAt:(uint64_t)sector source:(DiskSource **)source offset:(uint64_t *)offset {
    *source = nil;
    for (NSUInteger i = 0; i < parts.count; ++i) {
        uint64_t start = starts[i].unsignedLongLongValue;
        if (sector < start) {
            return start - sector;
        }
        if (sector < start + parts[i].sectors) {
            *source = parts[i];
            *offset = sector - start;
            return start + parts[i].sectors - sector;
        }
    }
    return sectors - sector;
}

- (bool)read:(void *)output at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error {
    for (char *buffer = output; count;) {
        DiskSource *part;
        uint64_t offset = 0, length = MIN([self partAt:sector source:&part offset:&offset], count);
        if (!part) {
            memset(buffer, 0, length * SECTOR_SIZE);
        } else if (![part read:buffer at:offset count:length error:error]) {
            return false;
        }
        buffer += length * SECTOR_SIZE;
        sector += length;
        count -= length;
    }
    return true;
}

- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty {
    DiskSource *part;
    uint64_t offset = 0, length = [self partAt:sector source:&part offset:&offset];
    if (!part) {
        *empty = true;
        return length;
    }
    return MIN([part runAt:offset empty:empty], length);
}
@end

static void guid_header(uint8_t *header, uint64_t position, uint64_t other, uint64_t table, uint64_t sectors,
                        NSUUID *identifier, uint32_t crc) {
    memcpy(header, "EFI PART", 8);
    OSWriteLittleInt32(header, 8, 0x10000);
    OSWriteLittleInt32(header, 12, 92);
    OSWriteLittleInt64(header, 24, position);
    OSWriteLittleInt64(header, 32, other);
    OSWriteLittleInt64(header, 40, 34);
    OSWriteLittleInt64(header, 48, sectors - 34);
    write_guid(header + 56, identifier);
    OSWriteLittleInt64(header, 72, table);
    OSWriteLittleInt32(header, 80, 128);
    OSWriteLittleInt32(header, 84, 128);
    OSWriteLittleInt32(header, 88, crc);
    OSWriteLittleInt32(header, 16, (uint32_t)crc32(0, header, 92));
}

static void master_entry(uint8_t *block, uint8_t type, uint64_t sectors) {
    static const uint8_t cylinder[] = {0xfe, 0xff, 0xff};
    memcpy(block + 447, cylinder, 3);
    block[450] = type;
    memcpy(block + 451, cylinder, 3);
    OSWriteLittleInt32(block, 454, 1);
    OSWriteLittleInt32(block, 458, (uint32_t)MIN(sectors - 1, UINT32_MAX));
    put16(block, 510, 0x55aa);
}

static void apple_entry(uint8_t *block, uint32_t count, const char *name, const char *type, uint32_t start,
                        uint32_t length, uint32_t status) {
    put16(block, 0, 'PM');
    put32(block, 4, count);
    put32(block, 8, start);
    put32(block, 12, length);
    strncpy((char *)block + 16, name, 31);
    strncpy((char *)block + 48, type, 31);
    put32(block, 84, length);
    put32(block, 88, status);
}

DiskSource *partitioned_source(NSString *scheme, partition_geometry geometry, NSString *type, DiskSource *contents) {
    if ([scheme isEqual:@"none"]) {
        return [[SliceSource alloc] initWithSource:contents start:0 sectors:geometry.sectors];
    }
    PartitionedSource *result = [[PartitionedSource alloc] initWithSectors:geometry.sectors];
    DiskSource *partition = [[SliceSource alloc] initWithSource:contents start:0 sectors:geometry.length];
    NSMutableData *head = [NSMutableData dataWithLength:geometry.start * SECTOR_SIZE];
    uint8_t *bytes = head.mutableBytes;
    [result add:[[DataSource alloc] initWithData:head] at:0];
    [result add:partition at:geometry.start];
    if ([scheme isEqual:@"MBR"]) {
        master_entry(bytes, [type isEqual:@"Apple_HFS"] ? 0xaf : 0x83, geometry.sectors);
        return result;
    }
    if ([scheme isEqual:@"Apple"]) {
        put16(bytes, 0, 'ER');
        put16(bytes, 2, SECTOR_SIZE);
        put32(bytes, 4, (uint32_t)geometry.sectors);
        apple_entry(bytes + SECTOR_SIZE, 2, "Apple", "Apple_partition_map", 1, 63, 3);
        apple_entry(bytes + SECTOR_SIZE * 2, 2, "disk image", type.UTF8String, (uint32_t)geometry.start,
                    (uint32_t)geometry.length, 0x40000033);
        return result;
    }
    master_entry(bytes, 0xee, geometry.sectors);
    uint8_t *entry = bytes + SECTOR_SIZE * 2;
    NSString *identifier = [partition_types() allKeysForObject:type].firstObject;
    NSUUID *typeUUID = identifier ? [[NSUUID alloc] initWithUUIDString:identifier]
                                  : [[NSUUID alloc] initWithUUIDString:type]
                                        ?: [[NSUUID alloc] initWithUUIDString:@"EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"];
    write_guid(entry, typeUUID);
    write_guid(entry + 16, NSUUID.UUID);
    OSWriteLittleInt64(entry, 32, geometry.start);
    OSWriteLittleInt64(entry, 40, geometry.start + geometry.length - 1);
    NSData *name = [@"disk image" dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
    memcpy(entry + 56, name.bytes, name.length);
    const size_t table = 32 * SECTOR_SIZE;
    uint32_t crc = (uint32_t)crc32(0, entry, (uInt)table);
    NSUUID *disk = NSUUID.UUID;
    guid_header(bytes + SECTOR_SIZE, 1, geometry.sectors - 1, 2, geometry.sectors, disk, crc);
    NSMutableData *tail = [NSMutableData dataWithLength:table + SECTOR_SIZE];
    memcpy(tail.mutableBytes, entry, table);
    guid_header((uint8_t *)tail.mutableBytes + table, geometry.sectors - 1, 1, geometry.sectors - 33, geometry.sectors,
                disk, crc);
    [result add:[[DataSource alloc] initWithData:tail] at:geometry.sectors - 33];
    return result;
}

DiskSource *replaced_source(DiskSource *disk, Region *region, DiskSource *contents) {
    uint64_t end = region.start + region.sectors;
    PartitionedSource *result = [[PartitionedSource alloc] initWithSectors:disk.sectors];
    if (region.start) {
        [result add:[[SliceSource alloc] initWithSource:disk start:0 sectors:region.start] at:0];
    }
    [result add:[[SliceSource alloc] initWithSource:contents start:0 sectors:region.sectors] at:region.start];
    if (end < disk.sectors) {
        [result add:[[SliceSource alloc] initWithSource:disk start:end sectors:disk.sectors - end] at:end];
    }
    return result;
}

@implementation FileSystem
- (NSString *)contentHint {
    if ([_type isEqual:@"hfs"]) {
        return @"Apple_HFS";
    }
    return @{@"apfs" : @"Apple_APFS", @"cd9660" : @"Apple_ISO", @"msdos" : @"DOS_FAT_32", @"exfat" : @"Windows_NTFS"}[_type];
}

+ (instancetype)named:(NSString *)name {
    NSDictionary<NSString *, NSArray<NSString *> *> *names = @{
        @"HFS+" : @[ @"HFS+", @"HFS", @"Mac OS Extended" ],
        @"Journaled HFS+" : @[ @"Journaled HFS+", @"HFS+J", @"JHFS+", @"Mac OS Extended (Journaled)" ],
        @"Case-sensitive HFS+" : @[ @"Case-sensitive HFS+", @"HFSX", @"Mac OS Extended (Case-sensitive)" ],
        @"Case-sensitive Journaled HFS+" :
            @[ @"Case-sensitive Journaled HFS+", @"JHFS+X", @"JHFSX", @"Mac OS Extended (Case-sensitive, Journaled)" ],
        @"APFS" : @[ @"APFS" ],
        @"Case-sensitive APFS" : @[ @"Case-sensitive APFS", @"APFSX", @"APFS (Case-sensitive)" ],
        @"MS-DOS" : @[ @"MS-DOS", @"MS-DOS FAT12", @"MS-DOS FAT16", @"MS-DOS FAT32", @"FAT32", @"MS-DOS (FAT)" ],
        @"ExFAT" : @[ @"ExFAT" ],
        @"UDF" : @[ @"UDF" ],
    };
    for (NSString *canonical in names) {
        for (NSString *alias in names[canonical]) {
            if ([alias caseInsensitiveCompare:name]) {
                continue;
            }
            FileSystem *system = [FileSystem new];
            system.name = canonical;
            system.type = [canonical containsString:@"HFS"]    ? @"hfs"
                          : [canonical containsString:@"APFS"] ? @"apfs"
                          : [canonical isEqual:@"MS-DOS"]      ? @"msdos"
                                                               : canonical.lowercaseString;
            system.caseSensitive = [canonical hasPrefix:@"Case-sensitive"];
            system.journaled = [canonical containsString:@"Journaled"];
            system.blockSize = 4096;
            return system;
        }
    }
    return nil;
}

static bool read_bytes(DiskSource *source, void *buffer, uint64_t offset, size_t size) {
    uint64_t first = offset / SECTOR_SIZE, last = (offset + size + SECTOR_SIZE - 1) / SECTOR_SIZE;
    if (last > source.sectors || last < first) {
        return false;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(last - first) * SECTOR_SIZE];
    if (![source read:data.mutableBytes at:first count:last - first error:NULL]) {
        return false;
    }
    memcpy(buffer, (const char *)data.bytes + offset % SECTOR_SIZE, size);
    return true;
}

// The volume is named by the key of the first catalog record, that of the root folder.
static NSString *hfs_name(DiskSource *source, const void *header, uint32_t blockSize) {
    const char *catalog = (const char *)header + 272;
    char buffer[14 + 32];
    uint64_t start = (uint64_t)get32(catalog, 16) * blockSize;
    if (!read_bytes(source, buffer, start, sizeof(buffer))) {
        return nil;
    }
    uint64_t offset = (uint64_t)get32(buffer, 24) * get16(buffer, 32);
    for (int i = 0; i < 8; ++i) {
        uint64_t length = (uint64_t)get32(catalog, 20 + i * 8) * blockSize;
        if (offset < length) {
            offset += (uint64_t)get32(catalog, 16 + i * 8) * blockSize;
            char key[14 + 8 + 255 * 2];
            if (!read_bytes(source, key, offset, sizeof(key)) || get32(key, 16) != 1 || get16(key, 20) > 255) {
                return nil;
            }
            NSString *name = [[NSString alloc] initWithBytes:key + 22
                                                      length:get16(key, 20) * 2u
                                                    encoding:NSUTF16BigEndianStringEncoding];
            return [name stringByReplacingOccurrencesOfString:@"/" withString:@":"];
        }
        offset -= length;
    }
    return nil;
}

// Looks up the block of the virtual object `identifier`.
static uint64_t apfs_object(DiskSource *source, uint32_t blockSize, uint64_t map, uint64_t identifier) {
    NSMutableData *block = [NSMutableData dataWithLength:blockSize];
    uint8_t *node = block.mutableBytes;
    if (!read_bytes(source, node, map * blockSize, blockSize)) {
        return 0;
    }
    uint64_t address = OSReadLittleInt64(node, 48);
    for (int depth = 0; depth < 16; ++depth) {
        if (!read_bytes(source, node, address * blockSize, blockSize)) {
            return 0;
        }
        uint16_t flags = OSReadLittleInt16(node, 32);
        uint32_t count = OSReadLittleInt32(node, 36);
        size_t table = 56 + OSReadLittleInt16(node, 40), keys = table + OSReadLittleInt16(node, 42);
        size_t values = blockSize - (flags & 1 ? 40 : 0);
        address = 0;
        for (uint32_t i = 0; i < count && table + i * 4 + 4 <= blockSize; ++i) {
            size_t key = keys + OSReadLittleInt16(node, table + i * 4);
            size_t value = OSReadLittleInt16(node, table + i * 4 + 2);
            if (key + 16 > blockSize || value > values || value < 8) {
                return 0;
            }
            uint64_t object = OSReadLittleInt64(node, key);
            if (object > identifier) {
                break;
            }
            if (flags & 2) {
                if (object == identifier && value >= 16) {
                    address = OSReadLittleInt64(node, values - value + 8);
                }
            } else {
                address = OSReadLittleInt64(node, values - value);
            }
        }
        if (flags & 2 || !address) {
            return address;
        }
    }
    return 0;
}

static FileSystem *probe_apfs(DiskSource *source, const uint8_t *header) {
    FileSystem *system = [FileSystem named:@"APFS"];
    uint32_t blockSize = OSReadLittleInt32(header, 36);
    if (blockSize < 4096 || blockSize > 65536) {
        return nil;
    }
    system.blockSize = blockSize;
    system.size = OSReadLittleInt64(header, 40) * blockSize;
    NSMutableData *current = [NSMutableData dataWithBytes:header length:4096];
    NSMutableData *block = [NSMutableData dataWithLength:4096];
    // The newest superblock is one of the checkpoint descriptors.
    uint32_t count = OSReadLittleInt32(header, 104) & INT32_MAX;
    uint64_t base = OSReadLittleInt64(header, 112);
    for (uint32_t i = 0; i < count && i < 65536; ++i) {
        const uint8_t *bytes = block.bytes;
        if (!read_bytes(source, block.mutableBytes, (base + i) * blockSize, 4096)) {
            break;
        }
        if (!memcmp(bytes + 32, "NXSB", 4) && OSReadLittleInt64(bytes, 16) > OSReadLittleInt64(current.bytes, 16)) {
            [current setData:block];
        }
    }
    uint64_t map = OSReadLittleInt64(current.bytes, 160), volume = OSReadLittleInt64(current.bytes, 184);
    for (int i = 1; i < 100; ++i) {
        if (OSReadLittleInt64(current.bytes, 184 + (size_t)i * 8)) {
            system.multipleVolumes = true;
            break;
        }
    }
    uint64_t address = volume ? apfs_object(source, blockSize, map, volume) : 0;
    const uint8_t *bytes = block.bytes;
    if (address && read_bytes(source, block.mutableBytes, address * blockSize, 4096) && !memcmp(bytes + 32, "APSB", 4)) {
        system.volumeName = [[NSString alloc] initWithBytes:bytes + 704
                                                     length:strnlen((const char *)bytes + 704, 256)
                                                   encoding:NSUTF8StringEncoding];
        system.caseSensitive = !(OSReadLittleInt64(bytes, 56) & 1);
        if (system.caseSensitive) {
            system.name = @"Case-sensitive APFS";
        }
    }
    return system;
}

+ (instancetype)probe:(DiskSource *)source {
    uint8_t header[4096];
    if (source.sectors < 8 || ![source read:header at:0 count:8 error:NULL]) {
        return nil;
    }
    if (!memcmp(header + 32, "NXSB", 4)) {
        return probe_apfs(source, header);
    }
    uint16_t signature = get16(header, 1024);
    if (signature == 'H+' || signature == 'HX') {
        const uint8_t *volume = header + 1024;
        uint32_t blockSize = get32(volume, 40);
        if (blockSize < 512 || blockSize & (blockSize - 1)) {
            return nil;
        }
        uint8_t compare = 0;
        if (signature == 'HX') {
            read_bytes(source, &compare, (uint64_t)get32(volume, 288) * blockSize + 14 + 37, 1);
        }
        bool sensitive = compare == 0xbc, journaled = get32(volume, 4) & 0x2000;
        NSString *name = [NSString stringWithFormat:@"%@%@HFS+", sensitive ? @"Case-sensitive " : @"",
                                                    journaled ? @"Journaled " : @""];
        FileSystem *system = [FileSystem named:name];
        system.blockSize = blockSize;
        system.size = (uint64_t)get32(volume, 44) * blockSize;
        system.volumeName = hfs_name(source, volume, blockSize);
        return system;
    }
    FileSystem *system = [FileSystem new];
    system.size = source.sectors * SECTOR_SIZE;
    uint8_t descriptor[SECTOR_SIZE];
    if (!memcmp(header + 3, "EXFAT   ", 8)) {
        system.type = @"exfat";
        system.name = @"ExFAT";
    } else if (!memcmp(header + 82, "FAT32", 5) || !memcmp(header + 54, "FAT1", 4)) {
        system.type = @"msdos";
        system.name = @"MS-DOS";
    } else if (source.sectors > 64 && [source read:descriptor at:64 count:1 error:NULL] &&
               !memcmp(descriptor + 1, "CD001", 5)) {
        system.type = @"cd9660";
        system.name = @"ISO9660";
        NSString *name = [[NSString alloc] initWithBytes:descriptor + 40 length:32 encoding:NSASCIIStringEncoding];
        system.volumeName = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    } else {
        return nil;
    }
    return system;
}
@end
