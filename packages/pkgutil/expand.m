#import "expand.h"
#include <sys/stat.h>
#include <unistd.h>

static NSString *member_path(xar_file_t file) {
    char *path = xar_get_path(file);
    NSString *result = @(path);
    free(path);
    return result;
}

void each_member(xar_t archive, void (^action)(xar_file_t file, NSString *path)) {
    xar_iter_t iterator = xar_iter_new();
    for (xar_file_t file = xar_file_first(archive, iterator); file; file = xar_file_next(iterator)) {
        action(file, member_path(file));
    }
    xar_iter_free(iterator);
}

bool is_payload(NSString *path) {
    return [@[ @"Payload", @"LargeSegmentedPayload" ] containsObject:path.lastPathComponent];
}

NSString *extract_member(xar_t archive, xar_file_t file, NSString *target, payload_encoding *unpacked) {
    NSString *path = member_path(file);
    const char *type = nullptr;
    xar_prop_get(file, "type", &type);
    bool directory = type && strcmp(type, "directory") == 0;
    if ([path.pathComponents containsObject:@".."] || (!directory && (!type || strcmp(type, "file") != 0))) {
        return [NSString stringWithFormat:@"Skipping entry with unsafe name or type: %@", path];
    }
    NSString *failure = [NSString stringWithFormat:@"Problem extracting file from package: %@", path];
    if (directory || !unpacked) {
        return xar_extract_tofile(archive, file, target.fileSystemRepresentation) == 0 ? nil : failure;
    }
    payload *content = mkdir(target.fileSystemRepresentation, 0755) == 0 ? payload_open(archive, file) : nullptr;
    if (!content) {
        return failure;
    }
    *unpacked = payload_format(content);
    char *reason = payload_extract(content, &(extraction){
                                                .directory = target.fileSystemRepresentation,
                                                .preserve_owner = geteuid() == 0,
                                            });
    if (!reason) {
        return nil;
    }
    failure = [NSString stringWithFormat:@"Error encountered while processing file: %@: %s", path, reason];
    free(reason);
    return failure;
}
