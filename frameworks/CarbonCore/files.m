#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#define EXPORT SWIPTERM_EXPORT

// A reference is copied by value. Store device, inode, and a path key in it
// and keep the names outside the fixed 80-byte FSRef.
typedef struct {
    dev_t device;
    ino_t inode;
    NSUInteger key;
    BOOL link;
} FileIdentity;

static NSMutableDictionary *paths(void) {
    static NSMutableDictionary *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMutableDictionary dictionary]; });
    return table;
}

static OSErr status(void) {
    switch (errno) {
    case ENOENT:
        return fnfErr;
    case ENOATTR:
        return errFSForkNotFound;
    case EBADF:
        return rfNumErr;
    case EEXIST:
        return dupFNErr;
    case EACCES:
    case EPERM:
        return permErr;
    case EROFS:
        return wPrErr;
    case ENOSPC:
        return dskFulErr;
    case ENOMEM:
        return memFullErr;
    case EINVAL:
        return paramErr;
    default:
        return ioErr;
    }
}

typedef struct {
    OSStatus code;
    const char *name;
    const char *comment;
} status_description;

// The codes that this framework returns.
static const status_description descriptions[] = {
#define STATUS(name, comment) {name, #name, comment}
    STATUS(noErr, "Call succeeded with no error"),
    STATUS(dskFulErr, "disk full"),
    STATUS(ioErr, "I/O error (bummers)"),
    STATUS(posErr, "tried to position to before start of file (r/w)"),
    STATUS(eofErr, "End of file"),
    STATUS(tmfoErr, "too many files open"),
    STATUS(fnfErr, "File not found"),
    STATUS(wPrErr, "diskette is write protected."),
    STATUS(dupFNErr, "duplicate filename (rename)"),
    STATUS(paramErr, "error in user parameter list"),
    STATUS(rfNumErr, "refnum error"),
    STATUS(permErr, "permissions error (on file open)"),
    STATUS(memFullErr, "Not enough room in heap zone /"),
    STATUS(nilHandleErr, "Master Pointer was NIL in HandleZone or other"),
    STATUS(resNotFound, "Resource not found"),
    STATUS(mapReadErr, "map inconsistent with operation"),
    STATUS(handlerNotFoundErr, "handler not found"),
    STATUS(pathTooLongErr, ""),
#undef STATUS
};

static status_description describe(OSStatus code) {
    for (size_t index = 0; index < sizeof(descriptions) / sizeof(*descriptions); index++) {
        if (descriptions[index].code == code) {
            return descriptions[index];
        }
    }
    return (status_description){code, "", ""};
}

EXPORT const char *GetMacOSStatusErrorString(OSStatus code) {
    return describe(code).name;
}

EXPORT const char *GetMacOSStatusCommentString(OSStatus code) {
    return describe(code).comment;
}

EXPORT OSStatus FSPathMakeRefWithOptions(const UInt8 *input, OptionBits options, FSRef *ref, Boolean *isDirectory) {
    if (!input || !ref) {
        return paramErr;
    }
    BOOL link = options & kFSPathMakeRefDoNotFollowLeafSymlink;
    struct stat st;
    const char *path = (const char *)input;
    if ((link ? lstat : stat)(path, &st)) {
        return status();
    }
    NSString *name = [NSString stringWithUTF8String:path];
    if (!name.isAbsolutePath) {
        name = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:name];
    }
    if (!link) {
        name = name.stringByResolvingSymlinksInPath;
    }
    FileIdentity identity = {st.st_dev, st.st_ino, name.hash, link};
    @synchronized(paths()) {
        while (paths()[@(identity.key)] && ![paths()[@(identity.key)] isEqual:name]) {
            ++identity.key;
        }
        paths()[@(identity.key)] = name;
    }
    memset(ref, 0, sizeof(*ref));
    memcpy(ref, &identity, sizeof(identity));
    if (isDirectory) {
        *isDirectory = S_ISDIR(st.st_mode);
    }
    return noErr;
}

