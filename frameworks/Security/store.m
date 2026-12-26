#import "store.h"
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <sys/file.h>
#include <sys/stat.h>

void *hostSymbol(const char *name) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        library = dlopen("@host/System/Library/Frameworks/Security.framework/Versions/A/Security", RTLD_LAZY);
    });
    return library ? dlsym(library, name) : NULL;
}

NSString *storeDirectory(bool system) {
    NSString *library = @"/Library";
    if (!system) {
        struct passwd user, *found;
        char buffer[16384];
        if (getpwuid_r(geteuid(), &user, buffer, sizeof(buffer), &found) || !found || user.pw_dir[0] != '/') {
            return nil;
        }
        library = [@(user.pw_dir) stringByAppendingPathComponent:@"Library"];
        mkdir(library.fileSystemRepresentation, 0700);
    }
    NSString *path = [library stringByAppendingPathComponent:@"Keychains"];
    mkdir(path.fileSystemRepresentation, system ? 0755 : 0700);
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) || st.st_uid != (system ? 0 : geteuid()) ||
        (st.st_mode & 0022)) {
        return nil;
    }
    return path;
}

NSData *storeRead(NSString *path) {
    if (!path) {
        return nil;
    }
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        return nil;
    }
    struct stat st;
    NSMutableData *bytes;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size >= 0 && st.st_size <= 64 * 1024 * 1024) {
        bytes = [NSMutableData dataWithLength:st.st_size];
        for (size_t offset = 0; offset < bytes.length;) {
            ssize_t count = read(fd, (char *)bytes.mutableBytes + offset, bytes.length - offset);
            if (count < 0 && errno == EINTR) {
                continue;
            }
            if (count <= 0) {
                bytes = nil;
                break;
            }
            offset += count;
        }
    }
    close(fd);
    return bytes;
}

OSStatus storeWrite(NSString *path, NSData *data) {
    if (!path || !data || data.length > 64 * 1024 * 1024) {
        return errSecParam;
    }
    NSString *temporary = [path stringByAppendingFormat:@".%@", NSUUID.UUID.UUIDString];
    int fd = open(temporary.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) {
        return errSecIO;
    }
    size_t offset = 0;
    while (offset < data.length) {
        ssize_t count = write(fd, (const char *)data.bytes + offset, data.length - offset);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count <= 0) {
            break;
        }
        offset += count;
    }
    bool done = offset == data.length && !fsync(fd);
    if (close(fd) || !done || rename(temporary.fileSystemRepresentation, path.fileSystemRepresentation)) {
        unlink(temporary.fileSystemRepresentation);
        return errSecIO;
    }
    return errSecSuccess;
}

OSStatus storeLocked(NSString *path, OSStatus (^body)(void)) {
    if (!path) {
        return errSecIO;
    }
    NSString *lock = [path stringByAppendingString:@".lock"];
    int fd = open(lock.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_CREAT, 0600);
    if (fd < 0) {
        return errSecIO;
    }
    int result;
    do {
        result = flock(fd, LOCK_EX);
    } while (result < 0 && errno == EINTR);
    OSStatus status = result ? errSecIO : body();
    close(fd);
    return status;
}

NSMutableDictionary *decodeStore(NSData *bytes) {
    if (!bytes) {
        return nil;
    }
    id value = [NSPropertyListSerialization propertyListWithData:bytes
                                                         options:NSPropertyListMutableContainers
                                                          format:NULL
                                                           error:NULL];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

NSData *encodeStore(id object) {
    return [NSPropertyListSerialization dataWithPropertyList:object
                                                      format:NSPropertyListBinaryFormat_v1_0
                                                     options:0
                                                       error:NULL];
}

NSData *randomBytes(size_t size) {
    NSMutableData *bytes = [NSMutableData dataWithLength:size];
    arc4random_buf(bytes.mutableBytes, size);
    return bytes;
}

NSString *digestString(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (size_t i = 0; i < sizeof(digest); i++) {
        [hex appendFormat:@"%02X", digest[i]];
    }
    return hex;
}
