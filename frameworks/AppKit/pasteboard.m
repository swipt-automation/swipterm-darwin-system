#import "AppKit/pasteboard.h"
#include <CoreServices/CoreServices.h>
#include <fcntl.h>

SWIPTERM_EXPORT NSString *const NSPasteboardTypeString = @"public.utf8-plain-text";
SWIPTERM_EXPORT NSString *const NSPasteboardTypeHTML = @"public.html";
SWIPTERM_EXPORT NSString *const NSPasteboardTypeTIFF = @"public.tiff";
SWIPTERM_EXPORT NSString *const NSPasteboardTypePNG = @"public.png";
SWIPTERM_EXPORT NSString *const NSPasteboardTypeURL = @"public.url";
SWIPTERM_EXPORT NSString *const NSPasteboardTypeFileURL = @"public.file-url";
SWIPTERM_EXPORT NSString *const NSPasteboardURLReadingFileURLsOnlyKey = @"NSPasteboardURLReadingFileURLsOnlyKey";
SWIPTERM_EXPORT NSString *const NSPasteboardNameGeneral = @"Apple CFPasteboard general";

static NSData *pasteboard_command(NSArray<NSString *> *arguments, NSData *input) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/local/libexec/swipterm-pasteboard"];
    task.arguments = arguments;
    NSPipe *request = input ? [NSPipe pipe] : nil;
    NSPipe *response = [NSPipe pipe];
    task.standardInput = request ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = response;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:nil]) {
        return nil;
    }
    BOOL sent = YES;
    if (input) {
        NSFileHandle *writer = request.fileHandleForWriting;
        fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1);
        sent = [writer writeData:input error:nil];
        [writer closeAndReturnError:nil];
    }
    NSData *result = [response.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
    [task waitUntilExit];
    return sent && task.terminationStatus == 0 ? result : nil;
}

static NSInteger count_result(NSData *data) {
    if (!data.length) {
        return -1;
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].integerValue;
}

// Names of the types from before uniform type identifiers, which the pasteboard also answers to.
static NSString *current_type(NSString *type) {
    static NSDictionary *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        types = @{
            @"NSStringPboardType" : NSPasteboardTypeString,
            @"Apple HTML pasteboard type" : NSPasteboardTypeHTML,
            @"Apple PNG pasteboard type" : NSPasteboardTypePNG,
            @"Apple URL pasteboard type" : NSPasteboardTypeURL,
            @"Apple PDF pasteboard type" : @"com.adobe.pdf",
            @"NeXT Rich Text Format v1.0 pasteboard type" : @"public.rtf",
            @"NeXT RTFD pasteboard type" : @"com.apple.flat-rtfd",
            @"NeXT TIFF v4.0 pasteboard type" : NSPasteboardTypeTIFF,
            @"NeXT tabular text pasteboard type" : @"public.utf8-tab-separated-values-text",
            @"NSSoundPboardType" : @"com.apple.cocoa.pasteboard.sound",
            @"NSColor pasteboard type" : @"com.apple.cocoa.pasteboard.color",
            @"NSFont pasteboard type" : @"com.apple.cocoa.pasteboard.character-formatting",
            @"NSRuler pasteboard type" : @"com.apple.cocoa.pasteboard.paragraph-formatting",
            @"NSFindPanelSearchOptionsPboardType" : @"com.apple.cocoa.pasteboard.find-panel-search-options",
        };
    });
    return types[type] ?: type;
}