EXPORT OSStatus FSPathMakeRef(const UInt8 *path, FSRef *ref, Boolean *directory) {
    return FSPathMakeRefWithOptions(path, 0, ref, directory);
}

static NSString *file_path(const FSRef *ref) {
    if (!ref) {
        return nil;
    }
    FileIdentity identity;
    memcpy(&identity, ref, sizeof(identity));
    NSString *path;
    @synchronized(paths()) {
        path = paths()[@(identity.key)];
    }
    struct stat st;
    if (!path || (identity.link ? lstat : stat)(path.fileSystemRepresentation, &st) || st.st_dev != identity.device ||
        st.st_ino != identity.inode) {
        return nil;
    }
    return path;
}

EXPORT OSStatus FSRefMakePath(const FSRef *ref, UInt8 *buffer, UInt32 size) {
    NSString *path = file_path(ref);
    if (!path) {
        return fnfErr;
    }
    return [path getFileSystemRepresentation:(char *)buffer maxLength:size] ? noErr : pathTooLongErr;
}

EXPORT OSErr FSCompareFSRefs(const FSRef *a, const FSRef *b) {
    FileIdentity first, second;
    memcpy(&first, a, sizeof(first));
    memcpy(&second, b, sizeof(second));
    return first.device == second.device && first.inode == second.inode ? noErr : errFSRefsDifferent;
}

static NSString *child_path(const FSRef *parent, UniCharCount count, const UniChar *characters) {
    NSString *name = [NSString stringWithCharacters:characters length:count];
    if (!count || [name containsString:@"/"] || [name isEqual:@".."] || [name isEqual:@"."]) {
        return nil;
    }
    return [file_path(parent) stringByAppendingPathComponent:name];
}

EXPORT OSErr FSMakeFSRefUnicode(const FSRef *parent, UniCharCount count, const UniChar *name, TextEncoding encoding,
                                FSRef *ref) {
    (void)encoding;
    NSString *path = child_path(parent, count, name);
    return path ? (OSErr)FSPathMakeRef((const UInt8 *)path.fileSystemRepresentation, ref, nullptr) : fnfErr;
}

static const int64_t epoch = 2082844800LL;

static UTCDateTime utc(struct timespec time) {
    uint64_t seconds = time.tv_sec + epoch;
    return (UTCDateTime){(UInt16)(seconds >> 32), (UInt32)seconds, (UInt16)((time.tv_nsec * 65536LL) / 1000000000)};
}

static struct timespec unix_time(UTCDateTime time) {
    return (struct timespec){(((int64_t)time.highSeconds << 32) | time.lowSeconds) - epoch,
                             time.fraction * 1000000000LL / 65536};
}

EXPORT OSStatus ConvertUTCToLocalDateTime(const UTCDateTime *input, LocalDateTime *output) {
    struct timespec time = unix_time(*input);
    struct tm local;
    if (!localtime_r(&time.tv_sec, &local)) {
        return paramErr;
    }
    time.tv_sec += local.tm_gmtoff;
    UTCDateTime result = utc(time);
    memcpy(output, &result, sizeof(result));
    return noErr;
}

EXPORT OSStatus ConvertLocalToUTCDateTime(const LocalDateTime *input, UTCDateTime *output) {
    UTCDateTime value;
    memcpy(&value, input, sizeof(value));
    struct timespec time = unix_time(value);
    struct tm local;
    if (!gmtime_r(&time.tv_sec, &local)) {
        return paramErr;
    }
    local.tm_isdst = -1;
    time.tv_sec = mktime(&local);
    *output = utc(time);
    return noErr;
}

static OSErr unicode_name(NSString *name, HFSUniStr255 *out) {
    if (!out || name.length > 255) {
        return paramErr;
    }
    out->length = (UInt16)name.length;
    [name getCharacters:out->unicode range:NSMakeRange(0, name.length)];
    return noErr;
}

