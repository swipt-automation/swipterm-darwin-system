/* Copyright (c) 2006-2007 Christopher J. W. Lloyd <cjwl@objc.net>

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

#import "appkit.h"

SWIPTERM_EXPORT NSString *const NSColorListDidChangeNotification = @"NSColorListDidChangeNotification";

@class NSColor;
SWIPTERM_EXPORT
@interface NSColorList : NSObject <NSCoding>
@property(nonatomic, readonly, copy) NSString *name;
@end

@implementation NSColorList {
    NSMutableArray<NSString *> *_keys;
    NSMutableArray<NSColor *> *_colors;
    NSString *_path;
}

- (instancetype)initWithName:(NSString *)name {
    return [self initWithName:name fromFile:nil];
}

- (instancetype)initWithName:(NSString *)name fromFile:(NSString *)path {
    return [self _initWithName:name fromPath:path forDeviceType:nil lazy:NO];
}

- (instancetype)_initWithName:(NSString *)name
                     fromPath:(NSString *)path
                forDeviceType:(NSString *)device
                         lazy:(BOOL)lazy {
    if ((self = [super init])) {
        _name = name.copy;
        _path = path.copy;
        _keys = [NSMutableArray new];
        _colors = [NSMutableArray new];
        if (!lazy) {
            [self _loadColors];
        }
    }
    return self;
}

- (void)_loadColors {
    if (!_path) {
        return;
    }
    NSData *data = [NSData dataWithContentsOfFile:_path];
    _path = nil;
    if (!data) {
        return;
    }
    NSKeyedUnarchiver *reader = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:nil];
    reader.requiresSecureCoding = NO;
    NSColorList *list = [reader decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    [reader finishDecoding];
    if ([list isKindOfClass:NSColorList.class]) {
        _keys = list->_keys.mutableCopy;
        _colors = list->_colors.mutableCopy;
    }
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [self initWithName:[coder decodeObjectForKey:@"NSName"]])) {
        [_keys addObjectsFromArray:[coder decodeObjectForKey:@"NSKeys"]];
        [_colors addObjectsFromArray:[coder decodeObjectForKey:@"NSColors"]];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [self _loadColors];
    [coder encodeObject:_name forKey:@"NSName"];
    [coder encodeObject:_keys forKey:@"NSKeys"];
    [coder encodeObject:_colors forKey:@"NSColors"];
}

- (NSArray *)allKeys {
    [self _loadColors];
    return _keys.copy;
}

- (void)_changed:(id)sender {
    [[NSNotificationCenter defaultCenter] postNotificationName:NSColorListDidChangeNotification object:self];
}

- (NSColor *)colorWithKey:(NSString *)soughtKey indexPtr:(NSUInteger *)index {
    [self _loadColors];
    NSEnumerator *keyEnumerator = [_keys objectEnumerator];
    NSString *thisKey;

    *index = 0;
    while ((thisKey = [keyEnumerator nextObject]) != nil) {
        if ([thisKey isEqualToString:soughtKey]) {
            return [_colors objectAtIndex:*index];
        }
        (*index)++;
    }

    return nil;
}

- (NSColor *)colorWithKey:(NSString *)soughtKey {
    NSUInteger index;
    return [self colorWithKey:soughtKey indexPtr:&index];
}

- (void)setColor:(NSColor *)color forKey:(NSString *)key {
    [self _loadColors];
    NSUInteger previous = [_keys indexOfObject:key];
    [self insertColor:color key:key atIndex:previous == NSNotFound ? _keys.count : previous];
}

- (void)insertColor:(NSColor *)color key:(NSString *)key atIndex:(NSUInteger)index {
    [self _loadColors];
    NSUInteger previous = [_keys indexOfObject:key];
    if (previous != NSNotFound) {
        [_keys removeObjectAtIndex:previous];
        [_colors removeObjectAtIndex:previous];
        if (previous < index) {
            index--;
        }
    }
    [_colors insertObject:color atIndex:index];
    [_keys insertObject:key.copy atIndex:index];
    [self _changed:key];
}

@end
