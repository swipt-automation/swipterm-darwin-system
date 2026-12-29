#include <CoreFoundation/CoreFoundation.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static const char users[] = "/private/var/db/dslocal/nodes/Default/users";

static char path[PATH_MAX];
static struct stat original;

static CFMutableDictionaryRef read_record(void) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0 || fstat(fd, &original) != 0) {
        err(1, "%s", path);
    }
    if (!S_ISREG(original.st_mode) || original.st_size <= 0 || original.st_size >= (16 << 20)) {
        errx(1, "invalid account record: %s", path);
    }
    CFMutableDataRef data = CFDataCreateMutable(nullptr, 0);
    CFDataSetLength(data, original.st_size);
    if (read(fd, CFDataGetMutableBytePtr(data), (size_t)original.st_size) != original.st_size) {
        errx(1, "cannot read %s", path);
    }
    close(fd);
    CFPropertyListRef record =
        CFPropertyListCreateWithData(nullptr, data, kCFPropertyListMutableContainers, nullptr, nullptr);
    CFRelease(data);
    if (record == nullptr || CFGetTypeID(record) != CFDictionaryGetTypeID()) {
        errx(1, "invalid account record: %s", path);
    }
    return (CFMutableDictionaryRef)record;
}

static CFMutableDictionaryRef load_user(const char *name, const char *auth) {
    if (name[0] == '.' || strchr(name, '/') != nullptr ||
        snprintf(path, sizeof(path), "%s/%s.plist", users, name) >= (int)sizeof(path)) {
        errx(1, "invalid account name");
    }
    const struct passwd *user = getpwnam(name);
    if (!user) {
        errx(1, "unknown user: %s", name);
    }
    if (getuid() != 0 && getuid() != user->pw_uid) {
        errx(1, "permission denied");
    }
    if (auth && strcmp(auth, name)) {
        errx(1, "only local self-authentication is supported");
    }
    if (getuid() != 0 || auth) {
        char *input = getpass("Password:");
        const char *hash = input ? crypt(input, user->pw_passwd) : nullptr;
        if (!hash || user->pw_passwd[0] == '*' || strcmp(hash, user->pw_passwd)) {
            errx(1, "authentication failed");
        }
    }
    return read_record();
}

static void save_record(CFMutableDictionaryRef record) {
    CFDataRef data = CFPropertyListCreateData(nullptr, record, kCFPropertyListBinaryFormat_v1_0, 0, nullptr);
    if (data == nullptr) {
        errx(1, "cannot encode %s", path);
    }
    int lock = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat current;
    if (lock < 0 || flock(lock, LOCK_EX) != 0 || lstat(path, &current) != 0) {
        err(1, "%s", path);
    }
    if (original.st_dev != current.st_dev || original.st_ino != current.st_ino ||
        original.st_mtimespec.tv_sec != current.st_mtimespec.tv_sec ||
        original.st_mtimespec.tv_nsec != current.st_mtimespec.tv_nsec) {
        errx(1, "account changed during edit: %s", path);
    }
    char temporary[PATH_MAX];
    snprintf(temporary, sizeof(temporary), "%s/.account.XXXXXX", users);
    int fd = mkstemp(temporary);
    if (fd < 0) {
        err(1, "%s", users);
    }
    int error = 0;
    if (fchown(fd, 0, 0) != 0 || fchmod(fd, 0600) != 0) {
        error = errno;
    } else {
        ssize_t count = write(fd, CFDataGetBytePtr(data), (size_t)CFDataGetLength(data));
        if (count != CFDataGetLength(data)) {
            error = count < 0 ? errno : EIO;
        }
    }
    CFRelease(data);
    if (close(fd) != 0 && error == 0) {
        error = errno;
    }
    if (error != 0 || rename(temporary, path) != 0) {
        error = error != 0 ? error : errno;
        unlink(temporary);
        errx(1, "%s: %s", path, strerror(error));
    }
    close(lock);
}
