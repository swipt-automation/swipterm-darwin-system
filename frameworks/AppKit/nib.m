#import "appkit.h"

SWIPTERM_EXPORT
@interface NSClassSwapper : NSObject <NSCoding>
@property(nonatomic, copy) NSString *className;
@property(nonatomic, strong) id template;
@end

@implementation NSClassSwapper

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *name = [coder decodeObjectForKey:@"NSClassName"];
    Class cls = name.length ? objc_lookUpClass(name.UTF8String) : Nil;
    if (!cls) {
        NSString *original = [coder decodeObjectForKey:@"NSOriginalClassName"];
        cls = original.length ? objc_lookUpClass(original.UTF8String) : Nil;
    }
    if (!cls || [cls isSubclassOfClass:NSClassSwapper.class]) {
        return nil;
    }
    return [coder decodeBoolForKey:@"NSInitializeWithInit"] ? [cls new] : [[cls alloc] initWithCoder:coder];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_className forKey:@"NSClassName"];
    NSString *original = _template ? [NSString stringWithUTF8String:class_getName([_template class])] : nil;
    [coder encodeObject:original forKey:@"NSOriginalClassName"];
    [_template encodeWithCoder:coder];
}

@end

SWIPTERM_EXPORT
@interface NSCustomResource : NSObject <NSCoding>
@property(nonatomic, copy) NSString *className;
@property(nonatomic, copy) NSString *resourceName;
@property(nonatomic, copy) NSString *resourceCatalogName;
@property(nonatomic, strong) NSNumber *imageIsTemplate;
@property(nonatomic, strong) id imageSymbolConfiguration;
@property(nonatomic, strong) NSNumber *variableValue;
@end

@implementation NSCustomResource

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _className = [coder decodeObjectForKey:@"NSClassName"];
        _resourceName = [coder decodeObjectForKey:@"NSResourceName"];
        _resourceCatalogName = [coder decodeObjectForKey:@"NSCatalogName"];
        _imageIsTemplate = [coder decodeObjectForKey:@"NSImageIsTemplate"];
        _imageSymbolConfiguration = [coder decodeObjectForKey:@"NSImageSymbolConfiguration"];
        if ([coder containsValueForKey:@"NSImageVariableValue"]) {
            _variableValue = [NSNumber numberWithDouble:[coder decodeDoubleForKey:@"NSImageVariableValue"]];
        }
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_className forKey:@"NSClassName"];
    [coder encodeObject:_resourceName forKey:@"NSResourceName"];
    if (_resourceCatalogName) {
        [coder encodeObject:_resourceCatalogName forKey:@"NSCatalogName"];
    }
    if (_imageIsTemplate) {
        [coder encodeObject:_imageIsTemplate forKey:@"NSImageIsTemplate"];
    }
    if (_imageSymbolConfiguration) {
        [coder encodeObject:_imageSymbolConfiguration forKey:@"NSImageSymbolConfiguration"];
    }
    if (_variableValue) {
        [coder encodeDouble:_variableValue.doubleValue forKey:@"NSImageVariableValue"];
    }
}

@end

SWIPTERM_EXPORT
@interface NSMenuItem : NSObject <NSCoding>
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *keyEquivalent;
@property(nonatomic) NSUInteger keyEquivalentModifierMask;
@property(nonatomic, weak) id target;
@property(nonatomic) SEL action;
@property(nonatomic) NSInteger tag;
@property(nonatomic) NSInteger state;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic, getter=isHidden) BOOL hidden;
@property(nonatomic, strong) id image;
@property(nonatomic, strong) id representedObject;
@property(nonatomic, strong) id submenu;
@end

@implementation NSMenuItem

- (instancetype)initWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key {
    if ((self = [super init])) {
        _title = [title copy];
        _action = action;
        _keyEquivalent = [key copy];
        _enabled = YES;
        _keyEquivalentModifierMask = 1 << 20;
    }
    return self;
}

