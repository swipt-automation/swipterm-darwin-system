// macOS interfaces that the host's Foundation lacks.
#import "foundation.h"
#import <objc/runtime.h>
#include <sys/stat.h>
#include <sys/xattr.h>

@interface NSObject (SwiptermFileManagerHandler)
- (BOOL)fileManager:(NSFileManager *)manager shouldProceedAfterError:(NSDictionary *)info;
- (void)fileManager:(NSFileManager *)manager willProcessPath:(NSString *)path;
@end

// The handler decides whether an operation that failed counts as done.
static BOOL finish_file_operation(NSFileManager *self, BOOL done, NSString *path, NSString *destination, NSError *error,
                                  id handler) {
    if (done || ![handler respondsToSelector:@selector(fileManager:shouldProceedAfterError:)]) {
        return done;
    }
    NSMutableDictionary *info = [@{@"Path" : path ?: @"", @"Error" : error.localizedDescription ?: @""} mutableCopy];
    info[@"ToPath"] = destination;
    return [handler fileManager:self shouldProceedAfterError:info];
}

static void announce_path(NSFileManager *self, NSString *path, id handler) {
    if ([handler respondsToSelector:@selector(fileManager:willProcessPath:)]) {
        [handler fileManager:self willProcessPath:path];
    }
}

static BOOL copy_path(NSFileManager *self, SEL, NSString *path, NSString *destination, id handler) {
    NSError *error = nil;
    announce_path(self, path, handler);
    BOOL done = [self copyItemAtPath:path toPath:destination error:&error];
    return finish_file_operation(self, done, path, destination, error, handler);
}

static BOOL move_path(NSFileManager *self, SEL, NSString *path, NSString *destination, id handler) {
    NSError *error = nil;
    announce_path(self, path, handler);
    BOOL done = [self moveItemAtPath:path toPath:destination error:&error];
    return finish_file_operation(self, done, path, destination, error, handler);
}

static BOOL link_path(NSFileManager *self, SEL, NSString *path, NSString *destination, id handler) {
    NSError *error = nil;
    announce_path(self, path, handler);
    BOOL done = [self linkItemAtPath:path toPath:destination error:&error];
    return finish_file_operation(self, done, path, destination, error, handler);
}

static BOOL remove_file_at_path(NSFileManager *self, SEL, NSString *path, id handler) {
    NSError *error = nil;
    announce_path(self, path, handler);
    BOOL done = [self removeItemAtPath:path error:&error];
    return finish_file_operation(self, done, path, nil, error, handler);
}

__attribute__((constructor)) static void file_manager_init(void) {
    Class cls = NSFileManager.class;
    class_replaceMethod(cls, sel_registerName("copyPath:toPath:handler:"), (IMP)copy_path, "B@:@@@");
    class_replaceMethod(cls, sel_registerName("movePath:toPath:handler:"), (IMP)move_path, "B@:@@@");
    class_replaceMethod(cls, sel_registerName("linkPath:toPath:handler:"), (IMP)link_path, "B@:@@@");
    class_replaceMethod(cls, sel_registerName("removeFileAtPath:handler:"), (IMP)remove_file_at_path, "B@:@@");
}

@implementation NSFileManager (SwiptermMacOS)

- (NSURL *)homeDirectoryForCurrentUser {
    return CFBridgingRelease(CFCopyHomeDirectoryURLForUser(nullptr));
}

- (NSURL *)homeDirectoryForUser:(NSString *)user {
    return user == nil ? nil : CFBridgingRelease(CFCopyHomeDirectoryURLForUser((__bridge CFStringRef)user));
}

@end

@implementation NSNumberFormatter (SwiptermMacOS)

- (BOOL)hasThousandSeparators {
    return self.usesGroupingSeparator;
}

- (void)setHasThousandSeparators:(BOOL)enabled {
    self.usesGroupingSeparator = enabled;
}

- (NSString *)thousandSeparator {
    return self.groupingSeparator;
}

- (void)setThousandSeparator:(NSString *)separator {
    self.groupingSeparator = separator;
    self.usesGroupingSeparator = YES;
}

// The formats of positive numbers, zero and negative numbers. Two of them leave out zero, one leaves out negative
// numbers too.
- (NSString *)format {
    return [NSString stringWithFormat:@"%@;%@;%@", self.positiveFormat, self.zeroSymbol ?: [self stringFromNumber:@0],
                                      self.negativeFormat];
}

- (void)setFormat:(NSString *)format {
    if (!format) {
        return;
    }
    NSArray<NSString *> *parts = [format componentsSeparatedByString:@";"];
    self.positiveFormat = parts[0];
    self.negativeFormat = parts.count > 1 ? parts[parts.count > 2 ? 2 : 1] : [@"-" stringByAppendingString:parts[0]];
    self.zeroSymbol = parts.count > 2 ? parts[1] : nil;
}

static const char localizes_format;

