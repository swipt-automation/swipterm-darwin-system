#import "appkit.h"
#import <mach-o/dyld.h>

SWIPTERM_EXPORT
@interface NSTableView : NSControl
@property(nonatomic) CGFloat rowHeight;
@property(nonatomic) NSInteger selectionHighlightStyle;
@end

@implementation NSTableView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _rowHeight = 17;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        _rowHeight = [coder containsValueForKey:@"NSRowHeight"] ? [coder decodeFloatForKey:@"NSRowHeight"] : 17;
        _selectionHighlightStyle = [coder decodeIntegerForKey:@"NSTableViewSelectionHighlightStyle"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeFloat:_rowHeight forKey:@"NSRowHeight"];
    [coder encodeInteger:_selectionHighlightStyle forKey:@"NSTableViewSelectionHighlightStyle"];
}

- (void)_forgetBeingASourceList {
    _selectionHighlightStyle = 0;
}

- (void)_readPersistentTableColumns {
}

- (void)_writePersistentTableColumns {
}

- (void)viewWillDraw {
}

@end

SWIPTERM_EXPORT
@interface NSSplitView : NSView
@property(nonatomic, getter=isVertical) BOOL vertical;
@property(nonatomic) NSInteger dividerStyle;
@end

@implementation NSSplitView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _dividerStyle = 1;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        _vertical = [coder decodeBoolForKey:@"NSIsVertical"];
        _dividerStyle =
            [coder containsValueForKey:@"NSDividerStyle"] ? [coder decodeIntegerForKey:@"NSDividerStyle"] : 1;
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeBool:_vertical forKey:@"NSIsVertical"];
    [coder encodeInteger:_dividerStyle forKey:@"NSDividerStyle"];
}

- (void)_autosaveSubviewLayoutIfNecessary {
}

- (void)drawRect:(CGRect)dirtyRect {
}

- (BOOL)isOpaque {
    return NO;
}

@end

SWIPTERM_EXPORT
@interface NSRuleEditor : NSControl
@property(nonatomic, weak) id delegate;
@property(nonatomic) NSUInteger nestingMode;
@property(nonatomic, getter=isEditable) BOOL editable;
@end

@implementation NSRuleEditor

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _nestingMode = 2;
        _editable = YES;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        _delegate = [coder decodeObjectForKey:@"NSRuleEditorDelegate"];
        _nestingMode = [coder containsValueForKey:@"NSRuleEditorNestingMode"]
                           ? [coder decodeIntegerForKey:@"NSRuleEditorNestingMode"]
                           : 2;
        _editable =
            ![coder containsValueForKey:@"NSRuleEditorEditable"] || [coder decodeBoolForKey:@"NSRuleEditorEditable"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeConditionalObject:_delegate forKey:@"NSRuleEditorDelegate"];
    [coder encodeInteger:_nestingMode forKey:@"NSRuleEditorNestingMode"];
    [coder encodeBool:_editable forKey:@"NSRuleEditorEditable"];
}

@end

SWIPTERM_EXPORT
@interface NSPredicateEditor : NSRuleEditor
@end

@implementation NSPredicateEditor

- (BOOL)_forceUseDelegate {
    return NO;
}

@end

// Interface Builder walks +superclass to the AppKit view root when it registers view integrators.
static Class view_superclass(Class cls, SEL) {
    Class parent = class_getSuperclass(cls);
    return parent == objc_lookUpClass("UIView") || parent == objc_lookUpClass("WAKView") ? NSView.class : parent;
}

static void install_view_routes(const struct mach_header *, intptr_t) {
    const char *names[] = {"WKWebView", "WebView", "PDFView", "PDFThumbnailView"};
    for (size_t i = 0; i < sizeof(names) / sizeof(*names); i++) {
        Class cls = objc_lookUpClass(names[i]);
        if (cls && class_getSuperclass(cls) != view_superclass(cls, @selector(superclass))) {
            swipterm_objc_route(object_getClass(cls), @selector(superclass), (IMP)view_superclass);
        }
    }
}

__attribute__((constructor)) static void install_view_integrators(void) {
    _dyld_register_func_for_add_image(install_view_routes);
}

SWIPTERM_EXPORT
@interface NSBox : NSView
@property(nonatomic) NSUInteger borderType;
@property(nonatomic) NSUInteger boxType;
@property(nonatomic, strong) id titleCell;
@end
@implementation NSBox

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        _borderType = [coder decodeIntegerForKey:@"NSBox borderType"];
        _boxType = [coder decodeIntegerForKey:@"NSBox boxType"];
        _titleCell = [coder decodeObjectForKey:@"NSTitleCell"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeInteger:_borderType forKey:@"NSBox borderType"];
    [coder encodeInteger:_boxType forKey:@"NSBox boxType"];
    if (_titleCell) {
        [coder encodeObject:_titleCell forKey:@"NSTitleCell"];
    }
}

@end

SWIPTERM_EXPORT
@interface NSVisualEffectView : NSView
@property(nonatomic) NSInteger material;
@property(nonatomic) NSInteger blendingMode;
@property(nonatomic) NSInteger state;
@end
@implementation NSVisualEffectView

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        _material = [coder decodeIntegerForKey:@"NSMaterial"];
        _blendingMode = [coder decodeIntegerForKey:@"NSBlendingMode"];
        _state = [coder decodeIntegerForKey:@"NSState"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeInteger:_material forKey:@"NSMaterial"];
    [coder encodeInteger:_blendingMode forKey:@"NSBlendingMode"];
    [coder encodeInteger:_state forKey:@"NSState"];
}

@end

SWIPTERM_EXPORT
@interface NSText : NSView
@property(nonatomic, copy) NSString *string;
@end
@implementation NSText
@end

SWIPTERM_EXPORT
@interface NSTextView : NSText
@end
@implementation NSTextView

- (id)replacementObjectForKeyedArchiver:(NSKeyedArchiver *)coder {
    return self;
}

@end
