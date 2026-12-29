#include "bom_writer.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "bom_cksum.h"

#define HEADER_SIZE 0x200
#define NODE_HEADER_SIZE 12
#define TREE_PAGE 4096
#define LINK_TREE_PAGE 64
#define VARIANT_TREE_PAGE 128
#define ARCHITECTURES 64

struct buffer {
    uint8_t *data;
    size_t length, capacity;
};

struct store {
    struct buffer *blocks;
    uint32_t count;
};

struct slice {
    uint32_t type, subtype;
    uint64_t offset, size;
    uint32_t checksum;
};

struct contents {
    uint32_t checksum;
    bool fat;
    size_t slice_count;
    struct slice slices[ARCHITECTURES];
};

struct total {
    uint32_t type;
    uint64_t size;
};

struct entry {
    uint32_t value, key;
};

static void *allocate(void *old, size_t size) {
    void *memory = realloc(old, size ?: 1);
    if (!memory) {
        fputs("mkbom: out of memory\n", stderr);
        exit(1);
    }
    return memory;
}

static void append(struct buffer *buffer, const void *data, size_t length) {
    if (buffer->length + length > buffer->capacity) {
        buffer->capacity = (buffer->length + length) * 2;
        buffer->data = allocate(buffer->data, buffer->capacity);
    }
    if (data) {
        memcpy(buffer->data + buffer->length, data, length);
    } else {
        memset(buffer->data + buffer->length, 0, length);
    }
    buffer->length += length;
}

static void append_byte(struct buffer *buffer, uint8_t value) {
    append(buffer, &value, 1);
}

static void append_short(struct buffer *buffer, uint16_t value) {
    value = OSSwapHostToBigInt16(value);
    append(buffer, &value, sizeof(value));
}

static void append_word(struct buffer *buffer, uint32_t value) {
    value = OSSwapHostToBigInt32(value);
    append(buffer, &value, sizeof(value));
}

static uint32_t add_block(struct store *store, struct buffer block) {
    if (!(store->count & (store->count + 1))) {
        store->blocks = allocate(store->blocks, (store->count + 1) * 2 * sizeof(*store->blocks));
    }
    store->blocks[++store->count] = block;
    return store->count;
}

static uint32_t add_word(struct store *store, uint32_t value) {
    struct buffer block = {};
    append_word(&block, value);
    return add_block(store, block);
}

static uint32_t add_string(struct store *store, const uint32_t *prefix, const char *string) {
    struct buffer block = {};
    if (prefix) {
        append_word(&block, *prefix);
    }
    append(&block, string, strlen(string) + 1);
    return add_block(store, block);
}

// Sorted entries fill the leaves from left to right. An inner node pairs every child but the last with the greatest key
// below it.
static uint32_t add_tree(struct store *store, const struct entry *entries, size_t entry_count, uint32_t page) {
    size_t capacity = (page - NODE_HEADER_SIZE) / sizeof(struct entry);
    size_t node_count = entry_count ? (entry_count + capacity - 1) / capacity : 1;
    struct entry *nodes = allocate(NULL, node_count * sizeof(*nodes));
    for (size_t i = 0; i < node_count; i++) {
        size_t first = i * entry_count / node_count, end = (i + 1) * entry_count / node_count;
        struct buffer block = {};
        append_short(&block, 1);
        append_short(&block, (uint16_t)(end - first));
        append_word(&block, i + 1 < node_count ? store->count + 2 : 0);
        append_word(&block, i ? store->count : 0);
        for (size_t j = first; j < end; j++) {
            append_word(&block, entries[j].value);
            append_word(&block, entries[j].key);
        }
        append(&block, NULL, page - block.length);
        nodes[i] = (struct entry){add_block(store, block), end ? entries[end - 1].key : 0};
    }
    while (node_count > 1) {
        size_t parent_count = (node_count + capacity - 1) / capacity;
        for (size_t i = 0; i < parent_count; i++) {
            size_t first = i * node_count / parent_count, end = (i + 1) * node_count / parent_count;
            struct buffer block = {};
            append_short(&block, 0);
            append_short(&block, (uint16_t)(end - first - 1));
            append(&block, NULL, 8);
            for (size_t j = first; j < end; j++) {
                append_word(&block, nodes[j].value);
                append_word(&block, j + 1 < end ? nodes[j].key : 0);
            }
            append(&block, NULL, page - block.length);
            nodes[i] = (struct entry){add_block(store, block), nodes[end - 1].key};
        }
        node_count = parent_count;
    }
    struct buffer header = {};
    append(&header, "tree", 4);
    append_word(&header, 1);
    append_word(&header, nodes[0].value);
    append_word(&header, page);
    append_word(&header, (uint32_t)entry_count);
    append_byte(&header, 0);
    free(nodes);
    return add_block(store, header);
}

