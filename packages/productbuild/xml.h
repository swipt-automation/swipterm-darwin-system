#pragma once

#import <Foundation/Foundation.h>

@interface XMLElement : NSObject
@property(copy) NSString *text;
// Text to write as a CDATA section.
@property(copy) NSString *source;
@property(readonly) NSMutableArray<XMLElement *> *children;
@property(readonly) NSData *document;
+ (instancetype)named:(NSString *)name;
// Attributes keep the order in which they are set. Without a value, nothing is set.
- (void)set:(NSString *)attribute to:(id)value;
- (void)setAttributes:(NSDictionary *)attributes;
// Returns the new element.
- (XMLElement *)add:(NSString *)name;
@end