EXPORT OSErr FSGetCatalogInfo(const FSRef *ref, FSCatalogInfoBitmap fields, FSCatalogInfo *out, HFSUniStr255 *name,
                              FSSpecPtr spec, FSRef *parent) {
    (void)spec;
    NSString *path = file_path(ref);
    if (!path) {
        return fnfErr;
    }
    if (name) {
        unicode_name(path.lastPathComponent, name);
    }
    NSString *directory = path.stringByDeletingLastPathComponent;
    if (parent) {
        FSPathMakeRef((const UInt8 *)directory.fileSystemRepresentation, parent, nullptr);
    }
    if (!out) {
        return noErr;
    }
    struct stat st, above;
    const char *file = path.fileSystemRepresentation;
    if (lstat(file, &st)) {
        return status();
    }
    memset(out, 0, sizeof(*out));
    if (!stat(directory.fileSystemRepresentation, &above)) {
        out->parentDirID = (UInt32)above.st_ino;
    }
    out->nodeID = (UInt32)st.st_ino;
    out->volume = (FSVolumeRefNum)st.st_dev;
    out->nodeFlags =
        (S_ISDIR(st.st_mode) ? kFSNodeIsDirectoryMask : 0) | ((st.st_flags & UF_IMMUTABLE) ? kFSNodeLockedMask : 0);
    out->permissions.userID = st.st_uid;
    out->permissions.groupID = st.st_gid;
    out->permissions.mode = st.st_mode;
    out->createDate = utc(st.st_birthtimespec);
    out->contentModDate = utc(st.st_mtimespec);
    out->attributeModDate = utc(st.st_ctimespec);
    out->accessDate = utc(st.st_atimespec);
    out->dataLogicalSize = st.st_size;
    out->dataPhysicalSize = st.st_blocks * 512;
    ssize_t size = getxattr(file, XATTR_RESOURCEFORK_NAME, nullptr, 0, 0, XATTR_NOFOLLOW);
    if (size > 0) {
        out->rsrcLogicalSize = out->rsrcPhysicalSize = size;
    }
    if (fields & (kFSCatInfoFinderInfo | kFSCatInfoFinderXInfo)) {
        uint8_t finder[32] = {};
        if (getxattr(file, XATTR_FINDERINFO_NAME, finder, sizeof(finder), 0, XATTR_NOFOLLOW) > 0) {
            memcpy(out->finderInfo, finder, 16);
            memcpy(out->extFinderInfo, finder + 16, 16);
        }
    }
    return noErr;
}

EXPORT OSErr FSSetCatalogInfo(const FSRef *ref, FSCatalogInfoBitmap fields, const FSCatalogInfo *info) {
    NSString *path = file_path(ref);
    if (!path || !info) {
        return paramErr;
    }
    const char *file = path.fileSystemRepresentation;
    if (fields & (kFSCatInfoFinderInfo | kFSCatInfoFinderXInfo)) {
        uint8_t finder[32] = {};
        getxattr(file, XATTR_FINDERINFO_NAME, finder, sizeof(finder), 0, XATTR_NOFOLLOW);
        if (fields & kFSCatInfoFinderInfo) {
            memcpy(finder, info->finderInfo, 16);
        }
        if (fields & kFSCatInfoFinderXInfo) {
            memcpy(finder + 16, info->extFinderInfo, 16);
        }
        if (setxattr(file, XATTR_FINDERINFO_NAME, finder, sizeof(finder), 0, XATTR_NOFOLLOW)) {
            return status();
        }
    }
    if (fields & (kFSCatInfoContentMod | kFSCatInfoAccessDate)) {
        struct timespec times[2] = {{0, UTIME_OMIT}, {0, UTIME_OMIT}};
        if (fields & kFSCatInfoAccessDate) {
            times[0] = unix_time(info->accessDate);
        }
        if (fields & kFSCatInfoContentMod) {
            times[1] = unix_time(info->contentModDate);
        }
        if (utimensat(AT_FDCWD, file, times, AT_SYMLINK_NOFOLLOW)) {
            return status();
        }
    }
    if (fields & kFSCatInfoCreateDate) {
        struct timespec birth = unix_time(info->createDate);
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:birth.tv_sec + birth.tv_nsec / 1e9];
        if (![NSFileManager.defaultManager setAttributes:@{NSFileCreationDate : date} ofItemAtPath:path error:nil]) {
            return ioErr;
        }
    }
    if ((fields & kFSCatInfoPermissions) && chmod(file, info->permissions.mode)) {
        return status();
    }
    if (fields & kFSCatInfoNodeFlags) {
        struct stat st;
        if (lstat(file, &st)) {
            return status();
        }
        unsigned flags = info->nodeFlags & kFSNodeLockedMask ? st.st_flags | UF_IMMUTABLE : st.st_flags & ~UF_IMMUTABLE;
        if (flags != st.st_flags && lchflags(file, flags)) {
            return status();
        }
    }
    return noErr;
}

