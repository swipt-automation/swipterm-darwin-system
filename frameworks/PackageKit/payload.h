#pragma once

#include <stdbool.h>
#include <sys/types.h>
#include <xar/xar.h>

xar_file_t archive_find(xar_t archive, const char *path);

// The content of a member of a package or an xip archive, with the block compression removed that libarchive does not
// know.
typedef struct payload payload;

// The directory of an expanded package has the encoding of its payload in this attribute.
#define PAYLOAD_ENCODING_ATTRIBUTE "com.apple.PackageKit.PayloadEncoding"

typedef enum : int {
    ENCODING_NONE = 1,
    ENCODING_GZIP = 2,
    ENCODING_LZMA = 4,
} payload_encoding;

payload *payload_open(xar_t archive, xar_file_t file);
// The encoding that packs the payload again, which stands in for the block compressions that only system updates use.
payload_encoding payload_format(const payload *payload);
// Returns the size of the next part, which stays valid until the next call, 0 at the end, or -1 when the payload is
// damaged.
ssize_t payload_next(payload *payload, const void **bytes);
// Returns whether the payload matches its checksum, which takes reading it to the end.
bool payload_close(payload *payload);

typedef struct {
    // Where the files go, without symbolic links in its path.
    const char *directory;
    // Whether files get the owner and all permissions they have in the payload. The caller owns them otherwise.
    bool preserve_owner;
    // Whether to extract the file at a path relative to the directory. Extracts all files without it.
    bool (^includes)(const char *path);
    // Receives the size of the payload read so far.
    void (^progress)(uint64_t size);
} extraction;

// These read the cpio archive in a payload and close it. They return the reason of a failure, for the caller to free.
char *payload_extract(payload *payload, const extraction *options);
char *payload_list(payload *payload, void (^action)(const char *path));
