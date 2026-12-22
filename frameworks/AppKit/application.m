#import "appkit.h"

SWIPTERM_EXPORT
@interface NSApplication : NSResponder
@property(nonatomic, strong) NSAppearance *appearance;
@end

SWIPTERM_EXPORT NSApplication *NSApp;

@implementation NSApplication

+ (instancetype)sharedApplication {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ NSApp = [self new]; });
    return NSApp;
}

+ (NSInteger)_defaultUserInterfaceLayoutDirection {
    NSString *language = NSBundle.mainBundle.preferredLocalizations.firstObject;
    return language && [NSLocale characterDirectionForLanguage:language] == NSLocaleLanguageDirectionRightToLeft;
}

- (NSInteger)userInterfaceLayoutDirection {
    return [self.class _defaultUserInterfaceLayoutDirection];
}

- (NSAppearance *)effectiveAppearance {
    return _appearance ?: [NSAppearance _applicationAppearance];
}

- (void)orderFrontColorPanel:(id)sender {
}

@end

@class NSButtonCell, NSToolbar;

SWIPTERM_EXPORT
@interface NSWindow : NSResponder <NSCoding>
@property(nonatomic, weak, readonly) NSResponder *firstResponder;
@property(nonatomic, strong) NSButtonCell *defaultButtonCell;
@property(nonatomic, strong) NSToolbar *toolbar;
@property(nonatomic, strong) NSView *contentView;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *subtitle;
@property(nonatomic) NSUInteger styleMask;
@property(nonatomic) NSUInteger backingType;
@property(nonatomic, readonly) CGRect frame;
@end

@implementation NSWindow

- (instancetype)initWithContentRect:(CGRect)rect
                          styleMask:(NSUInteger)style
                            backing:(NSUInteger)backing
                              defer:(BOOL)defer {
    if ((self = [super init])) {
        _frame = rect;
        _styleMask = style;
        _backingType = backing;
        _firstResponder = self;
    }
    return self;
}

- (instancetype)init {
    return [self initWithContentRect:(CGRect) {} styleMask:0 backing:2 defer:YES];
}

- (BOOL)makeFirstResponder:(NSResponder *)responder {
    NSResponder *current = _firstResponder;
    responder = responder ?: self;
    if (current == responder) {
        return YES;
    }
    if (current && ![current resignFirstResponder]) {
        return NO;
    }
    _firstResponder = responder;
    if (![responder becomeFirstResponder]) {
        _firstResponder = self;
        [self becomeFirstResponder];
    }
    return YES;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    [NSException raise:@"NSInvalidArgumentException"
                format:@"%s does not support unarchiving", class_getName(self.class)];
    return nil;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [NSException raise:@"NSInvalidArgumentException" format:@"%@ does not support archiving", self];
}

@end

SWIPTERM_EXPORT
@interface NSWindowTemplate : NSObject <NSCoding>
@property(nonatomic, copy) NSString *className;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *subtitle;
@property(nonatomic, copy) NSString *userInterfaceItemIdentifier;
@property(nonatomic, copy) NSString *frameAutosaveName;
@property(nonatomic, strong) NSToolbar *toolbar;
@property(nonatomic) NSUInteger styleMask;
@property(nonatomic) NSUInteger backingType;
@property(nonatomic, getter=isRestorable) BOOL restorable;
@end

@implementation NSWindowTemplate {
    CGRect _windowRect;
    CGRect _screenRect;
    uint32_t _flags;
    NSView *_view;
    NSWindow *_window;
}

- (instancetype)init {
    if ((self = [super init])) {
        _backingType = 2;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [self init])) {
        _className = [coder decodeObjectForKey:@"NSWindowClass"];
        _title = [coder decodeObjectForKey:@"NSWindowTitle"];
        _subtitle = [coder decodeObjectForKey:@"NSWindowSubtitle"];
        _userInterfaceItemIdentifier = [coder decodeObjectForKey:@"NSUserInterfaceItemIdentifier"];
        _frameAutosaveName = [coder decodeObjectForKey:@"NSFrameAutosaveName"];
        _toolbar = [coder decodeObjectForKey:@"NSViewClass"];
        _view = [coder decodeObjectForKey:@"NSWindowView"];
        _styleMask = [coder decodeIntegerForKey:@"NSWindowStyleMask"];
        if ([coder containsValueForKey:@"NSWindowBacking"]) {
            _backingType = [coder decodeIntegerForKey:@"NSWindowBacking"];
        }
        _restorable = [coder decodeBoolForKey:@"NSWindowIsRestorable"];
        _flags = [coder decodeInt32ForKey:@"NSWTFlags"];
        _windowRect = [coder decodeCGRectForKey:@"NSWindowRect"];
        _screenRect = [coder decodeCGRectForKey:@"NSScreenRect"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_className forKey:@"NSWindowClass"];
    [coder encodeObject:_title forKey:@"NSWindowTitle"];
    [coder encodeObject:_subtitle forKey:@"NSWindowSubtitle"];
    [coder encodeObject:_userInterfaceItemIdentifier forKey:@"NSUserInterfaceItemIdentifier"];
    if (_frameAutosaveName) {
        [coder encodeObject:_frameAutosaveName forKey:@"NSFrameAutosaveName"];
    }
    [coder encodeObject:_toolbar forKey:@"NSViewClass"];
    [coder encodeObject:_view forKey:@"NSWindowView"];
    [coder encodeInteger:_styleMask forKey:@"NSWindowStyleMask"];
    [coder encodeInteger:_backingType forKey:@"NSWindowBacking"];
    [coder encodeBool:_restorable forKey:@"NSWindowIsRestorable"];
    [coder encodeInt32:_flags forKey:@"NSWTFlags"];
    [coder encodeCGRect:_windowRect forKey:@"NSWindowRect"];
    [coder encodeCGRect:_screenRect forKey:@"NSScreenRect"];
}

- (Class)windowClassForNibInstantiate {
    Class cls = _className.length ? objc_lookUpClass(_className.UTF8String) : Nil;
    return [cls isSubclassOfClass:NSWindow.class] ? cls : NSWindow.class;
}

- (NSWindow *)nibInstantiate {
    if (!_window) {
        Class cls = [self windowClassForNibInstantiate];
        _window = [[cls alloc] initWithContentRect:_windowRect
                                         styleMask:_styleMask
                                           backing:_backingType
                                             defer:(_flags & 0x20000000) != 0];
        _window.title = _title;
        _window.subtitle = _subtitle;
        _window.identifier = _userInterfaceItemIdentifier;
        _window.contentView = _view;
        _window.toolbar = _toolbar;
    }
    return _window;
}

@end