EXPORT OSErr FSCreateFileUnicode(const FSRef *parent, UniCharCount length, const UniChar *name,
                                 FSCatalogInfoBitmap fields, const FSCatalogInfo *info, FSRef *out, FSSpecPtr spec) {
    (void)spec;
    NSString *path = child_path(parent, length, name);
    if (!path) {
        return paramErr;
    }
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY, 0666);
    if (fd < 0) {
        return status();
    }
    close(fd);
    FSRef local;
    if (!out) {
        out = &local;
    }
    OSErr result = (OSErr)FSPathMakeRef((const UInt8 *)path.fileSystemRepresentation, out, nullptr);
    return !result && info && fields ? FSSetCatalogInfo(out, fields, info) : result;
}

EXPORT OSErr FSDeleteObject(const FSRef *ref) {
    NSString *path = file_path(ref);
    if (!path) {
        return fnfErr;
    }
    return remove(path.fileSystemRepresentation) == 0 ? noErr : status();
}

@interface SwiptermIterator : NSObject
@property(copy) NSString *path;
@property(strong) NSEnumerator *items;
@end
@implementation SwiptermIterator
@end

EXPORT OSErr FSOpenIterator(const FSRef *ref, FSIteratorFlags flags, FSIterator *out) {
    SwiptermIterator *iterator = [SwiptermIterator new];
    iterator.path = file_path(ref);
    if (!iterator.path || !out) {
        return paramErr;
    }
    iterator.items =
        (flags & kFSIterateSubtree)
            ? [NSFileManager.defaultManager enumeratorAtPath:iterator.path]
            : [NSFileManager.defaultManager contentsOfDirectoryAtPath:iterator.path error:nil].objectEnumerator;
    if (!iterator.items) {
        return fnfErr;
    }
    *out = (__bridge_retained FSIterator)iterator;
    return noErr;
}

EXPORT OSErr FSCloseIterator(FSIterator iterator) {
    (void)CFBridgingRelease(iterator);
    return noErr;
}

EXPORT OSErr FSGetCatalogInfoBulk(FSIterator raw, ItemCount maximum, ItemCount *actual, Boolean *changed,
                                  FSCatalogInfoBitmap fields, FSCatalogInfo *infos, FSRef *refs, FSSpecPtr specs,
                                  HFSUniStr255 *names) {
    (void)specs;
    SwiptermIterator *iterator = (__bridge SwiptermIterator *)raw;
    if (changed) {
        *changed = false;
    }
    *actual = 0;
    while (*actual < maximum) {
        NSString *name = iterator.items.nextObject;
        if (!name) {
            return errFSNoMoreItems;
        }
        NSString *path = [iterator.path stringByAppendingPathComponent:name];
        FSRef local;
        if (FSPathMakeRefWithOptions((const UInt8 *)path.fileSystemRepresentation, kFSPathMakeRefDoNotFollowLeafSymlink,
                                     &local, nullptr)) {
            continue;
        }
        if (refs) {
            refs[*actual] = local;
        }
        OSErr result = FSGetCatalogInfo(&local, fields, infos ? &infos[*actual] : nullptr,
                                        names ? &names[*actual] : nullptr, nullptr, nullptr);
        if (result) {
            return result;
        }
        ++*actual;
    }
    return noErr;
}

