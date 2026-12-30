#pragma once

#import "appkit.h"

SWIPTERM_EXPORT
@interface NSColorSpace : NSObject <NSSecureCoding, NSCopying>
@property(nonatomic, readonly) CGColorSpaceRef CGColorSpace;
@property(nonatomic, readonly) NSInteger numberOfColorComponents;
@property(nonatomic, readonly) int identifier;
@property(nonatomic, readonly) NSInteger colorSpaceModel;
@property(nonatomic, readonly, copy) NSString *localizedName;
@property(nonatomic, readonly, copy) NSData *ICCProfileData;
@property(class, nonatomic, readonly) NSColorSpace *sRGBColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *extendedSRGBColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *displayP3ColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *adobeRGB1998ColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *genericRGBColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *genericGrayColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *genericCMYKColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *genericGamma22GrayColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *extendedGenericGamma22GrayColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *deviceRGBColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *deviceGrayColorSpace;
@property(class, nonatomic, readonly) NSColorSpace *deviceCMYKColorSpace;
+ (instancetype)specialColorSpaceWithID:(int)identifier;
- (instancetype)initWithCGColorSpace:(CGColorSpaceRef)space;
@end

@interface NSColor : NSObject
@end

@interface NSColor (AppKitColors) <NSSecureCoding, NSCopying>
@property(nonatomic, readonly) CGColorRef CGColor;
@property(nonatomic, readonly) NSColorSpace *colorSpace;
@property(nonatomic, readonly) NSString *colorSpaceName;
@property(nonatomic, readonly) NSInteger numberOfComponents;
@property(nonatomic, readonly) NSInteger type;
@property(nonatomic, readonly) CGFloat alphaComponent;
@property(class, nonatomic, readonly) NSColor *blackColor;
@property(class, nonatomic, readonly) NSColor *whiteColor;
+ (NSColor *)colorWithColorSpace:(NSColorSpace *)space components:(const CGFloat *)values count:(NSInteger)count;
+ (NSColor *)colorWithSRGBRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a;
+ (NSColor *)colorWithCalibratedRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a;
+ (NSColor *)colorWithPatternImage:(NSImage *)image;
- (void)getComponents:(CGFloat *)components;
- (void)raiseForSelector:(SEL)selector;
- (NSColor *)colorUsingColorSpace:(NSColorSpace *)space;
- (NSColor *)colorUsingType:(NSInteger)type;
- (NSColor *)colorUsingColorSpaceName:(NSString *)name device:(NSDictionary *)device;
- (NSColor *)blendedColorWithFraction:(CGFloat)fraction ofColor:(NSColor *)color;
@end

SWIPTERM_EXPORT
@interface NSCatalogColor : NSColor
@property(nonatomic, readonly, copy) NSString *catalogNameComponent;
@property(nonatomic, readonly, copy) NSString *colorNameComponent;
@property(nonatomic, readonly) NSColor *resolvedColor;
+ (id)newWithCoder:(NSCoder *)coder zone:(NSZone *)zone;
- (instancetype)initWithCatalogName:(NSString *)catalog colorName:(NSString *)name genericColor:(NSColor *)color;
@end

SWIPTERM_EXPORT
@interface NSDynamicNamedColor : NSCatalogColor
@end

@interface NSColor (SystemColors)
@property(class, nonatomic, readonly) NSColor *controlBackgroundColor;
@property(class, nonatomic, readonly) NSColor *alternatingContentBackgroundColor;
@property(class, nonatomic, readonly) NSColor *highlightColor;
@property(class, nonatomic, readonly) NSColor *shadowColor;
@property(class, nonatomic, readonly) NSColor *blueControlTintColor;
@property(class, nonatomic, readonly) NSColor *graphiteControlTintColor;
@property(class, nonatomic, readonly) NSColor *clearControlTintColor;
+ (NSColor *)colorWithCatalogName:(NSString *)catalog colorName:(NSString *)name;
@end

SWIPTERM_EXPORT
@interface NSColorList : NSObject <NSSecureCoding>
@property(nonatomic, readonly, copy) NSString *name;
@property(nonatomic, readonly, copy) NSArray<NSString *> *allKeys;
@property(nonatomic, getter=isEditable) BOOL editable;
@property(class, readonly, copy) NSArray<NSColorList *> *availableColorLists;
+ (NSColorList *)colorListNamed:(NSString *)name;
- (instancetype)initWithName:(NSString *)name;
- (instancetype)initWithName:(NSString *)name fromFile:(NSString *)path;
- (NSColor *)colorWithKey:(NSString *)key;
- (void)setColor:(NSColor *)color forKey:(NSString *)key;
- (void)insertColor:(NSColor *)color key:(NSString *)key atIndex:(NSUInteger)index;
@end

NSArray<NSColorList *> *system_color_lists(void);
