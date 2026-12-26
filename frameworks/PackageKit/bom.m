#import "bom.h"
#include <libkern/OSByteOrder.h>

enum { NODE_HEADER = 12, INFO_SIZE = 31 };

@implementation BOMFile
@end

// The store of blocks that a bill of materials consists of. All numbers in it are big-endian.
@interface BOMStore : NSObject
@end

@implementation BOMStore {
    NSData *_data;
    const uint8_t *_bytes;
    uint32_t _index;
    uint32_t _count;
}

static uint32_t number(const uint8_t *bytes) {
    return OSReadBigInt32(bytes, 0);
}

- (const uint8_t *)bytesAt:(uint64_t)offset size:(uint64_t)size {
    return offset + size <= _data.length ? _bytes + offset : NULL;
}

- (instancetype)initWithData:(NSData *)data {
    if ((self = [super init])) {
        _data = data;
        _bytes = data.bytes;
        if (data.length < 32 || memcmp(_bytes, "BOMStore", 8) != 0) {
            return nil;
        }
        _index = number(_bytes + 16);
        const uint8_t *count = [self bytesAt:_index size:4];
        _count = count ? number(count) : 0;
    }
    return self;
}

- (const uint8_t *)block:(uint32_t)identifier size:(uint32_t *)size {
    if (identifier >= _count) {
        return NULL;
    }
    const uint8_t *entry = [self bytesAt:_index + 4 + (uint64_t)identifier * 8 size:8];
    if (!entry) {
        return NULL;
    }
    *size = number(entry + 4);
    return [self bytesAt:number(entry) size:*size];
}

- (uint32_t)rootOfTree:(const char *)name {
    uint32_t offset = number(_bytes + 24);
    const uint8_t *header = [self bytesAt:offset size:4];
    uint32_t count = header ? number(header) : 0;
    uint64_t position = (uint64_t)offset + 4;
    while (count-- > 0) {
        const uint8_t *variable = [self bytesAt:position size:5];
        uint8_t length = variable ? variable[4] : 0;
        const uint8_t *text = variable ? [self bytesAt:position + 5 size:length] : NULL;
        if (!text) {
            return 0;
        }
        if (length == strlen(name) && memcmp(text, name, length) == 0) {
            uint32_t size;
            const uint8_t *tree = [self block:number(variable) size:&size];
            return tree && size >= 12 && memcmp(tree, "tree", 4) == 0 ? number(tree + 8) : 0;
        }
        position += 5 + length;
    }
    return 0;
}

// Calls the block with the value and the key of each entry.
- (BOOL)enumerateTree:(const char *)name
                block:(BOOL (^)(const uint8_t *value, uint32_t valueSize, const uint8_t *key, uint32_t keySize))block {
    uint32_t node = [self rootOfTree:name];
    BOOL leaves = NO;
    // A damaged tree can contain a cycle.
    for (uint32_t visited = 0; node && visited < _count; ++visited) {
        uint32_t size;
        const uint8_t *bytes = [self block:node size:&size];
        if (!bytes || size < NODE_HEADER) {
            return NO;
        }
        BOOL leaf = OSReadBigInt16(bytes, 0) != 0;
        uint16_t count = OSReadBigInt16(bytes, 2);
        if (size < NODE_HEADER + (uint32_t)count * 8) {
            return NO;
        }
        if (!leaf) {
            if (leaves || count == 0) {
                return NO;
            }
            node = number(bytes + NODE_HEADER);
            continue;
        }
        leaves = YES;
        for (uint16_t index = 0; index < count; ++index) {
            const uint8_t *entry = bytes + NODE_HEADER + index * 8;
            uint32_t valueSize, keySize;
            const uint8_t *value = [self block:number(entry) size:&valueSize];
            const uint8_t *key = [self block:number(entry + 4) size:&keySize];
            if (!value || !key || !block(value, valueSize, key, keySize)) {
                return NO;
            }
        }
        node = number(bytes + 4);
    }
    return leaves && !node;
}

@end

static BOMFile *read_file(BOMStore *store, uint32_t block, NSString *name) {
    uint32_t size;
    const uint8_t *info = [store block:block size:&size];
    if (!info || size < INFO_SIZE) {
        return nil;
    }
    BOMFile *file = [BOMFile new];
    file.path = name;
    file.type = info[0];
    file.mode = OSReadBigInt16(info, 4);
    file.uid = number(info + 6);
    file.gid = number(info + 10);
    file.modificationTime = number(info + 14);
    file.size = number(info + 18);
    file.checksum = number(info + 23);
    uint32_t length = number(info + 27);
    if (length > 1 && length <= size - INFO_SIZE) {
        file.linkTarget = [[NSString alloc] initWithBytes:info + INFO_SIZE
                                                   length:length - 1
                                                 encoding:NSUTF8StringEncoding];
    }
    return file;
}

NSArray<BOMFile *> *bom_files(NSData *data) {
    BOMStore *store = [[BOMStore alloc] initWithData:data];
    NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *children = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, BOMFile *> *files = [NSMutableDictionary dictionary];
    BOOL complete = [store
        enumerateTree:"Paths"
                block:^(const uint8_t *value, uint32_t valueSize, const uint8_t *key, uint32_t keySize) {
                    if (valueSize < 8 || keySize < 5 || key[keySize - 1] != '\0') {
                        return NO;
                    }
                    NSNumber *identifier = @(number(value)), *parent = @(number(key));
                    NSString *name = [[NSString alloc] initWithBytes:key + 4
                                                              length:keySize - 5
                                                            encoding:NSUTF8StringEncoding];
                    BOMFile *file = name ? read_file(store, number(value + 4), name) : nil;
                    if (!file || files[identifier]) {
                        return NO;
                    }
                    files[identifier] = file;
                    if (!children[parent]) {
                        children[parent] = [NSMutableArray array];
                    }
                    [children[parent] addObject:identifier];
                    return YES;
                }];
    if (!complete) {
        return nil;
    }
    NSMutableArray<BOMFile *> *result = [NSMutableArray arrayWithCapacity:files.count];
    NSMutableArray<NSNumber *> *pending = [NSMutableArray array];
    // Bills of materials of the system can have further roots, which lsbom does not list.
    NSNumber *root = children[@0].firstObject;
    if (root) {
        files[root].path = @"";
        [pending addObject:root];
    }
    while (pending.count) {
        NSNumber *identifier = pending.lastObject;
        [pending removeLastObject];
        BOMFile *file = files[identifier];
        [result addObject:file];
        for (NSNumber *child in children[identifier].reverseObjectEnumerator) {
            files[child].path = [file.path stringByAppendingPathComponent:files[child].path];
            [pending addObject:child];
        }
    }
    return result;
}
