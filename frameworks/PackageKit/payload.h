#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

// The content of a package or an xip archive, with the PBZX compression removed that libarchive does not know.
typedef struct payload payload;

// Fills `bytes` with the `size` bytes that follow what it read before.
typedef bool (^payload_reader)(void *bytes, size_t size);

payload *payload_open(uint64_t length, payload_reader read);
// Returns the size of the next part, which stays valid until the next call, 0 at the end, or -1 when the payload is
// damaged.
ssize_t payload_next(payload *payload, const void **bytes);
void payload_close(payload *payload);
