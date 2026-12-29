#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <sys/xattr.h>

#import "metadata.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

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
KEY(CFBundleIdentifier);
KEY(ContentType);
KEY(DisplayName);
KEY(FSName);
KEY(Version);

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

static NSString *content_type(NSString *path, BOOL directory) {
    static NSCache *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        types = [NSCache new];
        // Xcode declares these itself.
        [types setObject:@"com.apple.xcode.dsym" forKey:@"dsym/"];
        [types setObject:@"com.apple.xcode.archive" forKey:@"xcarchive/"];
    });
    NSString *extension = path.pathExtension.lowercaseString;
    if (extension.length == 0) {
        return directory ? @"public.folder" : @"public.data";
    }
    NSString *key = directory ? [extension stringByAppendingString:@"/"] : extension;
    NSString *type = [types objectForKey:key];
    if (type == nil) {
        type = CFBridgingRelease(UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension,
                                                                       (__bridge CFStringRef)extension,
                                                                       directory ? kUTTypeDirectory : kUTTypeData));
        [types setObject:type ?: @"public.data" forKey:key];
    }
    return type;
}

BOOL metadata_is_package(NSString *path) {
    static NSCache<NSString *, NSNumber *> *packages;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ packages = [NSCache new]; });
    NSString *type = content_type(path, YES);
    NSNumber *package = [packages objectForKey:type];
    if (package == nil) {
        package = @([type hasPrefix:@"com.apple.xcode."] ||
                    UTTypeConformsTo((__bridge CFStringRef)type, kUTTypeBundle) ||
                    UTTypeConformsTo((__bridge CFStringRef)type, kUTTypePackage));
        [packages setObject:package forKey:type];
    }
    return package.boolValue;
}

static void collect_types(NSString *type, NSMutableOrderedSet *types) {
    if ([types containsObject:type]) {
        return;
    }
    [types addObject:type];
    NSDictionary *declaration = CFBridgingRelease(UTTypeCopyDeclaration((__bridge CFStringRef)type));
    id parents = declaration[(__bridge NSString *)kUTTypeConformsToKey];
    if ([type hasPrefix:@"com.apple.xcode."]) {
        parents = @"com.apple.package";
    }
    for (NSString *parent in [parents isKindOfClass:NSString.class] ? @[ parents ] : parents) {
        collect_types(parent, types);
    }
}

static NSDate *date_of(struct timespec time) {
    return [NSDate dateWithTimeIntervalSince1970:time.tv_sec + time.tv_nsec / 1e9];
}

NSMutableDictionary *metadata_item(NSString *path) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) {
        return nil;
    }
    return [@{
        @"kMDItemPath" : path,
        @"kMDItemFSName" : path.lastPathComponent,
        @"kMDItemContentType" : content_type(path, S_ISDIR(info.st_mode)),
        // Spotlight gives the number of entries for directories.
        @"kMDItemFSSize" : S_ISDIR(info.st_mode) ? @(MAX(info.st_nlink, 2) - 2) : @(info.st_size),
        @"kMDItemFSCreationDate" : date_of(info.st_birthtimespec),
        @"kMDItemFSContentChangeDate" : date_of(info.st_mtimespec),
    } mutableCopy];
}

static void read_file(NSMutableDictionary *item, NSString *path) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) {
        return;
    }
    // FileInfo and FolderInfo of the Finder, which have the flags at the same offset.
    struct {
        uint32_t type, creator;
        uint16_t flags;
        uint8_t reserved[22];
    } finder = {};
    getxattr(path.fileSystemRepresentation, XATTR_FINDERINFO_NAME, &finder, sizeof(finder), 0, XATTR_NOFOLLOW);
    BOOL file = !S_ISDIR(info.st_mode);
    uint16_t flags = CFSwapInt16BigToHost(finder.flags);
    BOOL invisible = (flags & kIsInvisible) || (info.st_flags & UF_HIDDEN) || [path.lastPathComponent hasPrefix:@"."];
    [item addEntriesFromDictionary:@{
        @"kMDItemFSOwnerUserID" : @(info.st_uid),
        @"kMDItemFSOwnerGroupID" : @(info.st_gid),
        @"kMDItemFSNodeCount" : item[@"kMDItemFSSize"],
        @"kMDItemFSInvisible" : @(invisible),
        @"kMDItemFSTypeCode" : @(file ? CFSwapInt32BigToHost(finder.type) : 0),
        @"kMDItemFSCreatorCode" : @(file ? CFSwapInt32BigToHost(finder.creator) : 0),
        @"kMDItemFSFinderFlags" : @(flags),
        @"kMDItemFSHasCustomIcon" : @((flags & kHasCustomIcon) != 0),
        @"kMDItemFSIsExtensionHidden" : @((flags & 0x10) != 0),
        @"kMDItemFSIsStationery" : @((flags & kIsStationery) != 0),
        @"kMDItemFSLabel" : @((flags & kColor) >> 1),
    }];
}

