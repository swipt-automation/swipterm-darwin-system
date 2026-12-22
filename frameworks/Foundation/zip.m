#import "foundation.h"

#include <string.h>

struct archive;
struct archive_entry;
extern struct archive *archive_read_new(void);
extern int archive_read_support_format_zip_seekable(struct archive *);
extern int archive_read_open_memory(struct archive *, const void *, size_t);
extern int archive_read_next_header(struct archive *, struct archive_entry **);
extern int archive_read_free(struct archive *);

@interface SwiptermZipFileArchive : NSObject
@end

@implementation SwiptermZipFileArchive

- (instancetype)initWithPath:(NSString *)path options:(NSUInteger)options error:(NSError **)error {
    if (!(self = [super init])) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:error];
    if (data.length < 20 || memcmp(data.bytes, "PK\003\004", 4)) {
        return nil;
    }

    // Foundation accepts an end record missing just the ZIP comment length.
    const uint8_t *end = (const uint8_t *)data.bytes + data.length;
    for (NSUInteger length = 20; length < 22 && length <= data.length; length++) {
        if (memcmp(end - length, "PK\005\006", 4)) {
            continue;
        }
        NSMutableData *padded = [data mutableCopy];
        [padded increaseLengthBy:22 - length];
        data = padded;
        break;
    }
    struct archive *archive = archive_read_new();
    if (!archive) {
        return nil;
    }
    struct archive_entry *entry;
    BOOL valid = archive_read_support_format_zip_seekable(archive) == 0 &&
                 archive_read_open_memory(archive, data.bytes, data.length) == 0 &&
                 archive_read_next_header(archive, &entry) == 0;
    archive_read_free(archive);
    return valid ? self : nil;
}

@end
