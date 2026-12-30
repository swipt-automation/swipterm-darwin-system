#import "appkit.h"

SWIPTERM_EXPORT NSString *const NSAppearanceNameAqua = @"NSAppearanceNameAqua";
SWIPTERM_EXPORT NSString *const NSAppearanceNameDarkAqua = @"NSAppearanceNameDarkAqua";
SWIPTERM_EXPORT NSString *const NSAppearanceNameVibrantLight = @"NSAppearanceNameVibrantLight";
SWIPTERM_EXPORT NSString *const NSAppearanceNameVibrantDark = @"NSAppearanceNameVibrantDark";

static NSString *const accessibility_aqua = @"NSAppearanceNameAccessibilityAqua";
static NSString *const accessibility_dark_aqua = @"NSAppearanceNameAccessibilityDarkAqua";
extern NSString *const NSAppearanceNameLightContent;

@interface NSCompositeAppearance : NSAppearance
@end
@implementation NSCompositeAppearance
@end

@implementation NSAppearance

+ (instancetype)sharedAppearanceWithName:(NSString *)name {
    static NSMutableDictionary *appearances;
    @synchronized(NSAppearance.class) {
        if (!appearances) {
            appearances = [NSMutableDictionary new];
        }
        NSAppearance *value = appearances[name];
        if (!value) {
            BOOL builtin = [name hasPrefix:@"NSAppearanceName"];
            value = [(builtin ? NSCompositeAppearance.class : NSAppearance.class) new];
            value->_name = name.copy;
            appearances[name] = value;
        }
        return value;
    }
}

+ (instancetype)appearanceNamed:(NSString *)name {
    if (!name) {
        return nil;
    }
    if ([name isEqual:NSAppearanceNameLightContent]) {
        return [self _aquaAppearance];
    }
    // The user has to increase the contrast to get the accessibility appearances.
    return [self sharedAppearanceWithName:[name stringByReplacingOccurrencesOfString:@"NameAccessibility"
                                                                          withString:@"Name"]];
}

+ (instancetype)_aquaAppearance {
    return [self sharedAppearanceWithName:NSAppearanceNameAqua];
}

+ (instancetype)_darkAquaAppearance {
    return [self sharedAppearanceWithName:NSAppearanceNameDarkAqua];
}

+ (instancetype)_vibrantLightAppearance {
    return [self sharedAppearanceWithName:NSAppearanceNameVibrantLight];
}

+ (instancetype)_vibrantDarkAppearance {
    return [self sharedAppearanceWithName:NSAppearanceNameVibrantDark];
}

+ (instancetype)_aquaAppearanceWithAccessibility:(BOOL)accessibility {
    return [self sharedAppearanceWithName:accessibility ? accessibility_aqua : NSAppearanceNameAqua];
}

+ (instancetype)_darkAquaAppearanceWithAccessibility:(BOOL)accessibility {
    return [self sharedAppearanceWithName:accessibility ? accessibility_dark_aqua : NSAppearanceNameDarkAqua];
}

- (instancetype)initWithAppearanceNamed:(NSString *)name bundle:(NSBundle *)bundle {
    return [NSAppearance appearanceNamed:name];
}

- (BOOL)allowsVibrancy {
    return [_name containsString:@"Vibrant"];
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
    NSString *fallback = [_name containsString:@"Dark"] ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
    for (NSString *name in @[ _name, [_name stringByReplacingOccurrencesOfString:@"Accessibility" withString:@""] ]) {
        if ([names containsObject:name]) {
            return name;
        }
    }
    return [self isMemberOfClass:NSCompositeAppearance.class] && [names containsObject:fallback] ? fallback : nil;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    return [NSAppearance appearanceNamed:[coder decodeObjectOfClass:NSString.class forKey:@"NSAppearanceName"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_name forKey:@"NSAppearanceName"];
}

@end
