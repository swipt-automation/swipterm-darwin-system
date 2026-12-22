#pragma once

#include <CommonCrypto/CommonKeyDerivation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>
#include <string.h>

#define PBKDF2_PREFIX "$pbkdf2-sha512$"

enum : size_t {
    PBKDF2_SALT_SIZE = 32,
    PBKDF2_ENTROPY_SIZE = 128,
    PBKDF2_ITERATIONS = 100000,
};

static inline CFDataRef shadow_hash(const char *password) {
    uint8_t salt[PBKDF2_SALT_SIZE];
    uint8_t entropy[PBKDF2_ENTROPY_SIZE];
    arc4random_buf(salt, sizeof(salt));
    if (CCKeyDerivationPBKDF(kCCPBKDF2, password, strlen(password), salt, sizeof(salt), kCCPRFHmacAlgSHA512,
                             PBKDF2_ITERATIONS, entropy, sizeof(entropy)) != 0) {
        return nullptr;
    }
    CFMutableDictionaryRef pbkdf2 =
        CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDataRef salt_data = CFDataCreate(nullptr, salt, sizeof(salt));
    CFDataRef entropy_data = CFDataCreate(nullptr, entropy, sizeof(entropy));
    int rounds = PBKDF2_ITERATIONS;
    CFNumberRef iterations = CFNumberCreate(nullptr, kCFNumberIntType, &rounds);
    CFDictionarySetValue(pbkdf2, CFSTR("salt"), salt_data);
    CFDictionarySetValue(pbkdf2, CFSTR("entropy"), entropy_data);
    CFDictionarySetValue(pbkdf2, CFSTR("iterations"), iterations);
    CFRelease(salt_data);
    CFRelease(entropy_data);
    CFRelease(iterations);
    CFDictionaryRef hashes =
        CFDictionaryCreate(nullptr, (const void **)&(CFStringRef){CFSTR("SALTED-SHA512-PBKDF2")},
                           (const void **)&pbkdf2, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(pbkdf2);
    CFDataRef data = CFPropertyListCreateData(nullptr, hashes, kCFPropertyListBinaryFormat_v1_0, 0, nullptr);
    CFRelease(hashes);
    return data;
}