- (instancetype)init {
    return [self initWithTitle:@"" action:NULL keyEquivalent:@""];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *action = [coder decodeObjectForKey:@"NSAction"];
    if ((self = [self initWithTitle:[coder decodeObjectForKey:@"NSTitle"]
                             action:action ? sel_registerName(action.UTF8String) : NULL
                      keyEquivalent:[coder decodeObjectForKey:@"NSKeyEquiv"]])) {
        _identifier = [coder decodeObjectForKey:@"NSMenuItemIdentifier"];
        _keyEquivalentModifierMask = [coder decodeIntegerForKey:@"NSKeyEquivModMask"];
        _target = [coder decodeObjectForKey:@"NSTarget"];
        _tag = [coder decodeIntegerForKey:@"NSTag"];
        _state = [coder decodeIntegerForKey:@"NSState"];
        _enabled = ![coder decodeBoolForKey:@"NSIsDisabled"];
        _hidden = [coder decodeBoolForKey:@"NSIsHidden"];
        _image = [coder decodeObjectForKey:@"NSImage"];
        _representedObject = [coder decodeObjectForKey:@"NSRepObject"];
        _submenu = [coder decodeObjectForKey:@"NSSubmenu"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_title forKey:@"NSTitle"];
    [coder encodeObject:_identifier forKey:@"NSMenuItemIdentifier"];
    [coder encodeObject:_keyEquivalent forKey:@"NSKeyEquiv"];
    [coder encodeInteger:_keyEquivalentModifierMask forKey:@"NSKeyEquivModMask"];
    [coder encodeConditionalObject:_target forKey:@"NSTarget"];
    if (_action) {
        [coder encodeObject:[NSString stringWithUTF8String:sel_getName(_action)] forKey:@"NSAction"];
    }
    [coder encodeInteger:_tag forKey:@"NSTag"];
    [coder encodeInteger:_state forKey:@"NSState"];
    [coder encodeBool:!_enabled forKey:@"NSIsDisabled"];
    [coder encodeBool:_hidden forKey:@"NSIsHidden"];
    [coder encodeObject:_image forKey:@"NSImage"];
    [coder encodeObject:_representedObject forKey:@"NSRepObject"];
    [coder encodeObject:_submenu forKey:@"NSSubmenu"];
}

@end

SWIPTERM_EXPORT
@interface NSIBObjectData : NSObject <NSCoding>
@property(nonatomic, strong) id rootObject;
@property(nonatomic, copy) NSString *targetFramework;
@property(nonatomic, copy) NSSet *visibleWindows;
@property(nonatomic, copy) NSArray *connections;
@property(nonatomic) NSInteger nextObjectID;
@end

@implementation NSIBObjectData {
    NSMutableDictionary *_tables;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _rootObject = [coder decodeObjectForKey:@"NSRoot"];
        _targetFramework = [coder decodeObjectForKey:@"NSFramework"];
        _visibleWindows = [coder decodeObjectForKey:@"NSVisibleWindows"];
        _connections = [coder decodeObjectForKey:@"NSConnections"];
        _nextObjectID = [coder decodeInt64ForKey:@"NSNextOid"];
        _tables = [NSMutableDictionary dictionary];
        const char *keys[] = {
            "NSFontManager",
            "NSObjectsKeys",
            "NSObjectsValues",
            "NSNamesKeys",
            "NSNamesValues",
            "NSClassesKeys",
            "NSClassesValues",
            "NSOidsKeys",
            "NSOidsValues",
            "NSAccessibilityConnectors",
            "NSAccessibilityOidsKeys",
            "NSAccessibilityOidsValues",
        };
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            NSString *key = [NSString stringWithUTF8String:keys[i]];
            _tables[key] = [coder decodeObjectForKey:key];
        }
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_rootObject forKey:@"NSRoot"];
    [coder encodeObject:_targetFramework forKey:@"NSFramework"];
    [coder encodeObject:_visibleWindows forKey:@"NSVisibleWindows"];
    [coder encodeObject:_connections forKey:@"NSConnections"];
    [coder encodeInt64:_nextObjectID forKey:@"NSNextOid"];
    for (NSString *key in _tables) {
        [coder encodeObject:_tables[key] forKey:key];
    }
}

@end

SWIPTERM_EXPORT
@interface NSController : NSObject
@end
@implementation NSController
@end

SWIPTERM_EXPORT
@interface NSUserDefaultsController : NSController
@end
@implementation NSUserDefaultsController

+ (instancetype)sharedUserDefaultsController {
    static NSUserDefaultsController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controller = [self new]; });
    return controller;
}

- (id)awakeAfterUsingCoder:(NSCoder *)coder {
    return [self.class sharedUserDefaultsController];
}

@end

SWIPTERM_EXPORT
@interface NSNibExternalObjectPlaceholder : NSObject <NSCoding>
@property(nonatomic, copy) NSString *identifier;
@end
@implementation NSNibExternalObjectPlaceholder

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _identifier = [coder decodeObjectForKey:@"NSIdentifier"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_identifier forKey:@"NSIdentifier"];
}

@end
