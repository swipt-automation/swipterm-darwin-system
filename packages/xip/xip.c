#include <CoreFoundation/CoreFoundation.h>
#include <err.h>
#include <string.h>
#include <sys/mount.h>
#include "payload.h"
#include "signature.h"

static void check_space(xar_t archive, xar_file_t metadata) {
    char *bytes;
    size_t length;
    if (xar_extract_tobuffersz(archive, metadata, &bytes, &length)) {
        errx(1, "Cannot read archive metadata");
    }
    CFDataRef data = CFDataCreateWithBytesNoCopy(nullptr, (UInt8 *)bytes, (CFIndex)length, kCFAllocatorMalloc);
    CFPropertyListRef plist = CFPropertyListCreateWithData(nullptr, data, kCFPropertyListImmutable, nullptr, nullptr);
    CFRelease(data);
    CFNumberRef size = plist && CFGetTypeID(plist) == CFDictionaryGetTypeID()
                           ? CFDictionaryGetValue(plist, CFSTR("UncompressedSize"))
                           : nullptr;
    int64_t required;
    struct statfs volume;
    if (size && CFNumberGetValue(size, kCFNumberSInt64Type, &required) && statfs(".", &volume) == 0 &&
        (uint64_t)required > volume.f_bavail * volume.f_bsize) {
        errx(1, "Not enough free space: %lld bytes needed", required);
    }
    if (plist) {
        CFRelease(plist);
    }
}

int main(int argc, char **argv) {
    if (argc != 3 || strcmp(argv[1], "--expand")) {
        errx(1, "Usage: xip --expand <input-file>");
    }
    xar_t archive = xar_open(argv[2], READ);
    if (!archive) {
        errx(1, "Cannot open %s", argv[2]);
    }
    if (archive_trust(archive, nullptr) != TRUST_APPLE_SOFTWARE) {
        errx(1, "Archive signature is not trusted");
    }
    xar_file_t metadata = archive_find(archive, "Metadata");
    if (metadata) {
        check_space(archive, metadata);
    }
    xar_file_t content = archive_find(archive, "Content");
    payload *payload = content ? payload_open(archive, content) : nullptr;
    if (!payload) {
        errx(1, "Missing archive payload");
    }
    char *reason = payload_extract(payload, &(extraction){.directory = "."});
    if (reason) {
        errx(1, "%s", reason);
    }
    xar_close(archive);
    return 0;
}
