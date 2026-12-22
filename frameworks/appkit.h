#pragma once

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "swipterm.h"

@interface NSCoder (UIGeometry)
- (CGRect)decodeCGRectForKey:(NSString *)key;
- (CGSize)decodeCGSizeForKey:(NSString *)key;
- (void)encodeCGRect:(CGRect)value forKey:(NSString *)key;
- (void)encodeCGSize:(CGSize)value forKey:(NSString *)key;
@end

SWIPTERM_EXPORT
@interface NSAppearance : NSObject <NSCopying, NSSecureCoding>
@property(nonatomic, readonly, copy) NSString *name;
+ (instancetype)appearanceNamed:(NSString *)name;
+ (instancetype)_applicationAppearance;
+ (instancetype)currentDrawingAppearance;
@end

SWIPTERM_EXPORT
@interface NSResponder : NSObject
- (BOOL)acceptsFirstResponder;
- (BOOL)becomeFirstResponder;
- (BOOL)resignFirstResponder;
@end

SWIPTERM_EXPORT
@interface NSView : NSResponder <NSCoding>
- (instancetype)initWithFrame:(CGRect)frame;
@property(nonatomic) CGRect frame;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, getter=isHidden) BOOL hidden;
@property(nonatomic) BOOL autoresizesSubviews;
@property(nonatomic) NSUInteger autoresizingMask;
@property(nonatomic) BOOL wantsBestResolutionOpenGLSurface;
@property(nonatomic, strong) id touchBar;
@property(nonatomic, weak) NSView *superview;
@property(nonatomic, copy) NSArray<NSView *> *subviews;
@end

SWIPTERM_EXPORT
@interface NSControl : NSView
@property(nonatomic, weak) id target;
@property(nonatomic) SEL action;
@property(nonatomic) NSInteger tag;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic, getter=isContinuous) BOOL continuous;
@property(nonatomic) BOOL refusesFirstResponder;
@property(nonatomic) BOOL ignoresMultiClick;
@property(nonatomic) BOOL allowsExpansionToolTips;
@property(nonatomic) BOOL usesSingleLineMode;
@property(nonatomic) NSUInteger controlSize;
@property(nonatomic) NSUInteger lineBreakMode;
@property(nonatomic) NSInteger alignment;
@property(nonatomic) NSInteger baseWritingDirection;
@property(nonatomic, copy) id objectValue;
@property(nonatomic, strong) NSFormatter *formatter;
@property(nonatomic, strong) id font;
- (NSInteger)sendActionOn:(NSUInteger)mask;
@end

SWIPTERM_EXPORT
@interface NSCell : NSObject
@property(nonatomic) BOOL allowsEditingTextAttributes;
@property(nonatomic, copy) id objectValue;
@property(nonatomic, copy) NSString *stringValue;
@property(nonatomic, copy) NSAttributedString *attributedStringValue;
@end
