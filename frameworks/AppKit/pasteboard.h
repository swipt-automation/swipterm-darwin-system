#pragma once

#import "appkit.h"

@class NSPasteboard;

SWIPTERM_EXPORT
@interface NSPasteboardItem : NSObject
@property(readonly, copy) NSArray<NSString *> *types;
- (NSPasteboard *)pasteboard;
- (void)attachToPasteboard:(NSPasteboard *)pasteboard;
- (NSDictionary *)contents;
- (BOOL)setValue:(id)value forPasteboardType:(NSString *)type;
- (void)declareTypes:(NSArray<NSString *> *)types owner:(id)owner;
- (BOOL)setString:(NSString *)string forType:(NSString *)type;
- (BOOL)setData:(NSData *)data forType:(NSString *)type;
- (BOOL)setPropertyList:(id)list forType:(NSString *)type;
- (NSData *)dataForType:(NSString *)type;
- (NSString *)stringForType:(NSString *)type;
- (id)propertyListForType:(NSString *)type;
@end

SWIPTERM_EXPORT
@interface NSPasteboard : NSObject
@property(readonly, copy) NSArray<NSString *> *types;
@property(readonly, copy) NSArray<NSPasteboardItem *> *pasteboardItems;
- (NSInteger)clearContents;
- (BOOL)writeObjects:(NSArray *)objects;
- (BOOL)setData:(NSData *)data forType:(NSString *)type;
- (NSData *)dataForType:(NSString *)type;
- (NSInteger)declareTypes:(NSArray<NSString *> *)types owner:(id)owner;
- (NSArray *)readObjectsForClasses:(NSArray<Class> *)classes options:(NSDictionary *)options limit:(NSUInteger)limit;
@end

// What objects implement to be written to and read from a pasteboard, and to provide values for it later.
@interface NSObject (NSPasteboardObjects)
- (NSArray<NSString *> *)writableTypesForPasteboard:(NSPasteboard *)pasteboard;
- (id)pasteboardPropertyListForType:(NSString *)type;
+ (NSArray<NSString *> *)readableTypesForPasteboard:(NSPasteboard *)pasteboard;
+ (NSUInteger)readingOptionsForType:(NSString *)type pasteboard:(NSPasteboard *)pasteboard;
- (id)initWithPasteboardPropertyList:(id)list ofType:(NSString *)type;
- (void)pasteboard:(NSPasteboard *)pasteboard item:(NSPasteboardItem *)item provideDataForType:(NSString *)type;
- (void)pasteboardFinishedWithDataProvider:(NSPasteboard *)pasteboard;
- (void)pasteboard:(NSPasteboard *)pasteboard provideDataForType:(NSString *)type;
@end
