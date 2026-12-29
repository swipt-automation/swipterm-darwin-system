#import "appkit.h"

SWIPTERM_EXPORT
@interface IKImageBrowserView : NSView
@property(nonatomic, weak) id delegate;
@property(nonatomic, weak) id dataSource;
@property(nonatomic, weak) id draggingDestinationDelegate;
@end

@implementation IKImageBrowserView
@end

SWIPTERM_EXPORT
@interface IKImageView : NSView
@property(nonatomic, copy) NSString *currentToolMode;
@end

@implementation IKImageView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _currentToolMode = @"IKToolModeNone";
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        _currentToolMode = [coder decodeObjectForKey:@"currentToolMode"];
        [self _didInitWithCoder];
    }
    return self;
}

- (void)_didInitWithCoder {
    if (!_currentToolMode) {
        _currentToolMode = @"IKToolModeNone";
    }
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeObject:_currentToolMode forKey:@"currentToolMode"];
}

@end

SWIPTERM_EXPORT
@interface IKScannerDeviceView : NSView
@property(nonatomic) NSInteger mode;
@end

@implementation IKScannerDeviceView

- (void)commonInit {
    _mode = -1;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self commonInit];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        [self commonInit];
    }
    return self;
}

@end