static BOOL is_type_identifier(NSString *type) {
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invalid =
            [NSCharacterSet characterSetWithCharactersInString:
                                @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-."].invertedSet;
    });
    return [type containsString:@"."] && [type rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static NSString *string_from(NSData *data, NSString *type) {
    if (!data) {
        return nil;
    }
    NSStringEncoding encoding =
        [type isEqual:@"public.utf16-external-plain-text"] ? NSUTF16StringEncoding : NSUTF8StringEncoding;
    return [[NSString alloc] initWithData:data encoding:encoding];
}

static id property_list_from(NSData *data) {
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
}

static NSData *property_list_data(id list) {
    return list ? [NSPropertyListSerialization dataWithPropertyList:list
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                            options:0
                                                              error:NULL]
                : nil;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static BOOL conforms(NSString *type, NSArray<NSString *> *types) {
    for (NSString *parent in types) {
        if ([type isEqual:parent] || UTTypeConformsTo((__bridge CFStringRef)type, (__bridge CFStringRef)parent)) {
            return YES;
        }
    }
    return NO;
}

#pragma clang diagnostic pop

@interface NSPasteboard ()
- (BOOL)itemsDidChange;
- (NSInteger)generation;
@end

// MARK: - Items

@implementation NSPasteboardItem {
    NSMutableArray<NSString *> *_types;
    // NSString or NSData by type. A type without a value has a provider, or a value that the host still has.
    NSMutableDictionary<NSString *, id> *_values;
    NSMutableDictionary<NSString *, id> *_providers;
    __weak NSPasteboard *_pasteboard;
    NSInteger _generation;
    NSInteger _hostIndex;
    BOOL _providing;
}

- (instancetype)init {
    if ((self = [super init])) {
        _types = [NSMutableArray new];
        _values = [NSMutableDictionary new];
        _providers = [NSMutableDictionary new];
        _hostIndex = -1;
    }
    return self;
}

- (instancetype)initWithHostIndex:(NSInteger)index
                            types:(NSArray *)types
                       pasteboard:(NSPasteboard *)pasteboard
                       generation:(NSInteger)generation {
    if ((self = [self init])) {
        [_types addObjectsFromArray:types];
        _hostIndex = index;
        [self attachToPasteboard:pasteboard generation:generation];
    }
    return self;
}

- (NSPasteboard *)pasteboard {
    return _pasteboard;
}

- (void)attachToPasteboard:(NSPasteboard *)pasteboard generation:(NSInteger)generation {
    _pasteboard = pasteboard;
    _generation = generation;
}

- (void)attachToPasteboard:(NSPasteboard *)pasteboard {
    [self attachToPasteboard:pasteboard generation:pasteboard.generation];
}

- (void)detachFromPasteboard {
    _pasteboard = nil;
    _generation = 0;
}

// An item that was on a pasteboard is empty once the pasteboard has other contents.
- (BOOL)isValid {
    return !_generation || _pasteboard.generation == _generation;
}

- (NSArray<NSString *> *)types {
    return self.isValid ? _types.copy : @[];
}

- (NSString *)availableTypeFromArray:(NSArray<NSString *> *)types {
    NSArray *available = self.types;
    for (NSString *type in types) {
        if ([available containsObject:current_type(type)]) {
            return type;
        }
    }
    return nil;
}

- (BOOL)setValue:(id)value forPasteboardType:(NSString *)type validate:(BOOL)validate {
    if (!value || !self.isValid) {
        return NO;
    }
    if (validate && !is_type_identifier(type)) {
        NSLog(@"'%@' is not a valid UTI string.  Cannot set data for an invalid UTI.", type);
        return NO;
    }
    if (![_types containsObject:type]) {
        [_types addObject:type];
    }
    _providers[type] = nil;
    _values[type] = [value copy];
    return _providing || !_pasteboard || [_pasteboard itemsDidChange];
}

- (BOOL)setValue:(id)value forPasteboardType:(NSString *)type {
    return [self setValue:value forPasteboardType:type validate:YES];
}

- (BOOL)setString:(NSString *)string forType:(NSString *)type {
    return [self setValue:string forPasteboardType:type validate:YES];
}

- (BOOL)setData:(NSData *)data forType:(NSString *)type {
    return [self setValue:data forPasteboardType:type validate:YES];
}

- (BOOL)setPropertyList:(id)list forType:(NSString *)type {
    return [self setValue:property_list_data(list) forPasteboardType:type validate:YES];
}

- (BOOL)setDataProvider:(id)provider forTypes:(NSArray<NSString *> *)types {
    if (!provider || !self.isValid) {
        return NO;
    }
    BOOL set = NO;
    for (NSString *type in types) {
        if (!is_type_identifier(type)) {
            NSLog(@"'%@' is not a valid UTI string.  Cannot set data provider for an invalid UTI.", type);
            continue;
        }
        if (![_types containsObject:type]) {
            [_types addObject:type];
        }
        _values[type] = nil;
        _providers[type] = provider;
        set = YES;
    }
    return set && (_providing || !_pasteboard || [_pasteboard itemsDidChange]);
}

// Types without an owner stay empty until their values are set.
- (void)declareTypes:(NSArray<NSString *> *)types owner:(id)owner {
    for (NSString *type in types) {
        if (![_types containsObject:type]) {
            [_types addObject:type];
        }
        if (!_values[type]) {
            _providers[type] = owner;
        }
    }
}

- (void)provideType:(NSString *)type {
    id provider = _providers[type];
    if (!provider) {
        return;
    }
    NSPasteboard *pasteboard = _pasteboard;
    _providing = YES;
    @try {
        if ([provider respondsToSelector:@selector(pasteboard:item:provideDataForType:)]) {
            [provider pasteboard:pasteboard item:self provideDataForType:type];
        } else if ([provider respondsToSelector:@selector(pasteboard:provideDataForType:)]) {
            [provider pasteboard:pasteboard provideDataForType:type];
        }
    } @finally {
        _providing = NO;
    }
    _providers[type] = nil;
    if (![_providers.allValues containsObject:provider] &&
        [provider respondsToSelector:@selector(pasteboardFinishedWithDataProvider:)]) {
        [provider pasteboardFinishedWithDataProvider:pasteboard];
    }
}

- (id)valueForPasteboardType:(NSString *)type {
    if (!self.isValid || ![_types containsObject:type]) {
        return nil;
    }
    [self provideType:type];
    if (!_values[type] && _hostIndex >= 0) {
        _values[type] = pasteboard_command(@[ @"read", type, @(_hostIndex).stringValue ], nil);
    }
    return _values[type];
}

- (NSDictionary *)contents {
    for (NSString *type in _types) {
        [self provideType:type];
    }
    return _values.copy;
}

- (NSData *)dataForType:(NSString *)type {
    id value = [self valueForPasteboardType:current_type(type)];
    return [value isKindOfClass:NSString.class] ? [value dataUsingEncoding:NSUTF8StringEncoding] : value;
}

- (NSString *)stringForType:(NSString *)type {
    id value = [self valueForPasteboardType:current_type(type)];
    return [value isKindOfClass:NSString.class] ? value : string_from(value, type);
}

- (id)propertyListForType:(NSString *)type {
    id value = [self valueForPasteboardType:current_type(type)];
    return [value isKindOfClass:NSString.class] ? value : property_list_from(value);
}

- (NSArray<NSString *> *)writableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return self.types;
}

- (id)pasteboardPropertyListForType:(NSString *)type {
    return [self dataForType:type];
}

+ (NSArray<NSString *> *)readableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return pasteboard.types;
}