- (BOOL)localizesFormat {
    NSNumber *value = objc_getAssociatedObject(self, &localizes_format);
    return value ? value.boolValue : YES;
}

- (void)setLocalizesFormat:(BOOL)value {
    objc_setAssociatedObject(self, &localizes_format, @(value), OBJC_ASSOCIATION_RETAIN);
}

@end

// NSObject's scripting comparisons are used by document types even outside AppleScript.
static BOOL equal_to(id self, SEL, id other) {
    return [self isEqual:other];
}

static BOOL not_equal_to(id self, SEL, id other) {
    return ![self isEqual:other];
}

static BOOL less_than(id self, SEL, id other) {
    return [self compare:other] == NSOrderedAscending;
}

static BOOL less_than_or_equal_to(id self, SEL, id other) {
    NSComparisonResult order = [self compare:other];
    return order == NSOrderedAscending || order == NSOrderedSame;
}

static BOOL greater_than(id self, SEL, id other) {
    return [self compare:other] == NSOrderedDescending;
}

static BOOL greater_than_or_equal_to(id self, SEL, id other) {
    NSComparisonResult order = [self compare:other];
    return order == NSOrderedDescending || order == NSOrderedSame;
}

static BOOL does_contain(id self, SEL, id other) {
    return [self respondsToSelector:@selector(containsObject:)] && [self containsObject:other];
}

static BOOL is_like(id self, SEL, NSString *pattern) {
    return [self isKindOfClass:NSString.class] &&
           [[NSPredicate predicateWithFormat:@"SELF LIKE %@", pattern] evaluateWithObject:self];
}

static BOOL is_case_insensitive_like(id self, SEL, NSString *pattern) {
    return [self isKindOfClass:NSString.class] &&
           [[NSPredicate predicateWithFormat:@"SELF LIKE[c] %@", pattern] evaluateWithObject:self];
}

__attribute__((constructor)) static void comparisons_init(void) {
    const char *types = method_getTypeEncoding(class_getInstanceMethod(NSObject.class, @selector(isEqual:)));
    class_addMethod(NSObject.class, @selector(isEqualTo:), (IMP)equal_to, types);
    class_addMethod(NSObject.class, @selector(isNotEqualTo:), (IMP)not_equal_to, types);
    class_addMethod(NSObject.class, @selector(isLessThan:), (IMP)less_than, types);
    class_addMethod(NSObject.class, @selector(isLessThanOrEqualTo:), (IMP)less_than_or_equal_to, types);
    class_addMethod(NSObject.class, @selector(isGreaterThan:), (IMP)greater_than, types);
    class_addMethod(NSObject.class, @selector(isGreaterThanOrEqualTo:), (IMP)greater_than_or_equal_to, types);
    class_addMethod(NSObject.class, @selector(doesContain:), (IMP)does_contain, types);
    class_addMethod(NSObject.class, @selector(isLike:), (IMP)is_like, types);
    class_addMethod(NSObject.class, @selector(isCaseInsensitiveLike:), (IMP)is_case_insensitive_like, types);
}

SWIPTERM_EXPORT NSString *const NSMetadataQueryLocalComputerScope = @"kMDQueryScopeComputer";
SWIPTERM_EXPORT NSString *const NSGrammarCorrections = @"NSGrammarCorrections";
SWIPTERM_EXPORT NSString *const NSGrammarRange = @"NSGrammarRange";
SWIPTERM_EXPORT NSString *const NSGrammarUserDescription = @"NSGrammarUserDescription";

// MARK: - File types of HFS

static NSString *quoted_code(OSType code) {
    char text[4] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code};
    NSString *string = code ? [[NSString alloc] initWithBytes:text length:4 encoding:NSMacOSRomanStringEncoding] : @"";
    return [NSString stringWithFormat:@"'%@'", string];
}

SWIPTERM_EXPORT NSString *NSFileTypeForHFSTypeCode(OSType code) {
    return quoted_code(code);
}

SWIPTERM_EXPORT OSType NSHFSTypeCodeFromFileType(NSString *type) {
    NSData *text = [type dataUsingEncoding:NSMacOSRomanStringEncoding];
    const uint8_t *bytes = text.bytes;
    if (text.length != 6 || bytes[0] != '\'' || bytes[5] != '\'') {
        return 0;
    }
    return (OSType)bytes[1] << 24 | (OSType)bytes[2] << 16 | (OSType)bytes[3] << 8 | bytes[4];
}

SWIPTERM_EXPORT NSString *NSHFSTypeOfFile(NSString *path) {
    struct stat info;
    if (stat(path.fileSystemRepresentation, &info) != 0) {
        return nil;
    }
    uint8_t finder[32] = {};
    getxattr(path.fileSystemRepresentation, "com.apple.FinderInfo", finder, sizeof(finder), 0, 0);
    return quoted_code((OSType)finder[0] << 24 | (OSType)finder[1] << 16 | (OSType)finder[2] << 8 | finder[3]);
}