static uint32_t checksum(const uint8_t *data, uint64_t length) {
    bm_cksum_ctx context;
    bm_cksum_init(&context);
    bm_cksum_feed(&context, data, length);
    return bm_cksum_finish(&context, length);
}

static void read_slices(struct contents *contents, const uint8_t *data, uint64_t size) {
    if (size < sizeof(struct mach_header)) {
        return;
    }
    uint32_t magic = OSReadBigInt32(data, 0);
    if (magic == MH_MAGIC || magic == MH_MAGIC_64) {
        contents->slices[0] = (struct slice){OSReadBigInt32(data, 4), OSReadBigInt32(data, 8), 0, size, contents->checksum};
        contents->slice_count = 1;
    } else if (magic == MH_CIGAM || magic == MH_CIGAM_64) {
        contents->slices[0] =
            (struct slice){OSReadLittleInt32(data, 4), OSReadLittleInt32(data, 8), 0, size, contents->checksum};
        contents->slice_count = 1;
    } else if (magic == FAT_MAGIC) {
        uint32_t count = OSReadBigInt32(data, 4);
        if (count > ARCHITECTURES || size < sizeof(struct fat_header) + count * sizeof(struct fat_arch)) {
            return;
        }
        for (uint32_t i = 0; i < count; i++) {
            const uint8_t *arch = data + sizeof(struct fat_header) + i * sizeof(struct fat_arch);
            uint64_t offset = OSReadBigInt32(arch, 8), length = OSReadBigInt32(arch, 12);
            if (offset > size || length > size - offset) {
                return;
            }
            contents->slices[i] = (struct slice){OSReadBigInt32(arch, 0), OSReadBigInt32(arch, 4), offset, length,
                                                 checksum(data + offset, length)};
        }
        contents->fat = true;
        contents->slice_count = count;
    }
}

static void read_contents(const bm_path *path, struct contents *contents) {
    int fd = open(path->path, O_RDONLY);
    uint64_t size = (uint64_t)path->st.st_size;
    const uint8_t *data = MAP_FAILED;
    if (fd >= 0 && size) {
        data = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    }
    close(fd);
    if (data == MAP_FAILED) {
        contents->checksum = checksum(NULL, 0);
        return;
    }
    contents->checksum = checksum(data, size);
    read_slices(contents, data, size);
    munmap((void *)data, size);
}

static struct buffer path_record(const bm_walk *walk, const bm_path *path, const struct contents *contents) {
    struct buffer record = {};
    append_byte(&record, path->type);
    append_byte(&record, 1);
    if (walk->mode == BM_MODE_PATHONLY) {
        append_short(&record, 0);
        return record;
    }
    append_short(&record, path->bare                       ? 1
                          : walk->mode == BM_MODE_FILELIST ? 3
                          : contents->slice_count == 0     ? 0x000f
                          : contents->fat                  ? 0x200f
                                                           : 0x100f);
    append_short(&record, (uint16_t)path->st.st_mode);
    append_word(&record, path->st.st_uid);
    append_word(&record, path->st.st_gid);
    append_word(&record, (uint32_t)path->st.st_mtime);
    append_word(&record, (uint32_t)path->st.st_size);
    append_byte(&record, 1);
    append_word(&record, contents->checksum);
    if (contents->slice_count) {
        append_byte(&record, 1);
        append_word(&record, (uint32_t)contents->slice_count);
        for (size_t i = 0; i < contents->slice_count; i++) {
            const struct slice *slice = &contents->slices[i];
            append_word(&record, slice->type);
            append_word(&record, slice->subtype);
            append_word(&record, (uint32_t)slice->size);
            append_word(&record, slice->checksum);
        }
        append(&record, NULL, 8);
    } else if (path->type == BM_TYPE_LNK) {
        append_word(&record, (uint32_t)strlen(path->link) + 1);
        append(&record, path->link, strlen(path->link) + 1);
        append(&record, NULL, 8);
    } else {
        append_word(&record, 0);
        if (path->type == BM_TYPE_REG) {
            append(&record, NULL, 4);
        }
    }
    return record;
}

