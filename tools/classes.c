#include <mach-o/getsect.h>
#include <objc/runtime.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <uuid/uuid.h>

typedef struct {
    uint64_t version;
    uint64_t load_address;
    uint64_t text_size;
    uuid_t uuid;
    const char *path;
    uint64_t text_offset;
} cache_image;

extern int dyld_shared_cache_iterate_text(const uuid_t, void (^)(const cache_image *));
extern const uint8_t *_dyld_get_shared_cache_range(size_t *);
extern bool _dyld_get_shared_cache_uuid(uuid_t);

int main(void) {
    uuid_t uuid;
    size_t size;
    const uint8_t *base = _dyld_get_shared_cache_range(&size);
    if (!base || !_dyld_get_shared_cache_uuid(uuid)) {
        return 1;
    }
    return dyld_shared_cache_iterate_text(uuid, ^(const cache_image *image) {
        if (strncmp(image->path, "/System/iOSSupport/", sizeof("/System/iOSSupport/") - 1) == 0) {
            return;
        }
        const struct mach_header_64 *header = (const void *)(base + image->text_offset);
        const struct load_command *command = (const void *)(header + 1);
        for (uint32_t i = 0; i < header->ncmds; i++) {
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *segment = (const void *)command;
                unsigned long length = 0;
                const Class *classes =
                    (const void *)getsectiondata(header, segment->segname, "__objc_classlist", &length);
                for (size_t j = 0; j < length / sizeof(Class); j++) {
                    Class cls = classes[j];
                    printf("%p\t%p\t%s\t%s\n", cls, class_getSuperclass(cls), image->path, class_getName(cls));
                }
            }
            command = (const void *)((const uint8_t *)command + command->cmdsize);
        }
    });
}
