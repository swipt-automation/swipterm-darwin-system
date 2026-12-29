#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#define EXPORT SWIPTERM_EXPORT

// Handles are stable master pointers. Data moves only on an explicit resize.
typedef struct {
    Ptr bytes;
    Size size;
    BOOL locked;
} Master;

EXPORT Handle CSMemNewHandle(Size size, OSErr *error) {
    Master *master = size < 0 ? nullptr : calloc(1, sizeof(*master));
    if (master) {
        master->bytes = calloc(1, size ?: 1);
        if (!master->bytes) {
            free(master);
            master = nullptr;
        } else {
            master->size = size;
        }
    }
    if (error) {
        *error = master ? noErr : memFullErr;
    }
    return (Handle)master;
}

EXPORT Handle NewHandle(Size size) {
    return CSMemNewHandle(size, nullptr);
}

EXPORT void HLock(Handle handle) {
    if (handle) {
        ((Master *)handle)->locked = YES;
    }
}

EXPORT void HUnlock(Handle handle) {
    if (handle) {
        ((Master *)handle)->locked = NO;
    }
}

EXPORT Size CSMemGetHandleSize(Handle handle, OSErr *error) {
    if (error) {
        *error = handle ? noErr : nilHandleErr;
    }
    return handle ? ((Master *)handle)->size : 0;
}

EXPORT Size GetHandleSize(Handle handle) {
    return CSMemGetHandleSize(handle, nullptr);
}

EXPORT OSErr CSMemSetHandleSize(Handle handle, Size size) {
    Master *master = (Master *)handle;
    if (!master || size < 0) {
        return paramErr;
    }
    if (master->locked && size > master->size) {
        return memFullErr;
    }
    if (!master->locked) {
        Ptr bytes = realloc(master->bytes, size ?: 1);
        if (!bytes) {
            return memFullErr;
        }
        master->bytes = bytes;
    }
    master->size = size;
    return noErr;
}

EXPORT void SetHandleSize(Handle handle, Size size) {
    CSMemSetHandleSize(handle, size);
}

EXPORT OSErr CSMemDisposeHandle(Handle handle) {
    if (!handle) {
        return nilHandleErr;
    }
    free(*handle);
    free(handle);
    return noErr;
}

EXPORT void DisposeHandle(Handle handle) {
    CSMemDisposeHandle(handle);
}

EXPORT OSErr PtrToHand(const void *pointer, Handle *out, long size) {
    if (!out || size < 0 || (!pointer && size)) {
        return paramErr;
    }
    *out = NewHandle(size);
    if (!*out) {
        return memFullErr;
    }
    if (size) {
        memcpy(**out, pointer, size);
    }
    return noErr;
}

static uint16_t get16(const uint8_t *p) {
    return ((uint16_t)p[0] << 8) | p[1];
}

static uint32_t get32(const uint8_t *p) {
    return ((uint32_t)get16(p) << 16) | get16(p + 2);
}

static void put16(uint8_t *p, uint16_t value) {
    p[0] = value >> 8;
    p[1] = (uint8_t)value;
}

static void put32(uint8_t *p, uint32_t value) {
    put16(p, value >> 16);
    put16(p + 2, value);
}

@interface SwiptermResource : NSObject
@property ResID number;
@property ResType type;
@property ResAttributes attributes;
@property(copy) NSData *name;
@property(copy) NSData *data;
@property Handle handle;
@property uint32_t dataOffset;
@property uint16_t nameOffset;
@property uint32_t index;
@end
@implementation SwiptermResource

- (void)dealloc {
    if (_handle) {
        DisposeHandle(_handle);
    }
}

@end

@interface SwiptermResourceMap : NSObject
@property FSIORefNum fd;
@property ResFileRefNum reference;
@property ResFileAttributes attributes;
@property BOOL dirty;
@property(strong) NSMutableArray<SwiptermResource *> *entries;
- (BOOL)read:(NSData *)data;
- (OSErr)save;
@end

@implementation SwiptermResourceMap

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _entries = [NSMutableArray array];
    }
    return self;
}

