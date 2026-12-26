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

#import "color.h"

SWIPTERM_EXPORT NSString *const NSColorListDidChangeNotification = @"NSColorListDidChangeNotification";
SWIPTERM_EXPORT NSString *const NSColorListNotEditableException = @"NSColorListNotEditableException";

@implementation NSColorList {
    NSMutableArray<NSString *> *_keys;
    NSMutableArray<NSColor *> *_colors;
    NSString *_path;
}

static NSMutableDictionary<NSString *, NSColorList *> *named_lists;

+ (NSMutableDictionary<NSString *, NSColorList *> *)namedLists {
    if (!named_lists) {
        named_lists = [NSMutableDictionary new];
        for (NSColorList *list in system_color_lists()) {
            named_lists[list.name] = list;
        }
        for (NSString *library in NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSAllDomainsMask, YES)) {
            NSString *directory = [library stringByAppendingPathComponent:@"Colors"];
            for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:nil]) {
                NSString *name = file.stringByDeletingPathExtension;
                if ([file.pathExtension isEqual:@"clr"] && !named_lists[name]) {
                    named_lists[name] = [[self alloc] initWithName:name
                                                          fromFile:[directory stringByAppendingPathComponent:file]];
                }
            }
        }
    }
    return named_lists;
}

+ (NSColorList *)colorListNamed:(NSString *)name {
    @synchronized(NSColorList.class) {
        return name ? self.namedLists[name] : nil;
    }
}

+ (NSArray<NSColorList *> *)availableColorLists {
    @synchronized(NSColorList.class) {
        return self.namedLists.allValues;
    }
}

+ (NSString *)userDirectory {
    return [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"Colors"];
}

- (NSString *)userFile {
    return [NSColorList.userDirectory stringByAppendingPathComponent:[_name stringByAppendingPathExtension:@"clr"]];
}

- (BOOL)writeToURL:(NSURL *)url error:(NSError **)error {
    [self _loadColors];
    if (!url) {
        [NSFileManager.defaultManager createDirectoryAtPath:NSColorList.userDirectory
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        url = [NSURL fileURLWithPath:self.userFile];
        @synchronized(NSColorList.class) {
            NSColorList.namedLists[_name] = self;
        }
    }
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:self requiringSecureCoding:NO error:error];
    return [data writeToURL:url options:NSDataWritingAtomic error:error];
}

- (BOOL)writeToFile:(NSString *)path {
    return [self writeToURL:path ? [NSURL fileURLWithPath:path] : nil error:nil];
}

- (void)removeFile {
    [NSFileManager.defaultManager removeItemAtPath:self.userFile error:nil];
    @synchronized(NSColorList.class) {
        if (NSColorList.namedLists[_name] == self) {
            [NSColorList.namedLists removeObjectForKey:_name];
        }
    }
}

- (void)requireEditable {
    if (!_editable) {
        [NSException raise:NSColorListNotEditableException
                    format:@"Attempt to change noneditable color list %@", _name];
    }
}

+ (BOOL)supportsSecureCoding {
    return YES;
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
        _editable = YES;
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

- (void)removeColorWithKey:(NSString *)key {
    [self requireEditable];
    [self _loadColors];
    NSUInteger index = [_keys indexOfObject:key];
    if (index != NSNotFound) {
        [_keys removeObjectAtIndex:index];
        [_colors removeObjectAtIndex:index];
        [self _changed:key];
    }
}

- (void)setColor:(NSColor *)color forKey:(NSString *)key {
    [self requireEditable];
    [self _loadColors];
    NSUInteger previous = [_keys indexOfObject:key];
    [self insertColor:color key:key atIndex:previous == NSNotFound ? _keys.count : previous];
}

- (void)insertColor:(NSColor *)color key:(NSString *)key atIndex:(NSUInteger)index {
    [self requireEditable];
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
