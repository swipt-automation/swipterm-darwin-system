#import "appkit.h"

enum : uint32_t {
    view_autoresizing_mask = 0x3f,
    view_autoresizes_subviews = 0x100,
    view_hidden = 0x80000000,
};

extern NSString *const NSViewFrameDidChangeNotification;
extern NSString *const NSViewBoundsDidChangeNotification;

@interface _NSViewNotification : NSNotification
@property(nonatomic, strong) id object;
@end

@implementation _NSViewNotification {
    NSString *_name;
    NSDictionary *_userInfo;
}
@synthesize object = _object;

// NSNotification is an abstract class cluster. Its designated initializer raises on subclasses.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"

- (instancetype)initWithName:(NSString *)name object:(id)object userInfo:(NSDictionary *)info {
    _name = name.copy;
    _object = object;
    _userInfo = info.copy;
    return self;
}

#pragma clang diagnostic pop

- (NSString *)name {
    return _name;
}

- (NSDictionary *)userInfo {
    return _userInfo;
}

@end

@interface NSView ()
@property(nonatomic) BOOL postsFrameChangedNotifications;
@property(nonatomic) BOOL postsBoundsChangedNotifications;
@property(nonatomic) CGRect bounds;
@property(nonatomic) CGFloat frameRotation;
@property(nonatomic) CGFloat alphaValue;
@property(nonatomic) NSUInteger focusRingType;
@property(nonatomic) BOOL wantsLayer;
@property(nonatomic) BOOL needsLayout;
@property(nonatomic) BOOL needsDisplay;
@property(nonatomic, strong) id appearance;
@property(nonatomic, strong) id layer;
@property(nonatomic, strong) id shadow;
@property(nonatomic, strong) id compositingFilter;
@property(nonatomic, copy) NSArray *backgroundFilters;
@property(nonatomic, copy) NSArray *contentFilters;
@property(nonatomic, copy) NSDictionary *animations;
@end

@implementation NSView {
    struct {
        float horizontal, vertical;
        BOOL specified;
    } _compressionPriorities, _huggingPriorities;

    BOOL _customBounds;
    BOOL _pendingFrameChange;
    BOOL _pendingBoundsChange;
    BOOL _integralLayout;
    BOOL _compactMetrics;
    CGRect _dirtyRect;
    uint32_t _otherViewFlags;
}

- (void)initializeView {
    _alphaValue = 1;
    _postsFrameChangedNotifications = YES;
    _postsBoundsChangedNotifications = YES;
    _needsLayout = YES;
    _subviews = @[];
    _backgroundFilters = @[];
    _contentFilters = @[];
    _animations = @{};
    _dirtyRect = CGRectNull;
    _huggingPriorities.horizontal = _huggingPriorities.vertical = 250;
    _compressionPriorities.horizontal = _compressionPriorities.vertical = 750;
}