@end

// MARK: - Pasteboard

@implementation NSPasteboard {
    NSString *_name;
    BOOL _isGeneral;
    // What this process put on the pasteboard, or nil.
    NSMutableArray<NSPasteboardItem *> *_items;
    NSInteger _changeCount;
    // The count of the host after the last write of this process. Every write raises it, while the count of a
    // pasteboard only rises when its contents are replaced.
    NSInteger _hostCount;
    NSArray<NSPasteboardItem *> *_hostItems;
    NSInteger _hostItemsCount;
    BOOL _currentHostOnly;
}

+ (NSMutableDictionary<NSString *, NSPasteboard *> *)pasteboards {
    static NSMutableDictionary *boards;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ boards = [NSMutableDictionary new]; });
    return boards;
}

+ (instancetype)pasteboardWithName:(NSString *)name {
    NSMutableDictionary *boards = self.pasteboards;
    @synchronized(boards) {
        NSPasteboard *board = boards[name];
        if (!board) {
            board = [self new];
            board->_name = name.copy;
            board->_isGeneral = [name isEqual:NSPasteboardNameGeneral];
            if (!board->_isGeneral) {
                board->_items = [NSMutableArray new];
            }
            boards[name] = board;
        }
        return board;
    }
}

+ (instancetype)generalPasteboard {
    return [self pasteboardWithName:NSPasteboardNameGeneral];
}

+ (instancetype)pasteboardWithUniqueName {
    return [self pasteboardWithName:[@"CFPasteboardUnique-" stringByAppendingString:NSUUID.UUID.UUIDString]];
}

