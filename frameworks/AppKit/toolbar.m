#import "appkit.h"

SWIPTERM_EXPORT
@interface NSToolbar : NSObject <NSCoding>
@property(nonatomic, readonly, copy) NSString *identifier;
@property(nonatomic, weak) id delegate;
@property(nonatomic, copy) NSString *centeredItemIdentifier;
@property(nonatomic) NSUInteger displayMode;
@property(nonatomic) NSUInteger sizeMode;
@property(nonatomic) BOOL allowsUserCustomization;
@property(nonatomic) BOOL autosavesConfiguration;
@end

@implementation NSToolbar {
    BOOL _prefersToBeShown;
}

+ (BOOL)_shouldIgnoreItemIdentifier:(NSString *)identifier {
    return [identifier isEqualToString:@"NSToolbarCustomizeToolbarItem"] ||
           [identifier isEqualToString:@"NSToolbarSeparatorItem"];
}

- (instancetype)initWithIdentifier:(NSString *)identifier {
    if ((self = [super init])) {
        _identifier = [identifier copy];
        _displayMode = 1;
        _sizeMode = 1;
        _prefersToBeShown = YES;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [self initWithIdentifier:[coder decodeObjectForKey:@"NSToolbarIdentifier"]])) {
        _delegate = [coder decodeObjectForKey:@"NSToolbarDelegate"];
        _centeredItemIdentifier = [[coder decodeObjectForKey:@"NSToolbarCenteredItemIdentifier"] copy];
        _displayMode = [coder decodeIntegerForKey:@"NSToolbarDisplayMode"];
        _sizeMode = [coder decodeIntegerForKey:@"NSToolbarSizeMode"];
        _allowsUserCustomization = [coder decodeBoolForKey:@"NSToolbarAllowsUserCustomization"];
        _autosavesConfiguration = [coder decodeBoolForKey:@"NSToolbarAutosavesConfiguration"];
        _prefersToBeShown = [coder decodeBoolForKey:@"NSToolbarPrefersToBeShown"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_identifier forKey:@"NSToolbarIdentifier"];
    [coder encodeConditionalObject:_delegate forKey:@"NSToolbarDelegate"];
    [coder encodeObject:_centeredItemIdentifier forKey:@"NSToolbarCenteredItemIdentifier"];
    [coder encodeInteger:_displayMode forKey:@"NSToolbarDisplayMode"];
    [coder encodeInteger:_sizeMode forKey:@"NSToolbarSizeMode"];
    [coder encodeBool:_allowsUserCustomization forKey:@"NSToolbarAllowsUserCustomization"];
    [coder encodeBool:_autosavesConfiguration forKey:@"NSToolbarAutosavesConfiguration"];
    [coder encodeBool:_prefersToBeShown forKey:@"NSToolbarPrefersToBeShown"];
}

@end

SWIPTERM_EXPORT
@interface NSToolbarItem : NSObject <NSCoding>
@property(nonatomic, readonly, copy) NSString *itemIdentifier;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) NSString *paletteLabel;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *toolTip;
@property(nonatomic, strong) id image;
@property(nonatomic, strong) id view;
@property(nonatomic, weak) id target;
@property(nonatomic) SEL action;
@property(nonatomic) NSInteger tag;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic) BOOL autovalidates;
@property(nonatomic, getter=isBordered) BOOL bordered;
@property(nonatomic, getter=isNavigational) BOOL navigational;
@property(nonatomic) NSInteger style;
@property(nonatomic) NSInteger visibilityPriority;
@property(nonatomic) CGSize minSize;
@property(nonatomic) CGSize maxSize;
@end

@implementation NSToolbarItem {
    BOOL _userRemovable;
    BOOL _ignoreMinMaxSizes;
}