- (instancetype)init {
    return [self initWithFrame:(CGRect){}];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super init])) {
        [self initializeView];
        _frame = frame;
        _bounds.size = frame.size;
        _autoresizesSubviews = YES;
        _wantsBestResolutionOpenGLSurface = YES;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        [self initializeView];
        if ([coder containsValueForKey:@"NSFrame"]) {
            _frame = [coder decodeCGRectForKey:@"NSFrame"];
        } else {
            _frame.size = [coder decodeCGSizeForKey:@"NSFrameSize"];
        }
        _bounds.size = _frame.size;
        if ([coder containsValueForKey:@"NSBounds"]) {
            _bounds = [coder decodeCGRectForKey:@"NSBounds"];
            _customBounds = YES;
        }
        uint32_t flags = [coder decodeInt32ForKey:@"NSvFlags"];
        _otherViewFlags = flags & ~(view_autoresizing_mask | view_autoresizes_subviews | view_hidden);
        _autoresizingMask = flags & view_autoresizing_mask;
        _autoresizesSubviews = (flags & view_autoresizes_subviews) != 0;
        _hidden = (flags & view_hidden) != 0;
        _wantsBestResolutionOpenGLSurface = [coder decodeBoolForKey:@"NSViewWantsBestResolutionOpenGLSurface"];
        _touchBar = [coder decodeObjectForKey:@"NSNibTouchBar"];
        _identifier = [coder decodeObjectForKey:@"NSReuseIdentifierKey"];
        if ([coder containsValueForKey:@"NSHuggingPriority"]) {
            [self _setContentHuggingPriorities:[coder decodeCGSizeForKey:@"NSHuggingPriority"]];
        }
        if ([coder containsValueForKey:@"NSAntiCompressionPriority"]) {
            [self _setContentCompressionResistancePriorities:[coder decodeCGSizeForKey:@"NSAntiCompressionPriority"]];
        }
        _subviews = [[coder decodeObjectForKey:@"NSSubviews"] copy] ?: @[];
        for (NSView *child in _subviews) {
            child.superview = self;
        }
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    if (_frame.origin.x == 0 && _frame.origin.y == 0) {
        [coder encodeCGSize:_frame.size forKey:@"NSFrameSize"];
    } else {
        [coder encodeCGRect:_frame forKey:@"NSFrame"];
    }
    if (_customBounds) {
        [coder encodeCGRect:_bounds forKey:@"NSBounds"];
    }
    uint32_t flags = _otherViewFlags | (_autoresizingMask & view_autoresizing_mask) |
                     (_autoresizesSubviews ? view_autoresizes_subviews : 0) | (_hidden ? view_hidden : 0);
    [coder encodeInt32:flags forKey:@"NSvFlags"];
    [coder encodeBool:_wantsBestResolutionOpenGLSurface forKey:@"NSViewWantsBestResolutionOpenGLSurface"];
    [coder encodeObject:_touchBar forKey:@"NSNibTouchBar"];
    if (_identifier) {
        [coder encodeObject:_identifier forKey:@"NSReuseIdentifierKey"];
    }
    // AppKit distinguishes an explicitly set default from an unspecified priority.
    if (_huggingPriorities.specified) {
        [coder encodeCGSize:CGSizeMake(_huggingPriorities.horizontal, _huggingPriorities.vertical)
                     forKey:@"NSHuggingPriority"];
    }
    if (_compressionPriorities.specified) {
        [coder encodeCGSize:CGSizeMake(_compressionPriorities.horizontal, _compressionPriorities.vertical)
                     forKey:@"NSAntiCompressionPriority"];
    }
    if (_subviews.count) {
        [coder encodeObject:_subviews forKey:@"NSSubviews"];
    }
    if (_superview) {
        [coder encodeConditionalObject:_superview forKey:@"NSSuperview"];
    }
    [coder encodeConditionalObject:_superview forKey:@"NSNextResponder"];
}

- (void)_postFrameChangeNotification {
    _pendingFrameChange = !_postsFrameChangedNotifications;
    if (_pendingFrameChange) {
        return;
    }
    // Main-thread posts reuse the notice unless an observer is already handling it.
    static _NSViewNotification *cached;
    BOOL main = NSThread.isMainThread;
    _NSViewNotification *note = main ? cached : nil;
    if (!note || note.object) {
        note = [[_NSViewNotification alloc] initWithName:NSViewFrameDidChangeNotification object:nil userInfo:nil];
        if (main && !cached) {
            cached = note;
        }
    }
    note.object = self;
    @try {
        [NSNotificationCenter.defaultCenter postNotification:note];
    } @finally {
        note.object = nil;
    }
}

- (void)_postBoundsChangeNotification {
    _pendingBoundsChange = !_postsBoundsChangedNotifications;
    if (!_pendingBoundsChange) {
        [NSNotificationCenter.defaultCenter postNotificationName:NSViewBoundsDidChangeNotification object:self];
    }
}

- (void)setPostsFrameChangedNotifications:(BOOL)enabled {
    _postsFrameChangedNotifications = enabled;
    if (enabled && _pendingFrameChange) {
        [self _postFrameChangeNotification];
    }
}

