#import <Foundation/Foundation.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <sys/xattr.h>
#include "swipterm.h"

#define KEY(name) SWIPTERM_EXPORT const CFStringRef kMDItem##name = CFSTR("kMDItem" #name)
KEY(AudioChannelCount);
KEY(Authors);
KEY(Codecs);
KEY(ColorSpace);
KEY(Description);
KEY(DurationSeconds);
KEY(HasAlphaChannel);
KEY(Keywords);
KEY(LastUsedDate);
KEY(NumberOfPages);
KEY(PageHeight);
KEY(PageWidth);
KEY(Path);
KEY(PixelHeight);
KEY(PixelWidth);
KEY(ResolutionHeightDPI);
KEY(ResolutionWidthDPI);
KEY(Subject);
KEY(Title);
#define QUERY_KEY(name) SWIPTERM_EXPORT const CFStringRef kMDQuery##name = CFSTR("kMDQuery" #name)
QUERY_KEY(DidFinishNotification);
QUERY_KEY(DidUpdateNotification);
QUERY_KEY(UpdateAddedItems);
QUERY_KEY(UpdateChangedItems);
QUERY_KEY(UpdateRemovedItems);

static void collect_ids(const uint8_t *bytes, size_t length, NSMutableArray *uuids, NSMutableArray *paths,
                        NSString *path, BOOL fat) {
    if (length < sizeof(struct mach_header_64)) {
        return;
    }
    struct mach_header_64 header;
    memcpy(&header, bytes, sizeof(header));
    if (fat && header.magic == FAT_CIGAM) {
        uint32_t count = CFSwapInt32BigToHost(header.cputype);
        if (count > (length - sizeof(struct fat_header)) / sizeof(struct fat_arch)) {
            return;
        }
        for (uint32_t i = 0; i < count; i++) {
            struct fat_arch slice;
            memcpy(&slice, bytes + sizeof(struct fat_header) + i * sizeof(slice), sizeof(slice));
            uint32_t offset = CFSwapInt32BigToHost(slice.offset);
            uint32_t size = CFSwapInt32BigToHost(slice.size);
            if (offset <= length && size <= length - offset) {
                collect_ids(bytes + offset, size, uuids, paths, path, NO);
            }
        }
        return;
    }
    if (header.magic != MH_MAGIC_64 && header.magic != MH_MAGIC) {
        return;
    }
    size_t offset = header.magic == MH_MAGIC_64 ? sizeof(header) : sizeof(struct mach_header);
    for (uint32_t i = 0; i < header.ncmds && length - offset >= sizeof(struct load_command); i++) {
        struct load_command command;
        memcpy(&command, bytes + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize > length - offset) {
            break;
        }
        if (command.cmd == LC_UUID && command.cmdsize >= sizeof(struct uuid_command)) {
            NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:bytes + offset + sizeof(command)];
            [uuids addObject:uuid.UUIDString];
            [paths addObject:path];
            break;
        }
        offset += command.cmdsize;
    }
}

static NSString *content_type(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return @{
        @"dsym" : @"com.apple.xcode.dsym",
        @"xcarchive" : @"com.apple.xcode.archive",
        @"app" : @"com.apple.application-bundle",
        @"plist" : @"com.apple.property-list",
        @"txt" : @"public.plain-text",
        @"pdf" : @"com.adobe.pdf",
        @"png" : @"public.png",
        @"jpg" : @"public.jpeg",
        @"jpeg" : @"public.jpeg"
    }[ext]
               ?: @"public.data";
}

static NSMutableDictionary *metadata(NSString *path) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (!attrs) {
        return nil;
    }
    NSMutableDictionary *result = [@{
        @"kMDItemPath" : path,
        @"kMDItemFSName" : path.lastPathComponent,
        @"kMDItemDisplayName" : path.lastPathComponent,
        @"kMDItemContentType" : content_type(path)
    } mutableCopy];
    result[@"kMDItemFSSize"] = attrs[NSFileSize];
    result[@"kMDItemFSCreationDate"] = attrs[NSFileCreationDate];
    result[@"kMDItemFSContentChangeDate"] = attrs[NSFileModificationDate];
    return result;
}