- (BOOL)read:(NSData *)data {
    const uint8_t *p = data.bytes;
    size_t size = data.length;
    if (!size) {
        return YES;
    }
    if (size < 16) {
        return NO;
    }
    size_t base = get32(p), offset = get32(p + 4), bytes = get32(p + 8), length = get32(p + 12);
    if (base + bytes > size || offset + length > size || length < 30) {
        return NO;
    }
    const uint8_t *map = p + offset;
    _attributes = get16(map + 22);
    size_t types = get16(map + 24), names = get16(map + 26);
    if (types + 2 > length || names > length) {
        return NO;
    }
    size_t count = (uint16_t)(get16(map + types) + 1);
    if (types + 2 + count * 8 > length) {
        return NO;
    }
    for (size_t i = 0; i < count; ++i) {
        const uint8_t *type = map + types + 2 + 8 * i;
        size_t refs = types + get16(type + 6), total = (size_t)get16(type + 4) + 1;
        if (refs + total * 12 > length) {
            return NO;
        }
        for (size_t j = 0; j < total; ++j) {
            const uint8_t *ref = map + refs + j * 12;
            size_t body = get32(ref + 4) & 0xffffff;
            if (body + 4 > bytes) {
                return NO;
            }
            uint32_t n = get32(p + base + body);
            if (body + 4 + n > bytes) {
                return NO;
            }
            SwiptermResource *resource = [SwiptermResource new];
            resource.number = get16(ref);
            resource.type = get32(type);
            resource.attributes = ref[4];
            resource.dataOffset = body;
            resource.data = [data subdataWithRange:NSMakeRange(base + body + 4, n)];
            uint16_t index = get16(ref + 2);
            if (index != UINT16_MAX) {
                size_t start = names + index;
                if (start >= length || start + 1 + map[start] > length) {
                    return NO;
                }
                resource.name = [NSData dataWithBytes:map + start length:map[start] + 1];
            }
            [_entries addObject:resource];
        }
    }
    [_entries sortUsingComparator:^NSComparisonResult(SwiptermResource *a, SwiptermResource *b) {
        return [@(a.dataOffset) compare:@(b.dataOffset)];
    }];
    return YES;
}

- (OSErr)save {
    if (!_dirty) {
        return noErr;
    }
    if (_fd < 0) {
        return permErr;
    }
    NSMutableOrderedSet *types = [NSMutableOrderedSet orderedSet];
    for (SwiptermResource *item in _entries) {
        [types addObject:@(item.type)];
    }
    size_t namesOffset = 30 + 8 * types.count + 12 * _entries.count;
    if (namesOffset > UINT16_MAX) {
        return mapReadErr;
    }
    NSMutableData *map = [NSMutableData dataWithLength:namesOffset];
    NSMutableData *data = [NSMutableData dataWithLength:256];
    NSMutableData *names = [NSMutableData data];
    uint8_t *m = map.mutableBytes;
    // Resource data and names follow insertion order, but references are grouped by type.
    // The map's file reference and handle slots retain their native byte order.
    uint32_t index = 0;
    for (SwiptermResource *item in _entries) {
        if (data.length - 256 > 0xffffff || names.length >= UINT16_MAX || item.data.length > UINT32_MAX) {
            return mapReadErr;
        }
        item.index = ++index;
        item.dataOffset = (uint32_t)(data.length - 256);
        item.nameOffset = item.name.length > 1 ? names.length : UINT16_MAX;
        if (item.nameOffset != UINT16_MAX) {
            [names appendData:item.name];
        }
        uint32_t length = CFSwapInt32HostToBig((uint32_t)item.data.length);
        [data appendBytes:&length length:4];
        [data appendData:item.data];
    }
    if (index) {
        memcpy(m + 20, &_reference, sizeof(_reference));
    }
    put16(m + 22, _attributes);
    put16(m + 24, 28);
    put16(m + 26, namesOffset);
    put16(m + 28, types.count - 1);
    size_t ref = 30 + types.count * 8;
    for (NSUInteger i = 0; i < types.count; ++i) {
        ResType type = [types[i] unsignedIntValue];
        uint8_t *entry = m + 30 + i * 8;
        put32(entry, type);
        put16(entry + 6, ref - 28);
        unsigned count = 0;
        for (SwiptermResource *item in _entries) {
            if (item.type != type) {
                continue;
            }
            put16(m + ref, item.number);
            put16(m + ref + 2, item.nameOffset);
            put32(m + ref + 4, ((uint32_t)item.attributes << 24) | item.dataOffset);
            uint32_t handle = item.index;
            memcpy(m + ref + 8, &handle, sizeof(handle));
            ref += 12;
            ++count;
        }
        put16(entry + 4, count - 1);
    }
    put32(m, 256);
    put32(m + 4, (uint32_t)data.length);
    put32(m + 8, (uint32_t)data.length - 256);
    put32(m + 12, (uint32_t)(map.length + names.length));
    memcpy(data.mutableBytes, m, 16);
    [data appendData:map];
    [data appendData:names];
    OSErr error = FSWriteFork(_fd, fsFromStart, 0, data.length, data.bytes, nullptr);
    if (!error) {
        error = FSSetForkSize(_fd, fsFromStart, data.length);
    }
    if (!error) {
        _dirty = NO;
    }
    return error;
}