- (void)setPostsBoundsChangedNotifications:(BOOL)enabled {
    _postsBoundsChangedNotifications = enabled;
    if (enabled && _pendingBoundsChange) {
        [self _postBoundsChangeNotification];
    }
}

- (void)setBounds:(CGRect)bounds {
    BOOL changed = !CGRectEqualToRect(_bounds, bounds);
    _bounds = bounds;
    _customBounds = YES;
    _needsLayout = YES;
    if (changed) {
        [self _postBoundsChangeNotification];
    }
}

- (void)setFrame:(CGRect)frame {
    BOOL changed = !CGRectEqualToRect(_frame, frame);
    if (!_customBounds) {
        _bounds.size = frame.size;
    }
    _frame = frame;
    _needsLayout = YES;
    if (changed) {
        [self _postFrameChangeNotification];
    }
}

- (void)setFrameOrigin:(CGPoint)origin {
    self.frame = (CGRect){origin, _frame.size};
}

- (void)setFrameSize:(CGSize)size {
    self.frame = (CGRect){_frame.origin, size};
}

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)isFlipped {
    return NO;
}

- (id)window {
    return _superview.window;
}

- (void)viewWillMoveToSuperview:(NSView *)view {
}

- (void)viewDidMoveToSuperview {
}

- (void)willRemoveSubview:(NSView *)view {
}

- (void)didAddSubview:(NSView *)view {
}

- (void)setSubviews:(NSArray<NSView *> *)views {
    NSArray *children = [views copy] ?: @[];
    for (NSView *child in children) {
        for (NSView *ancestor = self; ancestor; ancestor = ancestor.superview) {
            if (child == ancestor) {
                [NSException raise:NSInvalidArgumentException format:@"Circular view hierarchy"];
            }
        }
    }
    NSArray *old = _subviews;
    for (NSView *child in old) {
        if ([children indexOfObjectIdenticalTo:child] != NSNotFound) {
            continue;
        }
        [self willRemoveSubview:child];
        [child viewWillMoveToSuperview:nil];
        child.superview = nil;
        [child viewDidMoveToSuperview];
    }
    for (NSView *child in children) {
        if (child.superview == self) {
            continue;
        }
        [child removeFromSuperview];
        [child viewWillMoveToSuperview:self];
        child.superview = self;
    }
    _subviews = children;
    for (NSView *child in children) {
        if ([old indexOfObjectIdenticalTo:child] != NSNotFound) {
            continue;
        }
        [child viewDidMoveToSuperview];
        [self didAddSubview:child];
    }
    _needsLayout = YES;
}

- (void)addSubview:(NSView *)view {
    if (view.superview == self) {
        [view removeFromSuperview];
    }
    self.subviews = [_subviews arrayByAddingObject:view];
}

- (void)removeFromSuperview {
    NSView *parent = _superview;
    if (!parent) {
        return;
    }
    NSMutableArray *siblings = [parent.subviews mutableCopy];
    [siblings removeObjectIdenticalTo:self];
    parent.subviews = siblings;
}

- (CGAffineTransform)transformToBase {
    CGAffineTransform result = CGAffineTransformIdentity;
    for (NSView *child = self; child; child = child.superview) {
        CGRect f = child.frame, b = child.bounds;
        BOOL flip = child.isFlipped != child.superview.isFlipped;
        CGFloat x = b.size.width ? f.size.width / b.size.width : 1;
        CGFloat y = b.size.height ? f.size.height / b.size.height : 1;
        CGAffineTransform t = CGAffineTransformMakeTranslation(f.origin.x, f.origin.y);
        if (child.frameRotation) {
            t = CGAffineTransformRotate(t, child.frameRotation * M_PI / 180);
        }
        if (flip) {
            t = CGAffineTransformTranslate(t, 0, f.size.height);
        }
        t = CGAffineTransformScale(t, x, flip ? -y : y);
        t = CGAffineTransformTranslate(t, -b.origin.x, -b.origin.y);
        result = CGAffineTransformConcat(result, t);
    }
    return result;
}