// An open fork is an ordinary guest descriptor. Resource fork I/O uses the
// positional extended attribute APIs and keeps its own offset.
static NSMutableDictionary<NSNumber *, NSNumber *> *fork_offsets(void) {
    static NSMutableDictionary *offsets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ offsets = [NSMutableDictionary dictionary]; });
    return offsets;
}

EXPORT OSErr FSGetDataForkName(HFSUniStr255 *name) {
    return unicode_name(@"", name);
}

EXPORT OSErr FSGetResourceForkName(HFSUniStr255 *name) {
    return unicode_name(@"RESOURCE_FORK", name);
}

static BOOL resource_fork(UniCharCount length, const UniChar *name) {
    return length && [[NSString stringWithCharacters:name length:length] isEqual:@"RESOURCE_FORK"];
}

EXPORT OSErr FSOpenFork(const FSRef *ref, UniCharCount length, const UniChar *name, SInt8 permissions,
                        FSIORefNum *result) {
    NSString *path = file_path(ref);
    if (!path) {
        return fnfErr;
    }
    BOOL resource = resource_fork(length, name);
    if (length && !resource) {
        return errFSForkNotFound;
    }
    int flags = permissions == fsRdPerm ? O_RDONLY : O_RDWR;
    int fd = open(path.fileSystemRepresentation, flags | O_CLOEXEC);
    if (fd < 0 && permissions == fsCurPerm) {
        fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    }
    if (fd < 0) {
        return status();
    }
    if (resource) {
        if (fgetxattr(fd, XATTR_RESOURCEFORK_NAME, nullptr, 0, 0, 0) < 0 && permissions == fsRdPerm) {
            close(fd);
            return errFSForkNotFound;
        }
        @synchronized(fork_offsets()) {
            fork_offsets()[@(fd)] = @0;
        }
    }
    *result = fd;
    return noErr;
}

EXPORT OSErr FSCloseFork(FSIORefNum fd) {
    @synchronized(fork_offsets()) {
        [fork_offsets() removeObjectForKey:@(fd)];
    }
    return close(fd) == 0 ? noErr : status();
}

EXPORT OSErr FSDeleteFork(const FSRef *ref, UniCharCount length, const UniChar *name) {
    NSString *path = file_path(ref);
    if (!path) {
        return fnfErr;
    }
    if (!resource_fork(length, name)) {
        return errFSForkNotFound;
    }
    return removexattr(path.fileSystemRepresentation, XATTR_RESOURCEFORK_NAME, 0) ? status() : noErr;
}

EXPORT OSErr FSGetForkSize(FSIORefNum fd, SInt64 *size) {
    @synchronized(fork_offsets()) {
        if (fork_offsets()[@(fd)]) {
            *size = fgetxattr(fd, XATTR_RESOURCEFORK_NAME, nullptr, 0, 0, 0);
            if (*size < 0 && errno == ENOATTR) {
                *size = 0;
            }
            return *size < 0 ? status() : noErr;
        }
    }
    struct stat info;
    if (fstat(fd, &info)) {
        return status();
    }
    *size = info.st_size;
    return noErr;
}

