// macOS interfaces that the host's Foundation lacks.
#import "foundation.h"
#import <objc/runtime.h>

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

__attribute__((constructor)) static void comparisons_init(void) {
    const char *types = method_getTypeEncoding(class_getInstanceMethod(NSObject.class, @selector(isEqual:)));
    class_addMethod(NSObject.class, @selector(isEqualTo:), (IMP)equal_to, types);
    class_addMethod(NSObject.class, @selector(isNotEqualTo:), (IMP)not_equal_to, types);
    class_addMethod(NSObject.class, @selector(isLessThan:), (IMP)less_than, types);
    class_addMethod(NSObject.class, @selector(isLessThanOrEqualTo:), (IMP)less_than_or_equal_to, types);
    class_addMethod(NSObject.class, @selector(isGreaterThan:), (IMP)greater_than, types);
    class_addMethod(NSObject.class, @selector(isGreaterThanOrEqualTo:), (IMP)greater_than_or_equal_to, types);
}
