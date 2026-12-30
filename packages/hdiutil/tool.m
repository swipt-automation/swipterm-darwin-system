#import "disk.h"
#include <errno.h>
#include <fts.h>
#include <sys/stat.h>
#include <unistd.h>

// The part of an image that storaged can write a folder to.
static Region *writable_region(DiskImage *image, FileSystem **system) {
    if (!format_writable(image.format)) {
        return nil;
    }
    Region *result = nil;
    for (Region *region in [[PartitionMap alloc] initWithSource:image error:NULL].regions) {
        if (region.kind != REGION_PARTITION) {
            continue;
        }
        DiskSource *slice = [[SliceSource alloc] initWithSource:image start:region.start sectors:region.sectors];
        FileSystem *found = [FileSystem probe:slice];
        if (![found.type isEqual:@"hfs"] && ![found.type isEqual:@"apfs"]) {
            continue;
        }
        if (result) {
            return nil;
        }
        if ([found.type isEqual:@"apfs"] && (!found.volumeName || found.multipleVolumes)) {
            return nil;
        }
        result = region;
        *system = found;
    }
    return result;
}

static int own(NSString *path, const struct stat *info) {
    char *paths[] = {(char *)path.fileSystemRepresentation, NULL};
    FTS *stream = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!stream) {
        return errno;
    }
    int code = 0;
    for (FTSENT *entry; !code && (entry = fts_read(stream));) {
        if (entry->fts_info != FTS_DP && lchown(entry->fts_path, info->st_uid, info->st_gid)) {
            code = errno;
        }
    }
    fts_close(stream);
    return code;
}

static int update(NSString *path, NSString *folder, NSError **error) {
    DiskImage *image = [DiskImage open:path error:error];
    FileSystem *system = nil;
    Region *region = image ? writable_region(image, &system) : nil;
    if (!region) {
        return image ? EROFS : 0;
    }
    struct stat info;
    if (stat(path.fileSystemRepresentation, &info)) {
        return errno;
    }
    NSString *contents = temporary_file(path), *result = temporary_file(path);
    if (![NSData.data writeToFile:contents options:NSDataWritingWithoutOverwriting error:error]) {
        return 0;
    }
    build_options options = {};
    bool done = file_system_build(system, folder, contents, region.sectors, options, error);
    DiskSource *source = done ? [[FileSource alloc] initWithPath:contents error:error] : nil;
    if (source) {
        write_options writing = {.band_size = image.kind == KIND_BUNDLE ? image.bandSize : 0};
        done = image_write(replaced_source(image, region, source), result, image.format, writing, error);
        int code = done ? own(result, &info) : 0;
        if (!code && done && chmod(result.fileSystemRepresentation, info.st_mode & ALLPERMS)) {
            code = errno;
        }
        if (code) {
            fail(error, code);
        } else if (done) {
            put_in_place(result, path, error);
        }
        [NSFileManager.defaultManager removeItemAtPath:result error:NULL];
    }
    unlink(contents.fileSystemRepresentation);
    return 0;
}

// What storaged says about an image without reading it itself.
static NSDictionary *probe(DiskImage *image) {
    NSMutableDictionary *result = [@{@"size" : @(image.sectors * SECTOR_SIZE)} mutableCopy];
    FileSystem *system = nil;
    result[@"writable"] = writable_region(image, &system) != nil ? @YES : @NO;
    for (Region *region in [[PartitionMap alloc] initWithSource:image error:NULL].regions) {
        FileSystem *found = region.kind == REGION_PARTITION
                                ? [FileSystem probe:[[SliceSource alloc] initWithSource:image
                                                                                  start:region.start
                                                                                sectors:region.sectors]]
                                : nil;
        if ([found.type isEqual:@"hfs"] || [found.type isEqual:@"apfs"]) {
            result[@"content"] = region.typeUUID.UUIDString ?: region.type;
            result[@"kind"] = found.type;
            result[@"name"] = found.volumeName;
            result[@"caseSensitive"] = @(found.caseSensitive);
            result[@"journaled"] = @(found.journaled);
            break;
        }
    }
    return result;
}

// Works for storaged and exits with an error number.
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) {
            return EINVAL;
        }
        NSString *operation = @(argv[1]), *path = @(argv[2]);
        NSError *error = nil;
        int code = 0;
        if ([operation isEqual:@"probe"] && argc == 4) {
            DiskImage *image = [DiskImage open:path error:&error];
            if (image) {
                NSData *data = [NSPropertyListSerialization dataWithPropertyList:probe(image)
                                                                          format:NSPropertyListBinaryFormat_v1_0
                                                                         options:0
                                                                           error:&error];
                [data writeToFile:@(argv[3]) options:0 error:&error];
            }
        } else if ([operation isEqual:@"raw"] && argc == 4) {
            DiskImage *image = [DiskImage open:path error:&error];
            if (image) {
                image_write(image, @(argv[3]), @"UDRW", (write_options){}, &error);
            }
        } else if ([operation isEqual:@"update"] && argc == 4) {
            code = update(path, @(argv[3]), &error);
        } else {
            code = EINVAL;
        }
        if (code || !error) {
            return code;
        }
        NSError *cause = error.userInfo[NSUnderlyingErrorKey] ?: error;
        return [cause.domain isEqual:NSPOSIXErrorDomain] ? (int)cause.code : EINVAL;
    }
}
