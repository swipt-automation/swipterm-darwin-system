#import "appkit.h"

SWIPTERM_EXPORT NSString *const NSAppearanceNameAqua = @"NSAppearanceNameAqua";
SWIPTERM_EXPORT NSString *const NSAppearanceNameDarkAqua = @"NSAppearanceNameDarkAqua";
SWIPTERM_EXPORT NSString *const NSAppearanceNameVibrantLight = @"NSAppearanceNameVibrantLight";
SWIPTERM_EXPORT NSString *const NSAppearanceNameVibrantDark = @"NSAppearanceNameVibrantDark";

@interface NSCompositeAppearance : NSAppearance
@end
@implementation NSCompositeAppearance
@end

@implementation NSAppearance

+ (instancetype)appearanceNamed:(NSString *)name {
    if (!name) {
        return nil;
    }
    static NSMutableDictionary *appearances;
    @synchronized(NSAppearance.class) {
        if (!appearances) {
            appearances = [NSMutableDictionary new];
        }
        NSAppearance *value = appearances[name];
        if (!value) {
            value = [NSCompositeAppearance new];
            value->_name = name.copy;
            appearances[name] = value;
        }
        return value;
    }
}

+ (instancetype)_applicationAppearance {
    NSString *style = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleInterfaceStyle"];
    return [self appearanceNamed:[style isEqual:@"Dark"] ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
}

+ (instancetype)currentAppearance {
    return NSThread.currentThread.threadDictionary[@"NSCurrentAppearance"] ?: [self _applicationAppearance];
}

+ (instancetype)currentDrawingAppearance {
    return [self currentAppearance];
}

+ (void)setCurrentAppearance:(NSAppearance *)value {
    NSMutableDictionary *state = NSThread.currentThread.threadDictionary;
    if (value) {
        state[@"NSCurrentAppearance"] = value;
    } else {
        [state removeObjectForKey:@"NSCurrentAppearance"];
    }
}

+ (void)_performWithCurrentAppearance:(NSAppearance *)value usingBlock:(void (^)(void))block {
    NSAppearance *previous = NSThread.currentThread.threadDictionary[@"NSCurrentAppearance"];
    [self setCurrentAppearance:value];
    @try {
        block();
    } @finally {
        [self setCurrentAppearance:previous];
    }
}

- (void)performAsCurrentDrawingAppearance:(void (^)(void))block {
    [NSAppearance _performWithCurrentAppearance:self usingBlock:block];
}

- (NSString *)bestMatchFromAppearancesWithNames:(NSArray<NSString *> *)names {
    if ([names containsObject:_name]) {
        return _name;
    }
    for (NSString *name in names) {
        if ([name containsString:@"Dark"] == [_name containsString:@"Dark"]) {
            return name;
        }
    }
    return names.firstObject;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    return [NSAppearance appearanceNamed:[coder decodeObjectOfClass:NSString.class forKey:@"NSName"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_name forKey:@"NSName"];
}

@end