- (void)releaseGlobally {
    NSMutableDictionary *boards = NSPasteboard.pasteboards;
    @synchronized(boards) {
        [boards removeObjectForKey:_name];
    }
}

- (NSString *)name {
    return _name;
}

- (NSInteger)changeCount {
    if (!_isGeneral) {
        return _changeCount;
    }
    NSInteger count = count_result(pasteboard_command(@[ @"count" ], nil));
    return _items && count == _hostCount ? _changeCount : count;
}

// The count and the invalidation of items agree for every pasteboard, which counts from 0.
- (NSInteger)generation {
    return self.changeCount + 1;
}

- (BOOL)itemsDidChange {
    if (!_isGeneral) {
        return YES;
    }
    NSMutableArray *contents = [NSMutableArray new];
    for (NSPasteboardItem *item in _items) {
        NSDictionary *values = item.contents;
        if (values.count) {
            [contents addObject:values];
        }
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:contents
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:NULL];
    NSMutableArray *arguments = [NSMutableArray arrayWithObject:@"write"];
    if (_currentHostOnly) {
        [arguments addObject:@"local"];
    }
    NSInteger count = data ? count_result(pasteboard_command(arguments, data)) : -1;
    if (count < 0) {
        return NO;
    }
    _hostCount = count;
    return YES;
}

- (NSInteger)prepareForNewContentsWithOptions:(NSUInteger)options {
    _currentHostOnly = (options & 1) != 0;
    _items = [NSMutableArray new];
    _hostItems = nil;
    if (!_isGeneral) {
        return ++_changeCount;
    }
    if (![self itemsDidChange]) {
        _items = nil;
        return -1;
    }
    return _changeCount = _hostCount;
}

- (NSInteger)clearContents {
    return [self prepareForNewContentsWithOptions:0];
}

// Whether what this process put on the pasteboard is still there.
- (BOOL)isOwned {
    return _items && (!_isGeneral || count_result(pasteboard_command(@[ @"count" ], nil)) == _hostCount);
}

- (BOOL)prepareToAddContents {
    return _items ? self.isOwned : [self clearContents] >= 0;
}

- (NSArray<NSPasteboardItem *> *)pasteboardItems {
    if (!_isGeneral) {
        return _items.copy;
    }
    NSInteger count = count_result(pasteboard_command(@[ @"count" ], nil));
    if (_items && count == _hostCount) {
        return _items.copy;
    }
    if (!_hostItems || _hostItemsCount != count) {
        NSArray *items = property_list_from(pasteboard_command(@[ @"types" ], nil));
        if (!items) {
            return nil;
        }
        NSMutableArray *result = [NSMutableArray new];
        for (NSArray *types in items) {
            [result addObject:[[NSPasteboardItem alloc] initWithHostIndex:result.count
                                                                    types:types
                                                               pasteboard:self
                                                               generation:count + 1]];
        }
        _hostItems = result;
        _hostItemsCount = count;
    }
    return _hostItems;
}

- (NSUInteger)indexOfPasteboardItem:(NSPasteboardItem *)item {
    NSArray *items = self.pasteboardItems;
    return items ? [items indexOfObjectIdenticalTo:item] : NSNotFound;
}

- (NSArray<NSString *> *)types {
    NSArray *items = self.pasteboardItems;
    if (!items) {
        return nil;
    }
    NSMutableOrderedSet *types = [NSMutableOrderedSet new];
    for (NSPasteboardItem *item in items) {
        [types addObjectsFromArray:item.types];
    }
    return types.array;
}

- (NSString *)availableTypeFromArray:(NSArray<NSString *> *)types {
    NSArray *available = self.types;
    for (NSString *type in types) {
        if ([available containsObject:current_type(type)]) {
            return type;
        }
    }
    return nil;
}

// MARK: Writing