static struct total *find_total(struct total *totals, size_t *count, uint32_t type) {
    for (size_t i = 0; i < *count; i++) {
        if (totals[i].type == type) {
            return &totals[i];
        }
    }
    if (*count == ARCHITECTURES) {
        return NULL;
    }
    totals[*count] = (struct total){.type = type};
    return &totals[(*count)++];
}

static int compare_paths(const void *a, const void *b) {
    const bm_path *left = *(const bm_path *const *)a, *right = *(const bm_path *const *)b;
    if (left->parent != right->parent) {
        return left->parent < right->parent ? -1 : 1;
    }
    return strcmp(left->name, right->name);
}

static int compare_strings(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static uint32_t add_links(struct store *store, const bm_walk *walk, const bm_group *group) {
    char **paths = allocate(NULL, group->nmem * sizeof(*paths));
    for (size_t i = 0; i < group->nmem; i++) {
        paths[i] = bm_relpath(walk, group->members[i]);
    }
    qsort(paths, group->nmem, sizeof(*paths), compare_strings);
    struct entry *entries = allocate(NULL, group->nmem * sizeof(*entries));
    for (size_t i = 0; i < group->nmem; i++) {
        entries[i].value = add_block(store, (struct buffer){});
        entries[i].key = add_string(store, NULL, paths[i]);
        free(paths[i]);
    }
    uint32_t tree = add_tree(store, entries, group->nmem, LINK_TREE_PAGE);
    free(entries);
    free(paths);
    return tree;
}

static int write_store(const struct store *store, const struct buffer *variables, FILE *file) {
    struct buffer index = {};
    uint64_t offset = HEADER_SIZE;
    append_word(&index, store->count + 1);
    append(&index, NULL, 8);
    for (uint32_t i = 1; i <= store->count; i++) {
        append_word(&index, (uint32_t)offset);
        append_word(&index, (uint32_t)store->blocks[i].length);
        offset += store->blocks[i].length;
    }
    append_word(&index, 0);
    if (offset + index.length + variables->length > UINT32_MAX) {
        errno = EFBIG;
        return -1;
    }
    struct buffer header = {};
    append(&header, "BOMStore", 8);
    append_word(&header, 1);
    append_word(&header, store->count);
    append_word(&header, (uint32_t)offset);
    append_word(&header, (uint32_t)index.length);
    append_word(&header, (uint32_t)(offset + index.length));
    append_word(&header, (uint32_t)variables->length);
    append(&header, NULL, HEADER_SIZE - header.length);
    fwrite(header.data, header.length, 1, file);
    for (uint32_t i = 1; i <= store->count; i++) {
        fwrite(store->blocks[i].data, store->blocks[i].length, 1, file);
    }
    fwrite(index.data, index.length, 1, file);
    fwrite(variables->data, variables->length, 1, file);
    free(header.data);
    free(index.data);
    return ferror(file) ? -1 : 0;
}

static void add_variable(struct buffer *variables, const char *name, uint32_t block) {
    append_word(variables, block);
    append_byte(variables, (uint8_t)strlen(name));
    append(variables, name, strlen(name));
}

int bm_write_bom(const bm_walk *walk, const char *out_path, char *errbuf, size_t errbufsz) {
    FILE *file = fopen(out_path, "wb");
    if (!file) {
        snprintf(errbuf, errbufsz, "%s", strerror(errno));
        return -1;
    }
    struct store store = {};
    struct entry *entries = allocate(NULL, walk->npaths * sizeof(*entries));
    const bm_path **sorted = allocate(NULL, walk->npaths * sizeof(*sorted));
    uint32_t *records = allocate(NULL, walk->npaths * sizeof(*records));
    struct total totals[ARCHITECTURES] = {};
    size_t path_count = 0, total_count = 1, large_count = 0;
    bool has_files = false;
    struct entry *large = NULL;
    for (size_t i = 0; i < walk->npaths; i++) {
        const bm_path *path = &walk->paths[i];
        if (path->type == BM_TYPE_SPC) {
            continue;
        }
        sorted[path_count++] = path;
        if (path->rank > 1) {
            records[i] = records[walk->groups[path->group].first_pid - 1];
            continue;
        }
        struct contents contents = {.checksum = path->cksum};
        if (walk->mode == BM_MODE_DIR && !path->bare) {
            if (path->type == BM_TYPE_REG) {
                read_contents(path, &contents);
            } else if (path->type == BM_TYPE_LNK) {
                contents.checksum = checksum((const uint8_t *)path->link, strlen(path->link));
            }
        }
        records[i] = add_block(&store, path_record(walk, path, &contents));
        if (path->type == BM_TYPE_DIR || walk->mode == BM_MODE_PATHONLY) {
            continue;
        }
        has_files = true;
        if (!contents.slice_count) {
            totals[0].size += (uint64_t)path->st.st_size;
        }
        for (size_t j = 0; j < contents.slice_count; j++) {
            struct total *total = find_total(totals, &total_count, contents.slices[j].type);
            if (total) {
                total->size += contents.slices[j].size;
            }
        }
        if (path->st.st_size > UINT32_MAX) {
            struct buffer size = {};
            append_word(&size, (uint32_t)(path->st.st_size >> 32));
            append_word(&size, (uint32_t)path->st.st_size);
            large = allocate(large, (large_count + 1) * sizeof(*large));
            large[large_count].value = add_block(&store, size);
            large[large_count++].key = add_word(&store, records[i]);
        }
    }
    qsort(sorted, path_count, sizeof(*sorted), compare_paths);
    for (size_t i = 0; i < path_count; i++) {
        struct buffer identity = {};
        append_word(&identity, sorted[i]->pid);
        append_word(&identity, records[sorted[i] - walk->paths]);
        entries[i].value = add_block(&store, identity);
        entries[i].key = add_string(&store, &sorted[i]->parent, sorted[i]->name);
    }
    struct buffer variables = {}, information = {}, variants = {};
    append_word(&information, 1);
    append_word(&information, (uint32_t)walk->npaths + 1);
    append_word(&information, has_files ? (uint32_t)total_count : 0);
    for (size_t i = 0; has_files && i < total_count; i++) {
        append_word(&information, totals[i].type);
        append_word(&information, 0);
        append_word(&information, (uint32_t)totals[i].size);
        append_word(&information, 0);
    }
    append_word(&variables, 5);
    add_variable(&variables, "BomInfo", add_block(&store, information));
    add_variable(&variables, "Paths", add_tree(&store, entries, path_count, TREE_PAGE));
    entries = allocate(entries, walk->ngroups * sizeof(*entries));
    for (size_t i = 0; i < walk->ngroups; i++) {
        entries[i].value = add_word(&store, add_links(&store, walk, &walk->groups[i]));
        entries[i].key = add_word(&store, records[walk->groups[i].first_pid - 1]);
    }
    add_variable(&variables, "HLIndex", add_tree(&store, entries, walk->ngroups, TREE_PAGE));
    append_word(&variants, 1);
    append_word(&variants, add_tree(&store, NULL, 0, VARIANT_TREE_PAGE));
    append(&variants, NULL, 5);
    add_variable(&variables, "VIndex", add_block(&store, variants));
    add_variable(&variables, "Size64", add_tree(&store, large, large_count, TREE_PAGE));
    int result = write_store(&store, &variables, file);
    if (fclose(file)) {
        result = -1;
    }
    if (result) {
        snprintf(errbuf, errbufsz, "%s", strerror(errno));
    }
    for (uint32_t i = 1; i <= store.count; i++) {
        free(store.blocks[i].data);
    }
    free(store.blocks);
    free(variables.data);
    free(entries);
    free(sorted);
    free(records);
    free(large);
    return result;
}