EXPORT OSErr FSSetForkPosition(FSIORefNum fd, UInt16 mode, SInt64 offset) {
    if (mode == fsAtMark) {
        return noErr;
    }
    @synchronized(fork_offsets()) {
        NSNumber *mark = fork_offsets()[@(fd)];
        if (mark) {
            SInt64 start = mode == fsFromMark ? mark.longLongValue : 0;
            if (mode == fsFromLEOF && FSGetForkSize(fd, &start)) {
                return ioErr;
            }
            if (offset < -start || offset > UINT32_MAX - start) {
                return posErr;
            }
            fork_offsets()[@(fd)] = @(start + offset);
            return noErr;
        }
    }
    int how = mode == fsFromStart ? SEEK_SET : mode == fsFromMark ? SEEK_CUR : SEEK_END;
    return lseek(fd, offset, how) == -1 ? status() : noErr;
}

EXPORT OSErr FSSetForkSize(FSIORefNum fd, UInt16 mode, SInt64 offset) {
    SInt64 size;
    OSErr err = FSGetForkSize(fd, &size);
    if (err) {
        return err;
    }
    @synchronized(fork_offsets()) {
        NSNumber *mark = fork_offsets()[@(fd)];
        SInt64 target = offset;
        if (mode == fsFromLEOF) {
            target += size;
        }
        if (mode == fsFromMark || mode == fsAtMark) {
            target += mark ? mark.longLongValue : lseek(fd, 0, SEEK_CUR);
        }
        if (target < 0) {
            return posErr;
        }
        if (!mark) {
            return ftruncate(fd, target) ? status() : noErr;
        }
        if (target > UINT32_MAX) {
            return paramErr;
        }
        NSMutableData *data = [NSMutableData dataWithLength:MAX(size, target)];
        if (size && fgetxattr(fd, XATTR_RESOURCEFORK_NAME, data.mutableBytes, size, 0, 0) < 0) {
            return status();
        }
        if (target < size && fremovexattr(fd, XATTR_RESOURCEFORK_NAME, 0)) {
            return status();
        }
        return target && fsetxattr(fd, XATTR_RESOURCEFORK_NAME, data.bytes, target, 0, 0) ? status() : noErr;
    }
}

EXPORT OSErr FSReadFork(FSIORefNum fd, UInt16 mode, SInt64 offset, ByteCount count, void *buffer, ByteCount *actual) {
    OSErr error = FSSetForkPosition(fd, mode, offset);
    if (error) {
        return error;
    }
    @synchronized(fork_offsets()) {
        NSNumber *mark = fork_offsets()[@(fd)];
        ssize_t bytes = mark ? fgetxattr(fd, XATTR_RESOURCEFORK_NAME, buffer, count, mark.unsignedIntValue, 0)
                             : read(fd, buffer, count);
        if (bytes < 0) {
            return status();
        }
        if (actual) {
            *actual = bytes;
        }
        if (mark) {
            fork_offsets()[@(fd)] = @(mark.longLongValue + bytes);
        }
        return (ByteCount)bytes == count ? noErr : eofErr;
    }
}

EXPORT OSErr FSWriteFork(FSIORefNum fd, UInt16 mode, SInt64 offset, ByteCount count, const void *buffer,
                         ByteCount *actual) {
    OSErr error = FSSetForkPosition(fd, mode, offset);
    if (error) {
        return error;
    }
    @synchronized(fork_offsets()) {
        NSNumber *mark = fork_offsets()[@(fd)];
        ssize_t bytes;
        if (mark) {
            if (fsetxattr(fd, XATTR_RESOURCEFORK_NAME, buffer, count, mark.unsignedIntValue, 0)) {
                return status();
            }
            bytes = count;
            fork_offsets()[@(fd)] = @(mark.longLongValue + bytes);
        } else {
            bytes = write(fd, buffer, count);
            if (bytes < 0) {
                return status();
            }
        }
        if (actual) {
            *actual = bytes;
        }
        return (ByteCount)bytes == count ? noErr : ioErr;
    }
}
