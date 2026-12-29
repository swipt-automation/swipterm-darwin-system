#import <Foundation/Foundation.h>
#include <fcntl.h>
#include "swipterm.h"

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

SWIPTERM_EXPORT
@interface NSPasteboard : NSObject
@end

@implementation NSPasteboard {
    NSString *_name;
    NSArray *_items;
    NSInteger _changeCount;
}

+ (instancetype)_pasteboardWithName:(NSString *)name {
    static NSMutableDictionary *boards;
    @synchronized(NSPasteboard.class) {
        if (!boards) {
            boards = [NSMutableDictionary new];
        }
        NSPasteboard *board = boards[name];
        if (!board) {
            board = [self new];
            board->_name = name.copy;
            if (![name isEqual:NSPasteboardNameGeneral]) {
                board->_items = @[];
            }
            boards[name] = board;
        }
        return board;
    }
}

+ (instancetype)generalPasteboard {
    return [self _pasteboardWithName:NSPasteboardNameGeneral];
}

+ (instancetype)pasteboardWithName:(NSString *)name {
    return [self _pasteboardWithName:name];
}

- (NSString *)name {
    return _name;
}

- (NSInteger)changeCount {
    if (_items) {
        return _changeCount;
    }
    return count_result(pasteboard_command(@[ @"count" ], nil));
}

- (NSInteger)writeItems:(NSArray *)items {
    if (_items) {
        _items = items.copy;
        return ++_changeCount;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:items
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    return data ? count_result(pasteboard_command(@[ @"write" ], data)) : -1;
}

- (NSInteger)clearContents {
    return [self writeItems:@[]];
}

- (BOOL)writeObjects:(NSArray *)objects {
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:objects.count];
    for (id object in objects) {
        if ([object isKindOfClass:NSString.class]) {
            [items addObject:@{NSPasteboardTypeString : object}];
        } else if ([object isKindOfClass:NSURL.class]) {
            NSURL *url = object;
            [items addObject:@{url.isFileURL ? NSPasteboardTypeFileURL : NSPasteboardTypeURL : url.absoluteString}];
        } else {
            return NO;
        }
    }
    return [self writeItems:items] >= 0;
}

- (BOOL)setString:(NSString *)string forType:(NSString *)type {
    return [self writeItems:@[ @{type : string} ]] >= 0;
}

- (BOOL)setData:(NSData *)data forType:(NSString *)type {
    return [self writeItems:@[ @{type : data} ]] >= 0;
}

- (NSData *)dataForType:(NSString *)type {
    if (_items) {
        id value = _items.firstObject[type];
        return [value isKindOfClass:NSString.class] ? [value dataUsingEncoding:NSUTF8StringEncoding] : value;
    }
    return pasteboard_command(@[ @"read", type ], nil);
}

- (NSString *)stringForType:(NSString *)type {
    NSData *data = [self dataForType:type];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

@end
