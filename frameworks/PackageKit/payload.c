#include "payload.h"

#include <Block.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <libkern/OSByteOrder.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>

enum { BATCH_BLOCKS = 4, PLAIN_BLOCK = 1 << 20, BLOCK_LIMIT = 16 << 20 };

static const char magic[4] = {'p', 'b', 'z', 'x'};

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
    payload_reader read;
    uint64_t rest;
    uint64_t capacity;
    bool compressed;
    char start[sizeof(magic)];
    size_t start_pending;
    batch batches[2];
    unsigned current;
    dispatch_group_t loading;
};

static bool payload_read(payload *payload, void *bytes, size_t size) {
    if (size > payload->rest) {
        return false;
    }
    payload->rest -= size;
    size_t pending = MIN(size, payload->start_pending);
    memcpy(bytes, payload->start + sizeof(payload->start) - payload->start_pending, pending);
    payload->start_pending -= pending;
    return payload->read((uint8_t *)bytes + pending, size - pending);
}

static bool payload_read_number(payload *payload, uint64_t *number) {
    bool read = payload_read(payload, number, sizeof(*number));
    *number = OSSwapBigToHostInt64(*number);
    return read;
}

static bool block_read(payload *payload, block *block) {
    if (!payload->compressed) {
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
                                      COMPRESSION_LZMA) != block->size) {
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

payload *payload_open(uint64_t length, payload_reader read) {
    payload *payload = calloc(1, sizeof(*payload));
    payload->read = Block_copy(read);
    payload->rest = length;
    payload->loading = dispatch_group_create();
    bool valid = payload_read(payload, payload->start, sizeof(payload->start));
    payload->compressed = valid && memcmp(payload->start, magic, sizeof(magic)) == 0;
    if (payload->compressed) {
        valid = payload_read_number(payload, &payload->capacity) && payload->capacity <= BLOCK_LIMIT;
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
        block->unpacked = payload->compressed ? malloc(payload->capacity + 1) : nullptr;
    }
    payload_load(payload);
    return payload;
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

void payload_close(payload *payload) {
    dispatch_group_wait(payload->loading, DISPATCH_TIME_FOREVER);
    dispatch_release(payload->loading);
    for (size_t index = 0; index < 2 * BATCH_BLOCKS; ++index) {
        block *block = &payload->batches[index / BATCH_BLOCKS].blocks[index % BATCH_BLOCKS];
        free(block->packed);
        free(block->unpacked);
    }
    Block_release(payload->read);
    free(payload);
}