static CGAffineTransform transform_between(NSView *source, NSView *target) {
    CGAffineTransform t = source ? source.transformToBase : CGAffineTransformIdentity;
    if (target) {
        t = CGAffineTransformConcat(t, CGAffineTransformInvert(target.transformToBase));
    }
    return t;
}

- (CGPoint)convertPoint:(CGPoint)point fromView:(NSView *)view {
    return CGPointApplyAffineTransform(point, transform_between(view, self));
}

- (CGPoint)convertPoint:(CGPoint)point toView:(NSView *)view {
    return CGPointApplyAffineTransform(point, transform_between(self, view));
}

- (CGRect)convertRect:(CGRect)rect fromView:(NSView *)view {
    return CGRectApplyAffineTransform(rect, transform_between(view, self));
}

- (CGRect)convertRect:(CGRect)rect toView:(NSView *)view {
    return CGRectApplyAffineTransform(rect, transform_between(self, view));
}

- (CGSize)convertSize:(CGSize)size fromView:(NSView *)view {
    return [self convertRect:(CGRect){CGPointZero, size} fromView:view].size;
}

- (CGSize)convertSize:(CGSize)size toView:(NSView *)view {
    return [self convertRect:(CGRect){CGPointZero, size} toView:view].size;
}

- (void)setNeedsDisplay:(BOOL)flag {
    _needsDisplay = flag;
    _dirtyRect = flag ? _bounds : CGRectNull;
}

- (void)setNeedsDisplayInRect:(CGRect)rect {
    _dirtyRect = CGRectUnion(_dirtyRect, CGRectIntersection(_bounds, rect));
    _needsDisplay = !CGRectIsNull(_dirtyRect);
}

- (void)_setHidden:(BOOL)hidden setNeedsDisplay:(BOOL)display {
    _hidden = hidden;
    if (display) {
        [self setNeedsDisplay:YES];
    }
}

- (void)setHidden:(BOOL)hidden {
    [self _setHidden:hidden setNeedsDisplay:YES];
}

- (void)_invalidateEngineHostingPreferredSizeConstraints {
    _needsLayout = YES;
}

- (void)_nsib_setUsesPointIntegralizationForLayout:(BOOL)flag {
    _integralLayout = flag;
}

- (void)_setRequiresCompactControlMetrics:(BOOL)flag {
    _compactMetrics = flag;
}

- (void)_setContentHuggingPriorities:(CGSize)values {
    _huggingPriorities.specified = YES;
    _huggingPriorities.horizontal = values.width;
    _huggingPriorities.vertical = values.height;
}

- (void)_setContentCompressionResistancePriorities:(CGSize)values {
    _compressionPriorities.specified = YES;
    _compressionPriorities.horizontal = values.width;
    _compressionPriorities.vertical = values.height;
}

/* Adapted from GNUstep gui, Source/NSView.m.
   Copyright (C) 1996 Free Software Foundation, Inc.
   SPDX-License-Identifier: LGPL-2.0-or-later */
- (float)contentCompressionResistancePriorityForOrientation:(NSInteger)orientation {
    if (orientation == 0) {
        return _compressionPriorities.horizontal;
    } else {
        return _compressionPriorities.vertical;
    }
}

- (void)setContentCompressionResistancePriority:(float)priority forOrientation:(NSInteger)orientation {
    _compressionPriorities.specified = YES;
    if (orientation == 0) {
        _compressionPriorities.horizontal = priority;
    } else {
        _compressionPriorities.vertical = priority;
    }
}

- (float)contentHuggingPriorityForOrientation:(NSInteger)orientation {
    if (orientation == 0) {
        return _huggingPriorities.horizontal;
    } else {
        return _huggingPriorities.vertical;
    }
}

- (void)setContentHuggingPriority:(float)priority forOrientation:(NSInteger)orientation {
    _huggingPriorities.specified = YES;
    if (orientation == 0) {
        _huggingPriorities.horizontal = priority;
    } else {
        _huggingPriorities.vertical = priority;
    }
}

@end