@end

static _Thread_local OSErr last_error;
static _Thread_local ResFileRefNum current = -1;
static _Thread_local Boolean load_data = true;

static NSMutableDictionary<NSNumber *, SwiptermResourceMap *> *maps(void) {
    static NSMutableDictionary *files;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ files = [NSMutableDictionary dictionary]; });
    return files;
}

static SwiptermResourceMap *file_map(ResFileRefNum fd) {
    @synchronized(maps()) {
        return maps()[@(fd)];
    }
}

static SwiptermResource *resource_for(Handle handle, SwiptermResourceMap **owner) {
    if (!handle) {
        return nil;
    }
    @synchronized(maps()) {
        for (SwiptermResourceMap *map in maps().allValues) {
            for (SwiptermResource *item in map.entries) {
                if (item.handle == handle) {
                    if (owner) {
                        *owner = map;
                    }
                    last_error = noErr;
                    return item;
                }
            }
        }
    }
    last_error = resNotFound;
    return nil;
}

static Handle load(SwiptermResource *item) {
    if (!item) {
        last_error = resNotFound;
        return nullptr;
    }
    last_error = noErr;
    if (!item.handle) {
        Handle handle = nullptr;
        last_error = PtrToHand(item.data.bytes, &handle, load_data ? (long)item.data.length : 0);
        if (handle && load_data) {
            CoreEndianFlipData(kCoreEndianResourceManagerDomain, item.type, item.number, *handle, item.data.length,
                               false);
        }
        item.handle = handle;
    }
    return item.handle;
}

EXPORT OSErr ResError(void) {
    return last_error;
}

EXPORT ResFileRefNum CurResFile(void) {
    return current;
}

EXPORT void UseResFile(ResFileRefNum fd) {
    last_error = fd == -1 || file_map(fd) ? noErr : resFNotFound;
    if (!last_error) {
        current = fd;
    }
}

EXPORT void SetResLoad(Boolean value) {
    load_data = value;
}

EXPORT ResFileAttributes GetResFileAttrs(ResFileRefNum fd) {
    return file_map(fd).attributes;
}

EXPORT ResFileRefNum HomeResFile(Handle handle) {
    SwiptermResourceMap *owner = nil;
    return resource_for(handle, &owner) ? owner.reference : -1;
}

EXPORT OSErr FSOpenResourceFile(const FSRef *ref, UniCharCount length, const UniChar *name, SInt8 access,
                                ResFileRefNum *out) {
    FSIORefNum fd;
    OSErr error = FSOpenFork(ref, length, name, access, &fd);
    if (error) {
        return last_error = error;
    }
    SInt64 size = 0;
    error = FSGetForkSize(fd, &size);
    SwiptermResourceMap *map = [SwiptermResourceMap new];
    if (!error && size > 256 << 20) {
        error = mapReadErr;
    }
    if (!error) {
        NSMutableData *data = [NSMutableData dataWithLength:size];
        if (size) {
            error = FSReadFork(fd, fsFromStart, 0, size, data.mutableBytes, nullptr);
        }
        if (!error && ![map read:data]) {
            error = mapReadErr;
        }
    }
    if (error) {
        FSCloseFork(fd);
        return last_error = error;
    }
    map.fd = fd;
    // Carbon allocates resource references independently of the backing POSIX descriptors.
    @synchronized(maps()) {
        static ResFileRefNum next = 8;
        if (maps().count >= INT16_MAX - 7) {
            FSCloseFork(fd);
            return last_error = tmfoErr;
        }
        while (maps()[@(next)]) {
            next = next == INT16_MAX ? 8 : next + 1;
        }
        map.reference = next;
        maps()[@(next)] = map;
        next = next == INT16_MAX ? 8 : next + 1;
    }
    current = *out = map.reference;
    return last_error = noErr;
}

EXPORT OSErr FSCreateResourceFork(const FSRef *ref, UniCharCount length, const UniChar *name, UInt32 flags) {
    (void)flags;
    ResFileRefNum fd;
    OSErr error = FSOpenResourceFile(ref, length, name, fsRdWrPerm, &fd);
    if (error) {
        return error;
    }
    SwiptermResourceMap *map = file_map(fd);
    map.dirty = YES;
    CloseResFile(fd);
    return last_error;
}

