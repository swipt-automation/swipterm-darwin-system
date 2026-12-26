#include "payload.h"

#include <compression.h>
#include <dispatch/dispatch.h>
#include <libkern/OSByteOrder.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>

enum { BATCH_BLOCKS = 4, PLAIN_BLOCK = 1 << 20, BLOCK_LIMIT = 16 << 20 };

static const char magic[3] = {'p', 'b', 'z'};

typedef struct {
    uint64_t size;
    uint64_t stored;
    uint8_t *packed;
    uint8_t *unpacked;
} block;

typedef struct {
    block blocks[BATCH_BLOCKS];
    size_t count;
    size_t next;
    bool damaged;
} batch;

// Blocks decompress independently. While the caller uses those of one batch, the other batch is read and decompressed.
struct payload {
    xar_stream stream;
    uint64_t rest;
    uint64_t capacity;
    // Unset for a payload that is not divided into blocks.
    compression_algorithm algorithm;
    char start[4];
    size_t start_pending;
    batch batches[2];
    unsigned current;
    dispatch_group_t loading;
};

xar_file_t archive_find(xar_t archive, const char *path) {
    xar_iter_t iterator = xar_iter_new();
    xar_file_t file;
    for (file = xar_file_first(archive, iterator); file; file = xar_file_next(iterator)) {
        char *candidate = xar_get_path(file);
        bool found = strcmp(candidate, path) == 0;
        free(candidate);
        if (found) {
            break;
        }
    }
    xar_iter_free(iterator);
    return file;
}

static compression_algorithm block_algorithm(char format) {
    switch (format) {
    case 'x':
        return COMPRESSION_LZMA;
    case 'e':
        return COMPRESSION_LZFSE;
    case 'b':
        return COMPRESSION_LZBITMAP;
    case 'm':
        return COMPRESSION_LZRAVEN;
    default:
        return 0;
    }
}

static bool payload_read(payload *payload, void *bytes, size_t size) {
    if (size > payload->rest) {
        return false;
    }
    payload->rest -= size;
    size_t pending = MIN(size, payload->start_pending);
    memcpy(bytes, payload->start + sizeof(payload->start) - payload->start_pending, pending);
    payload->start_pending -= pending;
    payload->stream.next_out = (char *)bytes + pending;
    payload->stream.avail_out = (unsigned int)(size - pending);
    while (payload->stream.avail_out > 0) {
        if (xar_extract_tostream(&payload->stream) != XAR_STREAM_OK) {
            return false;
        }
    }
    return true;
}

static bool payload_read_number(payload *payload, uint64_t *number) {
    bool read = payload_read(payload, number, sizeof(*number));
    *number = OSSwapBigToHostInt64(*number);
    return read;
}

static bool block_read(payload *payload, block *block) {
    if (!payload->algorithm) {
        block->size = block->stored = MIN(payload->rest, payload->capacity);
    } else if (!payload_read_number(payload, &block->size) || !payload_read_number(payload, &block->stored) ||
               block->stored == 0 || block->stored > block->size || block->size > payload->capacity) {
        return false;
    }
    return payload_read(payload, block->packed, block->stored);
}

static bool batch_load(payload *payload, batch *batch) {
    batch->count = batch->next = 0;
    while (batch->count < BATCH_BLOCKS && payload->rest > 0) {
        if (!block_read(payload, &batch->blocks[batch->count])) {
            return false;
        }
        ++batch->count;
    }
    __block _Atomic bool damaged = false;
    dispatch_apply(batch->count, DISPATCH_APPLY_AUTO, ^(size_t index) {
        block *block = &batch->blocks[index];
        if (block->stored < block->size &&
            compression_decode_buffer(block->unpacked, block->size + 1, block->packed, block->stored, nullptr,
                                      payload->algorithm) != block->size) {
            damaged = true;
        }
    });
    return !damaged;
}

static void payload_load(payload *payload) {
    batch *batch = &payload->batches[!payload->current];
    dispatch_group_async(payload->loading, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                         ^{ batch->damaged = !batch_load(payload, batch); });
}

payload *payload_open(xar_t archive, xar_file_t file) {
    const char *checksum, *size;
    if (xar_prop_get(file, "data/archived-checksum", &checksum) != 0 || checksum == nullptr ||
        xar_prop_get(file, "data/size", &size) != 0 || size == nullptr) {
        return nullptr;
    }
    payload *payload = calloc(1, sizeof(*payload));
    if (xar_extract_tostream_init(archive, file, &payload->stream) != XAR_STREAM_OK) {
        free(payload);
        return nullptr;
    }
    payload->rest = strtoull(size, nullptr, 10);
    payload->loading = dispatch_group_create();
    bool valid = payload_read(payload, payload->start, sizeof(payload->start));
    if (valid && memcmp(payload->start, magic, sizeof(magic)) == 0) {
        payload->algorithm = block_algorithm(payload->start[sizeof(magic)]);
        valid =
            payload->algorithm && payload_read_number(payload, &payload->capacity) && payload->capacity <= BLOCK_LIMIT;
    } else {
        payload->capacity = PLAIN_BLOCK;
        payload->start_pending = sizeof(payload->start);
        payload->rest += sizeof(payload->start);
    }
    if (!valid) {
        payload_close(payload);
        return nullptr;
    }
    for (size_t index = 0; index < 2 * BATCH_BLOCKS; ++index) {
        block *block = &payload->batches[index / BATCH_BLOCKS].blocks[index % BATCH_BLOCKS];
        block->packed = malloc(payload->capacity);
        block->unpacked = payload->algorithm ? malloc(payload->capacity + 1) : nullptr;
    }
    payload_load(payload);
    return payload;
}

payload_encoding payload_format(const payload *payload) {
    static const char gzip[2] = {0x1f, (char)0x8b};
    return payload->algorithm                                ? ENCODING_LZMA
           : memcmp(payload->start, gzip, sizeof(gzip)) == 0 ? ENCODING_GZIP
                                                             : ENCODING_NONE;
}

ssize_t payload_next(payload *payload, const void **bytes) {
    batch *batch = &payload->batches[payload->current];
    if (batch->next == batch->count) {
        dispatch_group_wait(payload->loading, DISPATCH_TIME_FOREVER);
        batch = &payload->batches[!payload->current];
        if (batch->damaged) {
            return -1;
        }
        if (batch->count == 0) {
            return 0;
        }
        payload->current = !payload->current;
        payload_load(payload);
    }
    const block *block = &batch->blocks[batch->next++];
    *bytes = block->stored == block->size ? block->packed : block->unpacked;
    return (ssize_t)block->size;
}

bool payload_close(payload *payload) {
    dispatch_group_wait(payload->loading, DISPATCH_TIME_FOREVER);
    dispatch_release(payload->loading);
    for (size_t index = 0; index < 2 * BATCH_BLOCKS; ++index) {
        block *block = &payload->batches[index / BATCH_BLOCKS].blocks[index % BATCH_BLOCKS];
        free(block->packed);
        free(block->unpacked);
    }
    bool intact = xar_extract_tostream_end(&payload->stream) == XAR_STREAM_OK;
    free(payload);
    return intact;
}
