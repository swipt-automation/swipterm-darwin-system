#include "corefoundation.h"

#include <unistd.h>

EXPORT CFURLRef _CFURLCreateCurrentDirectoryURL(CFAllocatorRef allocator) {
    char cwd[PATH_MAX];
    return getcwd(cwd, sizeof(cwd)) != nullptr ? path_url(allocator, cwd, true) : nullptr;
}

EXPORT CFURLRef CFURLCreateWithFileSystemPathRelativeToBase(CFAllocatorRef allocator, CFStringRef path,
                                                            CFURLPathStyle style, Boolean directory, CFURLRef base) {
    if (base != nullptr || style != kCFURLPOSIXPathStyle || path == nullptr || CFStringGetLength(path) == 0 ||
        CFStringGetCharacterAtIndex(path, 0) == '/') {
        return HOST(CFURLCreateWithFileSystemPathRelativeToBase)(allocator, path, style, directory, base);
    }
    CFURLRef cwd = _CFURLCreateCurrentDirectoryURL(allocator);
    if (cwd == nullptr) {
        return nullptr;
    }
    CFURLRef url = HOST(CFURLCreateWithFileSystemPathRelativeToBase)(allocator, path, style, directory, cwd);
    CFRelease(cwd);
    return url;
}

EXPORT CFURLRef CFURLCreateWithFileSystemPath(CFAllocatorRef allocator, CFStringRef path, CFURLPathStyle style,
                                              Boolean directory) {
    return CFURLCreateWithFileSystemPathRelativeToBase(allocator, path, style, directory, nullptr);
}

EXPORT CFURLRef CFURLCreateFromFileSystemRepresentationRelativeToBase(CFAllocatorRef allocator, const UInt8 *buffer,
                                                                      CFIndex length, Boolean directory,
                                                                      CFURLRef base) {
    if (base != nullptr || buffer == nullptr || length <= 0 || buffer[0] == '/') {
        return HOST(CFURLCreateFromFileSystemRepresentationRelativeToBase)(allocator, buffer, length, directory, base);
    }
    CFURLRef cwd = _CFURLCreateCurrentDirectoryURL(allocator);
    if (cwd == nullptr) {
        return nullptr;
    }
    CFURLRef url =
        HOST(CFURLCreateFromFileSystemRepresentationRelativeToBase)(allocator, buffer, length, directory, cwd);
    CFRelease(cwd);
    return url;
}

EXPORT CFURLRef CFURLCreateFromFileSystemRepresentation(CFAllocatorRef allocator, const UInt8 *buffer, CFIndex length,
                                                        Boolean directory) {
    return CFURLCreateFromFileSystemRepresentationRelativeToBase(allocator, buffer, length, directory, nullptr);
}

EXPORT CFURLRef CFURLCreateFileReferenceURL(CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    CFURLRef target = file_target(url, false, error);
    if (target == nullptr) {
        return nullptr;
    }
    CFErrorRef failure = nullptr;
    CFURLRef reference = HOST(CFURLCreateFileReferenceURL)(allocator, target, error ? &failure : nullptr);
    CFRelease(target);
    if (failure != nullptr) {
        *error = (CFErrorRef)guest_result(failure);
    }
    return guest_result(reference);
}

EXPORT CFURLRef CFURLCreateFilePathURL(CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    if (!CFURLIsFileReferenceURL(url)) {
        return HOST(CFURLCreateFilePathURL)(allocator, url, error);
    }
    CFErrorRef failure = nullptr;
    CFURLRef path = HOST(CFURLCreateFilePathURL)(allocator, url, error ? &failure : nullptr);
    if (failure != nullptr) {
        *error = (CFErrorRef)guest_result(failure);
    }
    return guest_result(path);
}
