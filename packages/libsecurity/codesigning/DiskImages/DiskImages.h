#pragma once

#include <stdint.h>

typedef int64_t di_filepos_t;

enum { kUDIFSignature = 'koly' };

// The last 512 bytes of a disk image.
typedef struct {
    uint32_t fUDIFSignature;
    uint32_t fUDIFVersion;
    uint8_t fields[288];
    uint64_t fUDIFCodeSignOffset;
    uint64_t fUDIFCodeSignLength;
    uint8_t reserved[200];
} UDIFFileHeader;