static id attribute(NSMutableDictionary *item, NSString *key) {
    if (!item || !key) {
        return nil;
    }
    @synchronized(item) {
        if (item[key]) {
            return item[key];
        }
        NSString *path = item[@"kMDItemPath"];
        if ([key isEqual:@"com_apple_xcode_dsym_uuids"] || [key isEqual:@"com_apple_xcode_dsym_paths"]) {
            NSString *directory = [path.pathExtension.lowercaseString isEqual:@"xcarchive"]
                                      ? [path stringByAppendingPathComponent:@"dSYMs"]
                                      : [path stringByAppendingPathComponent:@"Contents/Resources/DWARF"];
            NSMutableArray *ids = [NSMutableArray array], *paths = [NSMutableArray array];
            for (NSString *name in [NSFileManager.defaultManager enumeratorAtPath:directory]) {
                if ([name containsString:@"/"] && ![name containsString:@"/DWARF/"]) {
                    continue;
                }
                NSString *file = [directory stringByAppendingPathComponent:name];
                NSData *data = [NSData dataWithContentsOfFile:file options:NSDataReadingMappedAlways error:nil];
                collect_ids(data.bytes, data.length, ids, paths, file, YES);
            }
            item[@"com_apple_xcode_dsym_uuids"] = ids;
            item[@"com_apple_xcode_dsym_paths"] = paths;
        } else {
            NSString *name = [@"com.apple.metadata:" stringByAppendingString:key];
            ssize_t size = getxattr(path.fileSystemRepresentation, name.UTF8String, nullptr, 0, 0, 0);
            if (size > 0 && size <= 16 << 20) {
                NSMutableData *data = [NSMutableData dataWithLength:size];
                if (getxattr(path.fileSystemRepresentation, name.UTF8String, data.mutableBytes, size, 0, 0) == size) {
                    item[key] = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
                }
            }
        }
        return item[key];
    }
}

SWIPTERM_EXPORT MDItemRef MDItemCreate(CFAllocatorRef allocator, CFStringRef path) {
    (void)allocator;
    return (__bridge_retained MDItemRef)metadata((__bridge NSString *)path);
}

SWIPTERM_EXPORT MDItemRef MDItemCreateWithURL(CFAllocatorRef allocator, CFURLRef url) {
    return MDItemCreate(allocator, (__bridge CFStringRef)((__bridge NSURL *)url).path);
}

SWIPTERM_EXPORT CFTypeRef MDItemCopyAttribute(MDItemRef item, CFStringRef name) {
    return (__bridge_retained CFTypeRef)attribute((__bridge NSMutableDictionary *)item, (__bridge NSString *)name);
}

SWIPTERM_EXPORT CFDictionaryRef MDItemCopyAttributes(MDItemRef item, CFArrayRef names) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *key in (__bridge NSArray *)names) {
        result[key] = attribute((__bridge NSMutableDictionary *)item, key);
    }
    return (__bridge_retained CFDictionaryRef)result;
}

SWIPTERM_EXPORT CFArrayRef MDItemCopyAttributesBulk(CFArrayRef items, CFArrayRef names) {
    NSMutableArray *result = [NSMutableArray array];
    for (id item in (__bridge NSArray *)items) {
        [result addObject:CFBridgingRelease(MDItemCopyAttributes((__bridge MDItemRef)item, names))];
    }
    return (__bridge_retained CFArrayRef)result;
}

