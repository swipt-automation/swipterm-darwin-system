#include <CommonCrypto/CommonDigest.h>
#include <libkern/OSByteOrder.h>
#include <stdio.h>
#include <string.h>

// Inverse of the release mapping in shared/identity.c. Never lower a target to the
// version of the current phone. The driver decides whether it can compile it.
static void ios_version(unsigned *major, unsigned *minor) {
    if (*major == 10 && *minor >= 11) {
        *major = *minor - 2;
        *minor = 0;
    } else if (*major >= 11 && *major <= 15) {
        *major += 3;
    }
}

// LLVM MODULE_CODE_TRIPLE follows an aligned subblock in AIR. Its unabbreviated
// record has a 3-bit code, VBR6 record ID and count, then VBR6 ASCII characters.
// Keep the record length (and all bitcode offsets) by zero-padding the patch.
static bool retarget_air(uint8_t *module, size_t size) {
    if (size < 20 || OSReadLittleInt32(module, 0) != 0x0b17c0de) {
        return false;
    }
    size_t start = OSReadLittleInt32(module, 8), length = OSReadLittleInt32(module, 12);
    if (start > size || length > size - start || length < 4 || memcmp(module + start, "BC\xc0\xde", 4)) {
        return false;
    }
    for (size_t i = start + 4; i + 4 <= start + length; i += 4) {
        uint8_t *record = module + i;
        unsigned header = OSReadLittleInt16(record, 0);
        if ((header & 511) != (3 | (2 << 3))) {
            continue;
        }
        if (((OSReadLittleInt32(record, 0) >> 15) & 0xfff) != 0xe1) {
            continue; // VBR6 a
        }
        unsigned n = (header >> 9) & 63;
        char triple[32];
        if (n < 20 || n >= sizeof(triple) || i + (15 + 12 * (n - 1)) / 8 + 3 > start + length) {
            continue;
        }
        for (unsigned j = 0; j < n; j++) {
            unsigned bit = 15 + 12 * j;
            unsigned pair = OSReadLittleInt32(record, (bit / 8) - 1) >> (8 + bit % 8);
            if ((pair & 0xf20) != 0x20) {
                return false;
            }
            triple[j] = (pair & 31) | ((pair >> 1) & 0x60);
        }
        triple[n] = 0;
        if (strncmp(triple, "air64", 5)) {
            continue;
        }
        char *os = strstr(triple, "-apple-macosx");
        if (!os) {
            return false;
        }
        os += strlen("-apple-");
        unsigned major, minor, patch;
        int consumed;
        if (sscanf(os, "macosx%3u.%3u.%3u%n", &major, &minor, &patch, &consumed) != 3 || os[consumed]) {
            return false;
        }
        ios_version(&major, &minor);
        unsigned width = n - (os - triple);
        int prefix = snprintf(os, width + 1, "ios%u.%u.", major, minor);
        if (prefix < 0 || (unsigned)prefix >= width) {
            return false;
        }
        int digits = (int)width - prefix;
        if (snprintf(os + prefix, digits + 1, "%0*u", digits, patch) != digits) {
            return false;
        }
        for (unsigned j = os - triple; j < n; j++) {
            unsigned bit = 15 + 12 * j, shift = 8 + bit % 8;
            unsigned offset = bit / 8 - 1;
            uint32_t word = OSReadLittleInt32(record, offset);
            unsigned ch = triple[j];
            unsigned pair = 32 | (ch & 31) | ((ch & 0x60) << 1);
            OSWriteLittleInt32(record, offset, (word & ~(0xfffu << shift)) | (pair << shift));
        }
        return true;
    }
    return false;
}

// Serialized dynamic libraries can include device-specific GPU code. Select
// only the portable AIR slice and let the host compile it for its own device.
bool metal_library_slice(const uint8_t *data, size_t length, size_t *offset, size_t *size) {
    if (length < 8) {
        return false;
    }
    *offset = 0;
    *size = length;
    uint32_t magic = OSReadBigInt32(data, 0);
    if (magic == 0xcafebabe || magic == 0xcbfebabe) {
        size_t count = OSReadBigInt32(data, 4);
        if (count > (length - 8) / 20) {
            return false;
        }
        for (size_t i = 0; i < count; i++) {
            const uint8_t *arch = data + 8 + 20 * i;
            if (OSReadBigInt32(arch, 0) != 0x01000017) {
                continue; // CPU_TYPE_AIR64
            }
            *offset = OSReadBigInt32(arch, 8);
            *size = OSReadBigInt32(arch, 12);
            if (*offset > length || *size > length - *offset) {
                return false;
            }
            break;
        }
    }
    const uint8_t *lib = data + *offset;
    return *size >= 88 && !memcmp(lib, "MTLB", 4) && OSReadLittleInt16(lib, 4) == 0x8001 && lib[11] == 0x81 &&
           OSReadLittleInt64(lib, 16) == *size;
}

bool metal_retarget_library(uint8_t *lib, size_t size) {
    size_t pos = OSReadLittleInt64(lib, 24), base = OSReadLittleInt64(lib, 72);
    size_t bytes = OSReadLittleInt64(lib, 80);
    if (pos > size - 4 || base > size || bytes > size - base) {
        return false;
    }
    uint32_t count = OSReadLittleInt32(lib, pos);
    pos += 4;
    for (uint32_t i = 0; i < count; i++) {
        if (pos > size - 4) {
            return false;
        }
        size_t record = OSReadLittleInt32(lib, pos);
        if (record < 8 || record > size - pos) {
            return false;
        }
        size_t end = pos + record, offset = bytes, length = 0;
        uint8_t *hash = NULL;
        pos += 4;
        while (end - pos >= 6) {
            uint8_t *tag = lib + pos;
            size_t len = OSReadLittleInt16(tag, 4);
            if (len > end - pos - 6) {
                return false;
            }
            if (!memcmp(tag, "OFFT", 4) && len == 24) {
                offset = OSReadLittleInt64(tag, 22);
            }
            if (!memcmp(tag, "MDSZ", 4) && len == 8) {
                length = OSReadLittleInt64(tag, 6);
            }
            if (!memcmp(tag, "HASH", 4) && len == CC_SHA256_DIGEST_LENGTH) {
                hash = tag + 6;
            }
            pos += 6 + len;
        }
        if (end - pos != 4 || memcmp(lib + pos, "ENDT", 4) || !hash || offset > bytes || length > bytes - offset ||
            length > UINT32_MAX) {
            return false;
        }
        uint8_t *module = lib + base + offset;
        uint8_t original[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(module, (CC_LONG)length, original);
        if (memcmp(original, hash, sizeof(original)) || !retarget_air(module, length)) {
            return false;
        }
        CC_SHA256(module, (CC_LONG)length, hash);
        pos = end;
    }
    unsigned major = OSReadLittleInt16(lib, 12), minor = OSReadLittleInt16(lib, 14);
    ios_version(&major, &minor);
    OSWriteLittleInt16(lib, 4, 1);
    lib[11] = 0x82;
    OSWriteLittleInt16(lib, 12, major);
    OSWriteLittleInt16(lib, 14, minor);
    return true;
}
