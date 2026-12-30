#pragma once
#import <Foundation/Foundation.h>
#include <libkern/OSByteOrder.h>

#define SECTOR_SIZE 512
#define CHUNK_SECTORS 2048

#define IMAGE_ERROR_DOMAIN @"DiskImageErrorDomain"

typedef NS_ENUM(NSInteger, image_error) {
    IMAGE_NOT_RECOGNIZED = 1,
    IMAGE_CORRUPT,
    IMAGE_NO_CHECKSUM,
    IMAGE_TOO_SMALL,
    IMAGE_NO_FILE_SYSTEM,
};

static inline id fail(NSError **error, int code) {
    if (error) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
    }
    return nil;
}

id image_failure(NSError **error, image_error code);

static inline uint16_t get16(const void *data, size_t offset) { return OSReadBigInt16(data, offset); }
static inline uint32_t get32(const void *data, size_t offset) { return OSReadBigInt32(data, offset); }
static inline uint64_t get64(const void *data, size_t offset) { return OSReadBigInt64(data, offset); }
static inline void put16(void *data, size_t offset, uint16_t value) { OSWriteBigInt16(data, offset, value); }
static inline void put32(void *data, size_t offset, uint32_t value) { OSWriteBigInt32(data, offset, value); }
static inline void put64(void *data, size_t offset, uint64_t value) { OSWriteBigInt64(data, offset, value); }

bool read_all(int fd, void *buffer, size_t size, uint64_t offset, NSError **error);
bool write_all(int fd, const void *buffer, size_t size, uint64_t offset, NSError **error);
bool all_zero(const void *data, size_t size);

@interface DiskSource : NSObject
@property(readonly) uint64_t sectors;
- (bool)read:(void *)buffer at:(uint64_t)sector count:(uint64_t)count error:(NSError **)error;
// The sectors from `sector` on that are alike: `empty` is set if they are known to be zero.
- (uint64_t)runAt:(uint64_t)sector empty:(bool *)empty;
@end

@interface FileSource : DiskSource
- (instancetype)initWithPath:(NSString *)path error:(NSError **)error;
@end

// A part of another source, padded with zeros where it ends before the part does.
@interface SliceSource : DiskSource
- (instancetype)initWithSource:(DiskSource *)source start:(uint64_t)start sectors:(uint64_t)sectors;
@end

typedef NS_ENUM(int, image_kind) { KIND_RAW, KIND_UDIF, KIND_SPARSE, KIND_BUNDLE };

@interface DiskImage : DiskSource
@property(readonly) NSString *path;
@property(readonly) image_kind kind;
@property(readonly) NSString *format;
// The resources of a UDIF image by type.
@property(readonly) NSDictionary<NSString *, NSArray<NSDictionary *> *> *resources;
// The last sectors of a UDIF image.
@property(readonly) NSData *trailer;
@property(readonly) uint64_t dataLength;
@property(readonly) uint64_t bandSize;
+ (instancetype)open:(NSString *)path error:(NSError **)error;
+ (bool)isEncrypted:(NSString *)path information:(NSDictionary **)information error:(NSError **)error;
@end

typedef NS_ENUM(int, region_kind) { REGION_PARTITION, REGION_FREE, REGION_STRUCTURE };

@interface Region : NSObject
@property region_kind kind;
@property(copy) NSString *name;
// The content hint, such as Apple_HFS.
@property(copy) NSString *type;
@property(copy) NSUUID *typeUUID;
@property(copy) NSUUID *UUID;
@property uint64_t start;
@property uint64_t sectors;
// The number of the partition, or 0.
@property unsigned number;
// How the table of the region is titled in a UDIF image.
@property(readonly) NSString *title;
@property unsigned index;
@end

@interface PartitionMap : NSObject
// GUID, Apple, MBR or none.
@property(readonly) NSString *scheme;
@property(readonly) NSString *contentHint;
@property(readonly) NSArray<Region *> *regions;
- (instancetype)initWithSource:(DiskSource *)source error:(NSError **)error;
@end

typedef struct {
    uint64_t sectors;
    uint64_t start;
    uint64_t length;
} partition_geometry;

// Lays out one partition. `scheme` is as in PartitionMap. If `sectors` is 0 the disk is made to fit `contents`.
partition_geometry partition_layout(NSString *scheme, uint64_t sectors, uint64_t contents);
// A disk whose only partition holds `contents`.
DiskSource *partitioned_source(NSString *scheme, partition_geometry geometry, NSString *type, DiskSource *contents);
// `disk` with other contents in the partition `region`.
DiskSource *replaced_source(DiskSource *disk, Region *region, DiskSource *contents);

@interface FileSystem : NSObject
// hfs, apfs, or what else was recognized.
@property(copy) NSString *type;
@property(copy) NSString *name;
@property(copy) NSString *volumeName;
@property bool caseSensitive;
@property bool journaled;
@property bool multipleVolumes;
@property uint32_t blockSize;
@property uint64_t size;
@property(readonly) NSString *contentHint;
+ (instancetype)probe:(DiskSource *)source;
// The file system with a name of the -fs option.
+ (instancetype)named:(NSString *)name;
@end

typedef struct {
    // Whether files keep their owners.
    bool owners;
    bool skip_unreadable;
    void (^copied)(NSString *path);
} build_options;

// Makes a file system with the contents of `folder`, if given, in a new file. If `sectors` is 0 it is made to fit.
bool file_system_build(FileSystem *system, NSString *folder, NSString *path, uint64_t sectors, build_options options,
                       NSError **error);
bool hfs_build(FileSystem *system, NSString *folder, NSString *path, uint64_t sectors, build_options options,
               NSError **error);
bool apfs_build(FileSystem *system, NSString *folder, NSString *path, uint64_t sectors, build_options options,
                NSError **error);

typedef struct {
    // The compression level of zlib, or 0.
    int level;
    uint64_t band_size;
    NSDictionary *resources;
    void (^reading)(NSString *name);
    void (^checked)(NSString *name, uint32_t crc);
    void (^finished)(uint32_t crc);
    void (^progress)(uint64_t sectors);
} write_options;

NSString *format_description(NSString *format);
bool format_writable(NSString *format);
// Writes an image and puts it in the place of what `path` was.
bool image_write(DiskSource *source, NSString *path, NSString *format, write_options options, NSError **error);

typedef struct {
    void (^started)(NSString *name);
    void (^checked)(NSString *name, bool valid, uint32_t crc);
} verify_options;

// Calculates the checksum of a UDIF image and compares it to the expected one.
bool image_verify(DiskImage *image, verify_options options, uint32_t *calculated, uint32_t *expected, NSError **error);
uint32_t crc_zeros(uint32_t crc, uint64_t size);
// The next piece of `source` that is read at once, from `sector` on.
uint64_t piece_at(DiskSource *source, uint64_t sector, uint64_t end, bool *empty);

NSString *temporary_file(NSString *path);
bool put_in_place(NSString *temporary, NSString *path, NSError **error);