SWIPTERM_EXPORT Boolean MDItemSetAttributes(CFTypeRef ref, CFDictionaryRef changes) {
    NSMutableDictionary *item = (__bridge NSMutableDictionary *)ref;
    NSString *path = item[@"kMDItemPath"];
    if (!path) {
        return false;
    }
    NSDictionary *values = (__bridge NSDictionary *)changes;
    for (NSString *key in values) {
        NSString *name = [@"com.apple.metadata:" stringByAppendingString:key];
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:values[key]
                                                                  format:NSPropertyListBinaryFormat_v1_0
                                                                 options:0
                                                                   error:nil];
        if (!data || setxattr(path.fileSystemRepresentation, name.UTF8String, data.bytes, data.length, 0, 0)) {
            return false;
        }
        @synchronized(item) {
            item[key] = values[key];
        }
    }
    return true;
}

@interface SwiptermMetadataQuery : NSObject
@property(copy) NSString *expression;
@property(copy) NSArray *scope;
@property(copy) NSArray *results;
@property BOOL stopped;
@property BOOL paused;
@property(strong) dispatch_source_t timer;
@end

@implementation SwiptermMetadataQuery

- (BOOL)matches:(NSString *)path {
    for (NSString *clause in [_expression componentsSeparatedByString:@"||"]) {
        BOOL matches = YES;
        for (NSString *term in [clause componentsSeparatedByString:@"&&"]) {
            NSCharacterSet *trim = [NSCharacterSet characterSetWithCharactersInString:@"() \"'\t\r\n"];
            NSArray *pair = [term componentsSeparatedByString:@"=="];
            if (pair.count != 2) {
                matches = [[term stringByTrimmingCharactersInSet:trim] isEqual:@"*"];
                break;
            }
            NSString *key = [pair[0] stringByTrimmingCharactersInSet:trim];
            NSString *pattern = [pair[1] stringByTrimmingCharactersInSet:trim];
            id actual = [key isEqual:@"kMDItemContentType"] ? content_type(path)
                        : [key isEqual:@"kMDItemPath"]      ? path
                        : [key isEqual:@"kMDItemFSName"]    ? path.lastPathComponent
                                                            : attribute(metadata(path), key);
            if (![actual isKindOfClass:NSArray.class]) {
                actual = actual ? @[ actual ] : @[];
            }
            NSPredicate *test = [NSPredicate predicateWithFormat:@"SELF LIKE[c] %@", pattern];
            if (![actual filteredArrayUsingPredicate:test].count) {
                matches = NO;
                break;
            }
        }
        if (matches) {
            return YES;
        }
    }
    return NO;
}

- (void)gather:(BOOL)initial {
    if (self.stopped || (!initial && self.paused)) {
        return;
    }
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    for (id location in self.scope) {
        NSString *base = [location isKindOfClass:NSURL.class] ? [location path] : location;
        NSDirectoryEnumerator *files = [NSFileManager.defaultManager enumeratorAtPath:base];
        for (NSString *name in files) {
            @autoreleasepool {
                if (self.stopped) {
                    return;
                }
                NSString *path = [base stringByAppendingPathComponent:name];
                if ([self matches:path]) {
                    found[path] = metadata(path);
                }
                if ([name.pathExtension.lowercaseString isEqual:@"dsym"]) {
                    [files skipDescendants];
                }
            }
        }
    }
    if (self.stopped) {
        return;
    }
    NSMutableArray *added = [NSMutableArray array], *removed = [NSMutableArray array],
                   *changed = [NSMutableArray array];
    NSMutableSet *newPaths = [NSMutableSet setWithArray:found.allKeys];
    for (NSDictionary *old in self.results) {
        NSString *path = old[@"kMDItemPath"];
        [newPaths removeObject:path];
        if (!found[path]) {
            [removed addObject:old];
        } else if (![old[@"kMDItemFSContentChangeDate"] isEqual:found[path][@"kMDItemFSContentChangeDate"]]) {
            [changed addObject:found[path]];
        }
    }
    for (NSString *path in newPaths) {
        [added addObject:found[path]];
    }
    if (!initial && !added.count && !removed.count && !changed.count) {
        return;
    }
    self.results = [found objectsForKeys:[found.allKeys sortedArrayUsingSelector:@selector(compare:)]
                          notFoundMarker:NSNull.null];
    NSDictionary *changes = @{
        @"kMDQueryUpdateAddedItems" : added,
        @"kMDQueryUpdateRemovedItems" : removed,
        @"kMDQueryUpdateChangedItems" : changed
    };
    [NSNotificationCenter.defaultCenter
        postNotificationName:initial ? @"kMDQueryDidFinishNotification" : @"kMDQueryDidUpdateNotification"
                      object:self
                    userInfo:changes];
}

