#import "color.h"

// MARK: - Context

@implementation NSGraphicsContext {
    BOOL _shouldAntialias;
}

static NSString *const current_key = @"NSCurrentGraphicsContext";
static NSString *const stack_key = @"NSGraphicsContextStack";

+ (instancetype)graphicsContextWithCGContext:(CGContextRef)context flipped:(BOOL)flipped {
    if (!context) {
        return nil;
    }
    NSGraphicsContext *result = [self new];
    result->_CGContext = CGContextRetain(context);
    result->_flipped = flipped;
    result->_shouldAntialias = YES;
    return result;
}

+ (instancetype)graphicsContextWithGraphicsPort:(void *)port flipped:(BOOL)flipped {
    return [self graphicsContextWithCGContext:port flipped:flipped];
}

- (void)dealloc {
    CGContextRelease(_CGContext);
}

+ (NSGraphicsContext *)currentContext {
    return NSThread.currentThread.threadDictionary[current_key];
}

+ (void)setCurrentContext:(NSGraphicsContext *)context {
    NSThread.currentThread.threadDictionary[current_key] = context;
}

+ (BOOL)currentContextDrawingToScreen {
    return [self.currentContext isDrawingToScreen];
}

+ (void)saveGraphicsState {
    NSMutableDictionary *state = NSThread.currentThread.threadDictionary;
    NSMutableArray *stack = state[stack_key];
    if (!stack) {
        state[stack_key] = stack = [NSMutableArray new];
    }
    NSGraphicsContext *context = self.currentContext;
    [context saveGraphicsState];
    [stack addObject:context ?: (id)NSNull.null];
}

+ (void)restoreGraphicsState {
    NSMutableArray *stack = NSThread.currentThread.threadDictionary[stack_key];
    if (stack.count == 0) {
        return;
    }
    NSGraphicsContext *context = stack.lastObject;
    [stack removeLastObject];
    self.currentContext = (id)context == NSNull.null ? nil : context;
    [self.currentContext restoreGraphicsState];
}

- (void *)graphicsPort {
    return _CGContext;
}

- (BOOL)isDrawingToScreen {
    return NO;
}

- (void)saveGraphicsState {
    CGContextSaveGState(_CGContext);
}

- (void)restoreGraphicsState {
    CGContextRestoreGState(_CGContext);
}

- (void)flushGraphics {
    CGContextFlush(_CGContext);
}

- (BOOL)shouldAntialias {
    return _shouldAntialias;
}

- (void)setShouldAntialias:(BOOL)value {
    _shouldAntialias = value;
    CGContextSetShouldAntialias(_CGContext, value);
}

- (NSUInteger)imageInterpolation {
    return CGContextGetInterpolationQuality(_CGContext);
}

- (void)setImageInterpolation:(NSUInteger)value {
    CGContextSetInterpolationQuality(_CGContext, (CGInterpolationQuality)value);
}

@end

// MARK: - Rectangles

// The order of NSCompositingOperation, whose operations after NSCompositingOperationPlusLighter are those of
// CGBlendMode from kCGBlendModeMultiply on.
static CGBlendMode blend_mode(NSUInteger operation) {
    static const CGBlendMode modes[] = {
        kCGBlendModeClear,           kCGBlendModeCopy,          kCGBlendModeNormal,
        kCGBlendModeSourceIn,        kCGBlendModeSourceOut,     kCGBlendModeSourceAtop,
        kCGBlendModeDestinationOver, kCGBlendModeDestinationIn, kCGBlendModeDestinationOut,
        kCGBlendModeDestinationAtop, kCGBlendModeXOR,           kCGBlendModePlusDarker,
        kCGBlendModeNormal,          kCGBlendModePlusLighter,
    };
    size_t count = sizeof(modes) / sizeof(modes[0]);
    return operation < count ? modes[operation] : (CGBlendMode)(kCGBlendModeMultiply + (operation - count));
}

SWIPTERM_EXPORT void NSRectFillListUsingOperation(const CGRect *rects, NSInteger count, NSUInteger operation) {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    CGContextSetBlendMode(context, blend_mode(operation));
    CGContextFillRects(context, rects, (size_t)count);
    CGContextRestoreGState(context);
}

SWIPTERM_EXPORT void NSRectFillList(const CGRect *rects, NSInteger count) {
    NSRectFillListUsingOperation(rects, count, 1);
}

SWIPTERM_EXPORT void NSRectFillUsingOperation(CGRect rect, NSUInteger operation) {
    NSRectFillListUsingOperation(&rect, 1, operation);
}

SWIPTERM_EXPORT void NSRectFill(CGRect rect) {
    NSRectFillListUsingOperation(&rect, 1, 1);
}

SWIPTERM_EXPORT void NSRectFillListWithColorsUsingOperation(const CGRect *rects,
                                                            NSColor *const __unsafe_unretained *colors, NSInteger count,
                                                            NSUInteger operation) {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    CGContextSetBlendMode(context, blend_mode(operation));
    for (NSInteger index = 0; index < count; ++index) {
        CGContextSetFillColorWithColor(context, colors[index].CGColor);
        CGContextFillRect(context, rects[index]);
    }
    CGContextRestoreGState(context);
}

SWIPTERM_EXPORT void NSRectFillListWithColors(const CGRect *rects, NSColor *const __unsafe_unretained *colors,
                                              NSInteger count) {
    NSRectFillListWithColorsUsingOperation(rects, colors, count, 1);
}

SWIPTERM_EXPORT void NSFrameRectWithWidthUsingOperation(CGRect rect, CGFloat width, NSUInteger operation) {
    CGRect inner = CGRectInset(rect, width, width);
    CGFloat height = CGRectGetHeight(inner);
    CGRect edges[] = {
        {rect.origin, {CGRectGetWidth(rect), width}},
        {{CGRectGetMinX(rect), CGRectGetMaxY(inner)}, {CGRectGetWidth(rect), width}},
        {{CGRectGetMinX(rect), CGRectGetMinY(inner)}, {width, height}},
        {{CGRectGetMaxX(inner), CGRectGetMinY(inner)}, {width, height}},
    };
    NSRectFillListUsingOperation(edges, 4, operation);
}

SWIPTERM_EXPORT void NSFrameRectWithWidth(CGRect rect, CGFloat width) {
    NSFrameRectWithWidthUsingOperation(rect, width, 1);
}

SWIPTERM_EXPORT void NSFrameRect(CGRect rect) {
    NSFrameRectWithWidth(rect, 1);
}

SWIPTERM_EXPORT void NSRectClipList(const CGRect *rects, NSInteger count) {
    CGContextClipToRects(NSGraphicsContext.currentContext.CGContext, rects, (size_t)count);
}

SWIPTERM_EXPORT void NSRectClip(CGRect rect) {
    NSRectClipList(&rect, 1);
}