// Gives what the Spotlight importer of Xcode stores: a path relative to the item for every UUID.
static void read_symbols(NSMutableDictionary *item, NSString *path) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSArray *bundles = nil;
    if ([item[@"kMDItemContentType"] isEqual:@"com.apple.xcode.archive"]) {
        NSString *directory = [path stringByAppendingPathComponent:@"dSYMs"];
        bundles = [@"dSYMs" stringsByAppendingPaths:[files contentsOfDirectoryAtPath:directory error:nil] ?: @[]];
    } else if ([item[@"kMDItemContentType"] isEqual:@"com.apple.xcode.dsym"]) {
        bundles = @[ @"" ];
    }
    NSMutableArray *ids = [NSMutableArray array], *paths = [NSMutableArray array];
    for (NSString *bundle in bundles) {
        NSString *directory = [bundle stringByAppendingPathComponent:@"Contents/Resources/DWARF"];
        for (NSString *name in [files contentsOfDirectoryAtPath:[path stringByAppendingPathComponent:directory]
                                                          error:nil]) {
            NSString *file = [directory stringByAppendingPathComponent:name];
            NSData *data = [NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:file]
                                                  options:NSDataReadingMappedAlways
                                                    error:nil];
            collect_ids(data.bytes, data.length, ids, paths, file, YES);
        }
    }
    if (ids.count != 0) {
        item[@"com_apple_xcode_dsym_uuids"] = ids;
        item[@"com_apple_xcode_dsym_paths"] = paths;
    }
}

static void read_bundle(NSMutableDictionary *item, NSString *path) {
    if (path.pathExtension.length == 0) {
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    NSDictionary *info = CFBridgingRelease(CFBundleCopyInfoDictionaryInDirectory((__bridge CFURLRef)url));
    item[@"kMDItemCFBundleIdentifier"] = info[@"CFBundleIdentifier"];
    item[@"kMDItemVersion"] = info[@"CFBundleShortVersionString"];
}

id metadata_attribute(NSMutableDictionary *item, NSString *key) {
    if (item == nil || key == nil) {
        return nil;
    }
    @synchronized(item) {
        if (item[key] != nil) {
            return item[key];
        }
        NSString *path = item[@"kMDItemPath"];
        if ([key hasPrefix:@"com_apple_xcode_dsym_"]) {
            read_symbols(item, path);
        } else if ([key isEqual:@"kMDItemCFBundleIdentifier"] || [key isEqual:@"kMDItemVersion"]) {
            read_bundle(item, path);
        } else if ([key isEqual:@"kMDItemDisplayName"]) {
            item[key] = [NSFileManager.defaultManager displayNameAtPath:path];
        } else if ([key hasPrefix:@"kMDItemFS"]) {
            read_file(item, path);
        } else if ([key isEqual:@"kMDItemLogicalSize"]) {
            item[key] = item[@"kMDItemFSSize"];
        } else if ([key isEqual:@"kMDItemContentTypeTree"]) {
            NSMutableOrderedSet *types = [NSMutableOrderedSet orderedSet];
            collect_types(item[@"kMDItemContentType"], types);
            item[key] = types.array;
        } else if ([key isEqual:@"kMDItemKind"]) {
            item[key] = CFBridgingRelease(UTTypeCopyDescription((__bridge CFStringRef)item[@"kMDItemContentType"]));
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
    char resolved[PATH_MAX];
    if (realpath(((__bridge NSString *)path).fileSystemRepresentation, resolved) == nullptr) {
        return nullptr;
    }
    return (__bridge_retained MDItemRef)metadata_item(@(resolved));
}

SWIPTERM_EXPORT MDItemRef MDItemCreateWithURL(CFAllocatorRef allocator, CFURLRef url) {
    return MDItemCreate(allocator, (__bridge CFStringRef)((__bridge NSURL *)url).path);
}

SWIPTERM_EXPORT CFTypeRef MDItemCopyAttribute(MDItemRef item, CFStringRef name) {
    id value = metadata_attribute((__bridge NSMutableDictionary *)item, (__bridge NSString *)name);
    return (__bridge_retained CFTypeRef)value;
}

SWIPTERM_EXPORT CFArrayRef MDItemCopyAttributeNames(MDItemRef ref) {
    NSMutableDictionary *item = (__bridge NSMutableDictionary *)ref;
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *name in @[
             @"kMDItemFSName", @"kMDItemFSSize", @"kMDItemFSCreationDate", @"kMDItemFSContentChangeDate",
             @"kMDItemFSOwnerUserID", @"kMDItemFSOwnerGroupID", @"kMDItemFSNodeCount", @"kMDItemFSInvisible",
             @"kMDItemFSTypeCode", @"kMDItemFSCreatorCode", @"kMDItemFSFinderFlags", @"kMDItemFSHasCustomIcon",
             @"kMDItemFSIsExtensionHidden", @"kMDItemFSIsStationery", @"kMDItemFSLabel", @"kMDItemDisplayName",
             @"kMDItemKind", @"kMDItemContentType", @"kMDItemContentTypeTree", @"kMDItemCFBundleIdentifier",
             @"kMDItemVersion", @"com_apple_xcode_dsym_uuids", @"com_apple_xcode_dsym_paths"
         ]) {
        if (metadata_attribute(item, name) != nil) {
            [names addObject:name];
        }
    }
    NSString *path = item[@"kMDItemPath"], *prefix = @"com.apple.metadata:kMDItem";
    ssize_t size = listxattr(path.fileSystemRepresentation, nullptr, 0, 0);
    NSMutableData *list = [NSMutableData dataWithLength:MAX(size, 0)];
    size = listxattr(path.fileSystemRepresentation, list.mutableBytes, list.length, 0);
    for (ssize_t offset = 0; offset < size;) {
        NSString *name = @((const char *)list.bytes + offset);
        offset += strlen((const char *)list.bytes + offset) + 1;
        if ([name hasPrefix:prefix]) {
            [names addObject:[name substringFromIndex:strlen("com.apple.metadata:")]];
        }
    }
    return (__bridge_retained CFArrayRef)names;
}

SWIPTERM_EXPORT CFDictionaryRef MDItemCopyAttributes(MDItemRef item, CFArrayRef names) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *key in (__bridge NSArray *)names) {
        result[key] = metadata_attribute((__bridge NSMutableDictionary *)item, key);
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