- (void)dealloc {
    if (_timer) {
        dispatch_source_cancel(_timer);
    }
}

@end

SWIPTERM_EXPORT MDQueryRef MDQueryCreate(CFAllocatorRef allocator, CFStringRef expression, CFArrayRef values,
                                         CFArrayRef sorting) {
    (void)allocator;
    (void)values;
    (void)sorting;
    if (!expression) {
        return nullptr;
    }
    SwiptermMetadataQuery *query = [SwiptermMetadataQuery new];
    query.expression = (__bridge NSString *)expression;
    query.scope = @[ NSHomeDirectory(), @"/Applications", @"/Library/Developer" ];
    return (__bridge_retained MDQueryRef)query;
}

SWIPTERM_EXPORT void MDQuerySetSearchScope(MDQueryRef ref, CFArrayRef scope, OptionBits options) {
    (void)options;
    ((__bridge SwiptermMetadataQuery *)ref).scope = (__bridge NSArray *)scope;
}

SWIPTERM_EXPORT Boolean MDQueryExecute(MDQueryRef ref, CFOptionFlags options) {
    SwiptermMetadataQuery *query = (__bridge SwiptermMetadataQuery *)ref;
    if (!query) {
        return false;
    }
    query.stopped = NO;
    dispatch_queue_t queue = dispatch_queue_create("com.apple.metadata.query", DISPATCH_QUEUE_SERIAL);
    if (options & 1) {
        [query gather:YES];
    } else {
        dispatch_async(queue, ^{ [query gather:YES]; });
    }
    if (options & 4) {
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        __weak SwiptermMetadataQuery *weak = query;
        dispatch_source_set_event_handler(timer, ^{ [weak gather:NO]; });
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), 10 * NSEC_PER_SEC,
                                  NSEC_PER_SEC);
        query.timer = timer;
        dispatch_resume(timer);
    }
    return true;
}

SWIPTERM_EXPORT void MDQueryStop(MDQueryRef ref) {
    SwiptermMetadataQuery *query = (__bridge SwiptermMetadataQuery *)ref;
    query.stopped = YES;
    if (query.timer) {
        dispatch_source_cancel(query.timer);
    }
    query.timer = nil;
}

SWIPTERM_EXPORT void MDQueryEnableUpdates(MDQueryRef ref) {
    ((__bridge SwiptermMetadataQuery *)ref).paused = NO;
}

SWIPTERM_EXPORT void MDQueryDisableUpdates(MDQueryRef ref) {
    ((__bridge SwiptermMetadataQuery *)ref).paused = YES;
}

SWIPTERM_EXPORT CFIndex MDQueryGetResultCount(MDQueryRef ref) {
    return ((__bridge SwiptermMetadataQuery *)ref).results.count;
}

SWIPTERM_EXPORT const void *MDQueryGetResultAtIndex(MDQueryRef ref, CFIndex index) {
    NSArray *results = ((__bridge SwiptermMetadataQuery *)ref).results;
    return (NSUInteger)index < results.count ? (__bridge const void *)results[index] : nullptr;
}

SWIPTERM_EXPORT void *MDQueryGetAttributeValueOfResultAtIndex(MDQueryRef ref, CFStringRef key, CFIndex index) {
    return (__bridge void *)attribute((__bridge NSMutableDictionary *)MDQueryGetResultAtIndex(ref, index),
                                      (__bridge NSString *)key);
}