EXPORT OSErr FSCreateResourceFile(const FSRef *parent, UniCharCount count, const UniChar *filename,
                                  FSCatalogInfoBitmap fields, const FSCatalogInfo *info, UniCharCount length,
                                  const UniChar *fork, FSRef *ref, FSSpecPtr spec) {
    FSRef local;
    if (!ref) {
        ref = &local;
    }
    OSErr error = FSCreateFileUnicode(parent, count, filename, fields, info, ref, spec);
    return error ?: FSCreateResourceFork(ref, length, fork, 0);
}

EXPORT ResFileRefNum FSOpenResFile(const FSRef *ref, SInt8 access) {
    HFSUniStr255 fork;
    FSGetResourceForkName(&fork);
    ResFileRefNum fd;
    return FSOpenResourceFile(ref, fork.length, fork.unicode, access, &fd) ? -1 : fd;
}

EXPORT void CloseResFile(ResFileRefNum fd) {
    SwiptermResourceMap *map = file_map(fd);
    if (!map) {
        last_error = resFNotFound;
        return;
    }
    last_error = [map save];
    OSErr error = FSCloseFork(map.fd);
    if (!last_error) {
        last_error = error;
    }
    @synchronized(maps()) {
        [maps() removeObjectForKey:@(fd)];
    }
    if (current == fd) {
        current = -1;
    }
}

static NSOrderedSet *types(void) {
    NSMutableOrderedSet *result = [NSMutableOrderedSet orderedSet];
    for (SwiptermResource *item in file_map(current).entries) {
        [result addObject:@(item.type)];
    }
    return result;
}

EXPORT ResourceCount Count1Types(void) {
    return (ResourceCount)types().count;
}

EXPORT void Get1IndType(ResType *type, ResourceIndex index) {
    NSOrderedSet *all = types();
    last_error = index <= 0 || (NSUInteger)index > all.count ? resNotFound : noErr;
    if (!last_error) {
        *type = [all[index - 1] unsignedIntValue];
    }
}

EXPORT ResourceCount Count1Resources(ResType type) {
    ResourceCount count = 0;
    for (SwiptermResource *item in file_map(current).entries) {
        if (item.type == type) {
            count++;
        }
    }
    return count;
}

EXPORT Handle Get1IndResource(ResType type, ResourceIndex index) {
    for (SwiptermResource *item in file_map(current).entries) {
        if (item.type == type && !--index) {
            return load(item);
        }
    }
    return load(nil);
}

EXPORT Handle Get1Resource(ResType type, ResID number) {
    for (SwiptermResource *item in file_map(current).entries) {
        if (item.type == type && item.number == number) {
            return load(item);
        }
    }
    return load(nil);
}

static NSData *pascal_name(ConstStr255Param name) {
    return name ? [NSData dataWithBytes:name length:name[0] + 1] : nil;
}

EXPORT Handle Get1NamedResource(ResType type, ConstStr255Param name) {
    NSData *key = pascal_name(name);
    for (SwiptermResource *item in file_map(current).entries) {
        if (item.type == type && [item.name isEqual:key]) {
            return load(item);
        }
    }
    return load(nil);
}

EXPORT void DetachResource(Handle handle) {
    resource_for(handle, nullptr).handle = nullptr;
}

EXPORT void ReleaseResource(Handle handle) {
    SwiptermResource *item = resource_for(handle, nullptr);
    if (item) {
        item.handle = nullptr;
        DisposeHandle(handle);
    }
}

EXPORT ResAttributes GetResAttrs(Handle handle) {
    return resource_for(handle, nullptr).attributes;
}

EXPORT void SetResAttrs(Handle handle, ResAttributes attrs) {
    SwiptermResourceMap *map = nil;
    resource_for(handle, &map).attributes = attrs;
    map.dirty = YES;
}

EXPORT void GetResInfo(Handle handle, ResID *idOut, ResType *type, Str255 name) {
    SwiptermResource *item = resource_for(handle, nullptr);
    if (idOut) {
        *idOut = item.number;
    }
    if (type) {
        *type = item.type;
    }
    if (name) {
        name[0] = 0;
        [item.name getBytes:name length:item.name.length];
    }
}

EXPORT void SetResInfo(Handle handle, ResID number, ConstStr255Param name) {
    SwiptermResourceMap *map = nil;
    SwiptermResource *item = resource_for(handle, &map);
    item.number = number;
    if (name) {
        item.name = pascal_name(name);
    }
    map.dirty = YES;
}

static NSData *disk_data(Handle handle, ResType type, ResID number) {
    NSMutableData *data = [NSMutableData dataWithBytes:*handle length:GetHandleSize(handle)];
    CoreEndianFlipData(kCoreEndianResourceManagerDomain, type, number, data.mutableBytes, data.length, true);
    return data;
}