static NSPasteboardItem *item_for_object(id object, NSPasteboard *pasteboard) {
    if ([object isKindOfClass:NSPasteboardItem.class]) {
        if ([object pasteboard]) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Cannot write pasteboard item %@.  It is already associated with another pasteboard.",
                               object];
        }
        return object;
    }
    if (![object respondsToSelector:@selector(writableTypesForPasteboard:)]) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Instances of class %@ do not conform to protocol NSPasteboardWriting", [object class]];
    }
    NSPasteboardItem *item = [NSPasteboardItem new];
    for (NSString *type in [object writableTypesForPasteboard:pasteboard]) {
        id value = [object pasteboardPropertyListForType:type];
        if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSData.class]) {
            [item setValue:value forPasteboardType:current_type(type)];
        } else if (value) {
            [item setPropertyList:value forType:current_type(type)];
        }
    }
    return item;
}

- (BOOL)writeObjects:(NSArray *)objects {
    NSMutableArray *items = [NSMutableArray new];
    for (id object in objects) {
        [items addObject:item_for_object(object, self)];
    }
    if (![self prepareToAddContents]) {
        return NO;
    }
    NSInteger generation = self.generation;
    [_items addObjectsFromArray:items];
    for (NSPasteboardItem *item in items) {
        [item attachToPasteboard:self generation:generation];
    }
    if (![self itemsDidChange]) {
        for (NSPasteboardItem *item in items) {
            [item detachFromPasteboard];
        }
        [_items removeObjectsInArray:items];
        return NO;
    }
    return YES;
}

- (NSPasteboardItem *)itemToAddTo {
    if (![self prepareToAddContents]) {
        return nil;
    }
    if (!_items.count) {
        NSPasteboardItem *item = [NSPasteboardItem new];
        [_items addObject:item];
        [item attachToPasteboard:self];
    }
    return _items.firstObject;
}

- (NSInteger)addTypes:(NSArray<NSString *> *)types owner:(id)owner {
    NSPasteboardItem *item = self.itemToAddTo;
    NSMutableArray *current = [NSMutableArray new];
    for (NSString *type in types) {
        [current addObject:current_type(type)];
    }
    [item declareTypes:current owner:owner];
    return item ? self.changeCount : 0;
}

- (NSInteger)declareTypes:(NSArray<NSString *> *)types owner:(id)owner {
    return [self clearContents] < 0 ? 0 : [self addTypes:types owner:owner];
}

- (BOOL)setString:(NSString *)string forType:(NSString *)type {
    return [self.itemToAddTo setValue:string forPasteboardType:current_type(type) validate:NO];
}

- (BOOL)setData:(NSData *)data forType:(NSString *)type {
    return [self.itemToAddTo setValue:data forPasteboardType:current_type(type) validate:NO];
}

- (BOOL)setPropertyList:(id)list forType:(NSString *)type {
    return [self.itemToAddTo setValue:property_list_data(list) forPasteboardType:current_type(type) validate:NO];
}

// MARK: Reading

- (NSPasteboardItem *)itemWithType:(NSString *)type {
    type = current_type(type);
    for (NSPasteboardItem *item in self.pasteboardItems) {
        if ([item.types containsObject:type]) {
            return item;
        }
    }
    return nil;
}

- (NSData *)dataForType:(NSString *)type {
    return [[self itemWithType:type] dataForType:type];
}

- (NSString *)stringForType:(NSString *)type {
    return [[self itemWithType:type] stringForType:type];
}

- (id)propertyListForType:(NSString *)type {
    return [[self itemWithType:type] propertyListForType:type];
}

- (BOOL)canReadItemWithDataConformingToTypes:(NSArray<NSString *> *)types {
    for (NSString *type in self.types) {
        if (conforms(type, types)) {
            return YES;
        }
    }
    return NO;
}

static id read_object(NSPasteboard *pasteboard, NSPasteboardItem *item, Class cls, NSString *type,
                      NSDictionary *reading) {
    NSUInteger options = [cls respondsToSelector:@selector(readingOptionsForType:pasteboard:)]
                             ? [cls readingOptionsForType:type pasteboard:pasteboard]
                             : 0;
    enum : NSUInteger { as_string = 1 << 0, as_property_list = 1 << 1, as_keyed_archive = 1 << 2 };
    id value = options & as_string          ? [item stringForType:type]
               : options & as_property_list ? [item propertyListForType:type]
                                            : [item dataForType:type];
    if (!value) {
        return nil;
    }
    if (options & as_keyed_archive) {
        return [NSKeyedUnarchiver unarchivedObjectOfClass:cls fromData:value error:NULL];
    }
    id object = [[cls alloc] initWithPasteboardPropertyList:value ofType:type];
    if ([object isKindOfClass:NSURL.class]) {
        if ([reading[NSPasteboardURLReadingFileURLsOnlyKey] boolValue] && ![object isFileURL]) {
            return nil;
        }
        NSArray *contents = reading[@"NSPasteboardURLReadingContentsConformToTypesKey"];
        if (contents) {
            NSString *content = nil;
            [object getResourceValue:&content forKey:NSURLTypeIdentifierKey error:NULL];
            if (!content || !conforms(content, contents)) {
                return nil;
            }
        }
    }
    return object;
}

