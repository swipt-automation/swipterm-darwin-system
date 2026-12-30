#pragma once

#import "color.h"

SWIPTERM_EXPORT
@interface NSImageRep : NSObject <NSCopying>
@property(nonatomic) CGSize size;
@property(nonatomic) NSInteger pixelsWide;
@property(nonatomic) NSInteger pixelsHigh;
@property(nonatomic) NSInteger bitsPerSample;
@property(nonatomic, getter=hasAlpha) BOOL alpha;
@property(nonatomic, getter=isOpaque) BOOL opaque;
@property(nonatomic, copy) NSString *colorSpaceName;
+ (NSArray<NSString *> *)imageTypes;
+ (NSArray *)imageRepsWithData:(NSData *)data;
+ (instancetype)imageRepWithData:(NSData *)data;
+ (BOOL)canInitWithData:(NSData *)data;
- (void)takeFormat:(CGImageRef)image size:(CGSize)size;
- (BOOL)draw;
- (BOOL)drawInRect:(CGRect)rect;
- (BOOL)drawInRect:(CGRect)rect
          fromRect:(CGRect)source
         operation:(NSUInteger)operation
          fraction:(CGFloat)fraction
    respectFlipped:(BOOL)respectFlipped
             hints:(NSDictionary *)hints;
- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints;
@end

SWIPTERM_EXPORT
@interface NSBitmapImageRep : NSImageRep
@property(nonatomic, readonly) CGImageRef CGImage;
@property(nonatomic, readonly) unsigned char *bitmapData;
@property(nonatomic, readonly) NSInteger bytesPerRow;
@property(nonatomic, readonly) NSUInteger bitmapFormat;
@property(nonatomic, readonly) NSColorSpace *colorSpace;
+ (NSArray<NSBitmapImageRep *> *)imageRepsWithData:(NSData *)data;
- (instancetype)initWithCGImage:(CGImageRef)image;
// A context that draws into the pixels, or NULL if the format has none.
- (CGContextRef)createContext CF_RETURNS_RETAINED;
@end

// An image that has no pixels to change.
SWIPTERM_EXPORT
@interface NSCGImageSnapshotRep : NSImageRep
@property(nonatomic, readonly) CGImageRef CGImage;
- (instancetype)initWithCGImage:(CGImageRef)image size:(CGSize)size;
@end

SWIPTERM_EXPORT
@interface NSCustomImageRep : NSImageRep
@property(nonatomic, readonly, copy) BOOL (^drawingHandler)(CGRect rect);
@property(nonatomic, readonly) SEL drawSelector;
@property(nonatomic, readonly) id delegate;
@property(nonatomic) BOOL flipped;
- (instancetype)initWithSize:(CGSize)size flipped:(BOOL)flipped drawingHandler:(BOOL (^)(CGRect rect))handler;
@end

SWIPTERM_EXPORT
@interface NSPDFImageRep : NSImageRep
@property(nonatomic, readonly) CGRect bounds;
@property(nonatomic) NSInteger currentPage;
@property(nonatomic, readonly) NSInteger pageCount;
@property(nonatomic, readonly, copy) NSData *PDFRepresentation;
- (instancetype)initWithData:(NSData *)data;
@end

@interface NSGraphicsContext (Drawing)
+ (instancetype)graphicsContextWithCGContext:(CGContextRef)context flipped:(BOOL)flipped;
+ (void)saveGraphicsState;
+ (void)restoreGraphicsState;
@end

// Draws in a context of its own size in points. The pixels are 8 bits per component of sRGB.
CGContextRef create_bitmap_context(CGSize pixels, CGSize size) CF_RETURNS_RETAINED;
// Performs the drawing with the context as the current one.
void draw_into(CGContextRef context, BOOL flipped, void (^drawing)(void));
CGFloat context_scale(CGContextRef context);
CGBlendMode blend_mode(NSUInteger operation);