EXPORT void AddResource(Handle handle, ResType type, ResID number, ConstStr255Param name) {
    SwiptermResourceMap *map = file_map(current);
    if (!map || !handle) {
        last_error = addResFailed;
        return;
    }
    for (SwiptermResource *old in map.entries) {
        if (old.type == type && old.number == number) {
            last_error = addResFailed;
            return;
        }
    }
    SwiptermResource *item = [SwiptermResource new];
    item.number = number;
    item.type = type;
    item.handle = handle;
    item.data = disk_data(handle, item.type, item.number);
    item.name = pascal_name(name);
    [map.entries addObject:item];
    map.dirty = YES;
    last_error = noErr;
}

EXPORT void RemoveResource(Handle handle) {
    SwiptermResourceMap *map = nil;
    SwiptermResource *item = resource_for(handle, &map);
    if (!item) {
        return;
    }
    item.handle = nullptr;
    [map.entries removeObject:item];
    map.dirty = YES;
}

EXPORT void WriteResource(Handle handle) {
    SwiptermResourceMap *map = nil;
    SwiptermResource *item = resource_for(handle, &map);
    if (!item) {
        return;
    }
    item.data = disk_data(handle, item.type, item.number);
    map.dirty = YES;
    last_error = [map save];
}

// The mapped-resource entry points return borrowed bytes, unlike the
// Resource Manager's movable Handles.
EXPORT OSErr RMNewMappedRefFromMappedFork(const void *bytes, size_t length, void **out) {
    if (!bytes || !out) {
        return paramErr;
    }
    SwiptermResourceMap *map = [SwiptermResourceMap new];
    if (![map read:[NSData dataWithBytes:bytes length:length]]) {
        return mapReadErr;
    }
    *out = (__bridge_retained void *)map;
    return noErr;
}

EXPORT void RMDisposeMappedFileRef(void *ref) {
    (void)CFBridgingRelease(ref);
}

EXPORT size_t RMGetResourceCount(void *ref, ResType type) {
    size_t count = 0;
    for (SwiptermResource *item in ((__bridge SwiptermResourceMap *)ref).entries) {
        if (item.type == type) {
            count++;
        }
    }
    return count;
}

EXPORT const void *RMGetResource(void *ref, ResType type, ResID number, size_t *size, ResAttributes *attrs) {
    for (SwiptermResource *item in ((__bridge SwiptermResourceMap *)ref).entries) {
        if (item.type == type && item.number == number) {
            if (size) {
                *size = item.data.length;
            }
            if (attrs) {
                *attrs = item.attributes;
            }
            return item.data.bytes;
        }
    }
    return nullptr;
}

EXPORT const void *RMGetIndexedResource(void *ref, ResType type, size_t index, size_t *size, ResID *number,
                                        ResAttributes *attrs) {
    for (SwiptermResource *item in ((__bridge SwiptermResourceMap *)ref).entries) {
        if (item.type == type && !--index) {
            if (number) {
                *number = item.number;
            }
            return RMGetResource(ref, type, item.number, size, attrs);
        }
    }
    return nullptr;
}

EXPORT OSErr RMFSOpenResourceFile(const FSRef *ref, UniCharCount length, const UniChar *name, SInt8 access,
                                  void **out) {
    ResFileRefNum fd;
    ResFileRefNum saved = current;
    OSErr result = FSOpenResourceFile(ref, length, name, access, &fd);
    current = saved;
    if (!result) {
        *out = (__bridge_retained void *)file_map(fd);
    }
    return result;
}

EXPORT OSErr RMCloseResourceFileByFileRef(void *ref) {
    SwiptermResourceMap *map = CFBridgingRelease(ref);
    if (!map) {
        return resFNotFound;
    }
    CloseResFile(map.reference);
    return last_error;
}

EXPORT OSErr RMGetResourceByFileRef(void *ref, ResType type, ResID number, Handle *out) {
    for (SwiptermResource *item in ((__bridge SwiptermResourceMap *)ref).entries) {
        if (item.type == type && item.number == number) {
            *out = load(item);
            return last_error;
        }
    }
    return resNotFound;
}

EXPORT OSErr RMAddResourceByFileRef(void *ref, Handle handle, ResType type, ResID number, ConstStr255Param name) {
    ResFileRefNum saved = current;
    current = ((__bridge SwiptermResourceMap *)ref).reference;
    AddResource(handle, type, number, name);
    current = saved;
    return last_error;
}

EXPORT OSErr RMRemoveResourceByFileRef(void *ref, Handle handle) {
    if (HomeResFile(handle) != ((__bridge SwiptermResourceMap *)ref).reference) {
        return resNotFound;
    }
    RemoveResource(handle);
    return last_error;
}