- (NSArray *)readObjectsForClasses:(NSArray<Class> *)classes options:(NSDictionary *)options limit:(NSUInteger)limit {
    NSArray *items = self.pasteboardItems;
    if (!items) {
        return nil;
    }
    NSMutableArray *objects = [NSMutableArray new];
    for (NSPasteboardItem *item in items) {
        NSArray<NSString *> *itemTypes = item.types;
        id object = nil;
        for (Class cls in classes) {
            if (cls == NSPasteboardItem.class) {
                object = item;
            }
            for (NSString *type in object ? nil : [cls readableTypesForPasteboard:self]) {
                if ([itemTypes containsObject:current_type(type)]) {
                    object = read_object(self, item, cls, type, options);
                    if (object) {
                        break;
                    }
                }
            }
            if (object) {
                [objects addObject:object];
                break;
            }
        }
        if (objects.count == limit) {
            break;
        }
    }
    return objects;
}

- (NSArray *)readObjectsForClasses:(NSArray<Class> *)classes options:(NSDictionary *)options {
    return [self readObjectsForClasses:classes options:options limit:NSUIntegerMax];
}

- (BOOL)canReadObjectForClasses:(NSArray<Class> *)classes options:(NSDictionary *)options {
    return [self readObjectsForClasses:classes options:options limit:1].count > 0;
}

@end

// MARK: - Objects of Foundation

@implementation NSString (NSPasteboardSupport)

- (NSArray<NSString *> *)writableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return @[ NSPasteboardTypeString ];
}

- (id)pasteboardPropertyListForType:(NSString *)type {
    return [current_type(type) isEqual:NSPasteboardTypeString] ? self : nil;
}

+ (NSArray<NSString *> *)readableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return @[ NSPasteboardTypeString, @"public.utf16-external-plain-text" ];
}

+ (NSUInteger)readingOptionsForType:(NSString *)type pasteboard:(NSPasteboard *)pasteboard {
    return 1;
}

- (id)initWithPasteboardPropertyList:(id)list ofType:(NSString *)type {
    NSString *string = [list isKindOfClass:NSData.class] ? string_from(list, type) : list;
    return [string isKindOfClass:NSString.class] ? [self initWithString:string] : nil;
}

@end

@implementation NSURL (NSPasteboardSupport)

+ (NSURL *)URLFromPasteboard:(NSPasteboard *)pasteboard {
    return [pasteboard readObjectsForClasses:@[ self ] options:nil limit:1].firstObject;
}

- (void)writeToPasteboard:(NSPasteboard *)pasteboard {
    for (NSString *type in [self writableTypesForPasteboard:pasteboard]) {
        [pasteboard setString:self.absoluteString forType:type];
    }
}

- (NSArray<NSString *> *)writableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return @[ self.isFileURL ? NSPasteboardTypeFileURL : NSPasteboardTypeURL ];
}

- (id)pasteboardPropertyListForType:(NSString *)type {
    return self.absoluteString;
}

+ (NSArray<NSString *> *)readableTypesForPasteboard:(NSPasteboard *)pasteboard {
    return @[ NSPasteboardTypeFileURL, NSPasteboardTypeURL ];
}

+ (NSUInteger)readingOptionsForType:(NSString *)type pasteboard:(NSPasteboard *)pasteboard {
    return 1;
}

- (id)initWithPasteboardPropertyList:(id)list ofType:(NSString *)type {
    NSString *string = [list isKindOfClass:NSData.class] ? string_from(list, type) : list;
    return [string isKindOfClass:NSString.class] ? [self initWithString:string] : nil;
}

@end