- (instancetype)initWithItemIdentifier:(NSString *)identifier {
    if ((self = [super init])) {
        _itemIdentifier = [identifier copy];
        _label = _paletteLabel = _title = @"";
        _tag = -1;
        _enabled = YES;
        _autovalidates = YES;
        _userRemovable = YES;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [self initWithItemIdentifier:[coder decodeObjectForKey:@"NSToolbarItemIdentifier"]])) {
        _label = [[coder decodeObjectForKey:@"NSToolbarItemLabel"] copy];
        _paletteLabel = [[coder decodeObjectForKey:@"NSToolbarItemPaletteLabel"] copy];
        _title = [[coder decodeObjectForKey:@"NSToolbarItemTitle"] copy];
        _toolTip = [[coder decodeObjectForKey:@"NSToolbarItemToolTip"] copy];
        _image = [coder decodeObjectForKey:@"NSToolbarItemImage"];
        _view = [coder decodeObjectForKey:@"NSToolbarItemView"];
        _target = [coder decodeObjectForKey:@"NSToolbarItemTarget"];
        NSString *action = [coder decodeObjectForKey:@"NSToolbarItemAction"];
        if (action.length) {
            _action = sel_registerName(action.UTF8String);
        }
        _tag = [coder decodeIntegerForKey:@"NSToolbarItemTag"];
        _enabled = [coder decodeBoolForKey:@"NSToolbarItemEnabled"];
        _autovalidates = [coder decodeBoolForKey:@"NSToolbarItemAutovalidates"];
        _bordered = [coder decodeBoolForKey:@"NSToolbarItemBordered"];
        _navigational = [coder decodeBoolForKey:@"NSToolbarItemNavigational"];
        _style = [coder decodeIntegerForKey:@"NSToolbarItemStyle"];
        _visibilityPriority = [coder decodeIntegerForKey:@"NSToolbarItemVisibilityPriority"];
        _minSize = [coder decodeCGSizeForKey:@"NSToolbarItemMinSize"];
        _maxSize = [coder decodeCGSizeForKey:@"NSToolbarItemMaxSize"];
        _ignoreMinMaxSizes = [coder decodeBoolForKey:@"NSToolbarItemIgnoreMinMaxSizes"];
        if ([coder containsValueForKey:@"NSToolbarIsUserRemovable"]) {
            _userRemovable = [coder decodeBoolForKey:@"NSToolbarIsUserRemovable"];
        }
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_itemIdentifier forKey:@"NSToolbarItemIdentifier"];
    [coder encodeObject:_label forKey:@"NSToolbarItemLabel"];
    [coder encodeObject:_paletteLabel forKey:@"NSToolbarItemPaletteLabel"];
    [coder encodeObject:_title forKey:@"NSToolbarItemTitle"];
    [coder encodeObject:_toolTip forKey:@"NSToolbarItemToolTip"];
    [coder encodeObject:_image forKey:@"NSToolbarItemImage"];
    [coder encodeObject:_view forKey:@"NSToolbarItemView"];
    [coder encodeConditionalObject:_target forKey:@"NSToolbarItemTarget"];
    NSString *action = _action ? [NSString stringWithUTF8String:sel_getName(_action)] : nil;
    [coder encodeObject:action forKey:@"NSToolbarItemAction"];
    [coder encodeInteger:_tag forKey:@"NSToolbarItemTag"];
    [coder encodeBool:_enabled forKey:@"NSToolbarItemEnabled"];
    [coder encodeBool:_autovalidates forKey:@"NSToolbarItemAutovalidates"];
    [coder encodeBool:_bordered forKey:@"NSToolbarItemBordered"];
    [coder encodeBool:_navigational forKey:@"NSToolbarItemNavigational"];
    [coder encodeInteger:_style forKey:@"NSToolbarItemStyle"];
    [coder encodeInteger:_visibilityPriority forKey:@"NSToolbarItemVisibilityPriority"];
    [coder encodeCGSize:_minSize forKey:@"NSToolbarItemMinSize"];
    [coder encodeCGSize:_maxSize forKey:@"NSToolbarItemMaxSize"];
    [coder encodeBool:_ignoreMinMaxSizes forKey:@"NSToolbarItemIgnoreMinMaxSizes"];
    [coder encodeBool:_userRemovable forKey:@"NSToolbarIsUserRemovable"];
}

@end

SWIPTERM_EXPORT
@interface NSSearchToolbarItem : NSToolbarItem
@end
@implementation NSSearchToolbarItem

+ (NSArray *)classFallbacksForKeyedArchiver {
    return @[ @"NSToolbarItem" ];
}

@end

SWIPTERM_EXPORT
@interface NSTouchBar : NSObject
@property(nonatomic, copy) NSArray *defaultItemIdentifiers;
@property(nonatomic, copy) NSSet *templateItems;
@end
@implementation NSTouchBar
@end

SWIPTERM_EXPORT
@interface NSTouchBarView : NSView
@end
@implementation NSTouchBarView
@end
