#import "drawing.h"
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#include <dlfcn.h>

@interface NSBitmapImageRep (Data)
+ (NSArray<NSString *> *)imageTypes;
+ (NSData *)representationOfImageRepsInArray:(NSArray *)reps
                                   usingType:(NSUInteger)type
                                  properties:(NSDictionary *)properties;
+ (NSData *)TIFFRepresentationOfImageRepsInArray:(NSArray *)reps
                                usingCompression:(NSUInteger)compression
                                          factor:(float)factor;
@end

@interface NSBundle (NSBundleImageExtension)
- (NSImage *)imageForResource:(NSString *)name;
@end

@interface CUINamedImage : NSObject
@property(nonatomic, readonly) CGImageRef image;
@property(nonatomic, readonly) CGFloat scale;
@end

@interface CUICatalog : NSObject
@property(nonatomic, readonly) NSArray<NSString *> *appearanceNames;
- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error;
- (CUINamedImage *)imageWithName:(NSString *)name
                     scaleFactor:(CGFloat)scale
                     deviceIdiom:(NSInteger)idiom
                   deviceSubtype:(NSUInteger)subtype
                    displayGamut:(NSInteger)gamut
                 layoutDirection:(NSInteger)direction
             sizeClassHorizontal:(NSInteger)horizontal
               sizeClassVertical:(NSInteger)vertical
                  appearanceName:(NSString *)appearance;
@end

SWIPTERM_EXPORT
@interface NSCGImageRep : NSImageRep
@property(nonatomic, readonly) CGImageRef CGImage;
@property(nonatomic, readonly) CGFloat scale;
- (instancetype)initWithRendition:(CUINamedImage *)rendition;
@property(nonatomic, copy) NSString *appearanceName;
@end
@implementation NSCGImageRep

- (instancetype)initWithRendition:(CUINamedImage *)rendition {
    if ((self = [super init])) {
        _CGImage = CGImageRetain(rendition.image);
        _scale = rendition.scale;
        self.pixelsWide = CGImageGetWidth(_CGImage);
        self.pixelsHigh = CGImageGetHeight(_CGImage);
        self.size = CGSizeMake(self.pixelsWide / _scale, self.pixelsHigh / _scale);
    }
    return self;
}

- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints {
    return _CGImage;
}

- (id)copyWithZone:(NSZone *)zone {
    NSCGImageRep *copy = [super copyWithZone:zone];
    copy->_CGImage = CGImageRetain(_CGImage);
    copy->_scale = _scale;
    copy->_appearanceName = _appearanceName.copy;
    return copy;
}

- (void)dealloc {
    CGImageRelease(_CGImage);
}

@end

@interface NSImage ()
@property(nonatomic, weak) id delegate;
@property(nonatomic, copy) NSColor *backgroundColor;
@property(nonatomic, getter=isFlipped) BOOL flipped;
@property(nonatomic, getter=isTemplate) BOOL template;
@property(nonatomic) NSUInteger cacheMode;
@property(nonatomic) CGRect alignmentRect;
@property(nonatomic) NSEdgeInsets capInsets;
@property(nonatomic) NSInteger resizingMode;
@property(nonatomic) BOOL prefersColorMatch;
@property(nonatomic) BOOL matchesOnMultipleResolution;
@property(nonatomic) BOOL usesEPSOnResolutionMismatch;
@property(nonatomic, copy) NSString *accessibilityDescription;
@property(nonatomic, readonly, copy) NSArray<NSImageRep *> *representations;
@end

@implementation NSImage {
    NSMutableArray *_representations;
    // Between lockFocus and unlockFocus.
    CGContextRef _focus;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithSize:(CGSize)size {
    if ((self = [super init])) {
        _size = size;
        _representations = [NSMutableArray new];
        _prefersColorMatch = YES;
        _alignmentRect = (CGRect){CGPointZero, size};
    }
    return self;
}

- (instancetype)init {
    return [self initWithSize:CGSizeZero];
}

+ (NSArray<NSString *> *)imageTypes {
    return [NSBitmapImageRep.imageTypes arrayByAddingObject:@"com.adobe.pdf"];
}

+ (NSArray<NSString *> *)imageUnfilteredTypes {
    return self.imageTypes;
}

+ (instancetype)imageWithSize:(CGSize)size flipped:(BOOL)flipped drawingHandler:(BOOL (^)(CGRect rect))handler {
    NSImage *image = [[self alloc] initWithSize:size];
    [image addRepresentation:[[NSCustomImageRep alloc] initWithSize:size flipped:flipped drawingHandler:handler]];
    return image;
}

// A size of zero stands for the one in pixels.
- (instancetype)initWithCGImage:(CGImageRef)image size:(CGSize)size {
    if (!image) {
        return nil;
    }
    if (CGSizeEqualToSize(size, CGSizeZero)) {
        size = CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image));
    }
    if ((self = [self initWithSize:size])) {
        [_representations addObject:[[NSCGImageSnapshotRep alloc] initWithCGImage:image size:size]];
    }
    return self;
}

- (instancetype)initWithCGImage:(CGImageRef)image {
    return [self initWithCGImage:image size:CGSizeZero];
}

- (instancetype)initWithDataIgnoringOrientation:(NSData *)data {
    return [self initWithData:data];
}

// An image without representations stands for one whose file cannot be read.
- (instancetype)initByReferencingURL:(NSURL *)url {
    return [self initWithContentsOfURL:url] ?: [self initWithSize:CGSizeZero];
}

- (instancetype)initByReferencingFile:(NSString *)path {
    return path ? [self initByReferencingURL:[NSURL fileURLWithPath:path]] : nil;
}

- (instancetype)initWithData:(NSData *)data {
    NSArray<NSImageRep *> *reps = [NSBitmapImageRep imageRepsWithData:data];
    if (!reps.count) {
        NSPDFImageRep *document = [[NSPDFImageRep alloc] initWithData:data];
        reps = document ? @[ document ] : nil;
    }
    if (!reps.count) {
        return nil;
    }
    if ((self = [self initWithSize:reps.firstObject.size])) {
        [_representations addObjectsFromArray:reps];
    }
    return self;
}

- (instancetype)initWithContentsOfURL:(NSURL *)url {
    NSData *data = [NSData dataWithContentsOfURL:url];
    return data ? [self initWithData:data] : nil;
}

- (instancetype)initWithContentsOfFile:(NSString *)path {
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data ? [self initWithData:data] : nil;
}

- (id)copyWithZone:(NSZone *)zone {
    NSImage *image = [[self.class allocWithZone:zone] initWithSize:_size];
    image->_representations = [[NSMutableArray alloc] initWithArray:_representations copyItems:YES];
    image->_backgroundColor = _backgroundColor;
    image->_flipped = _flipped;
    image->_template = _template;
    image->_cacheMode = _cacheMode;
    image->_alignmentRect = _alignmentRect;
    image->_capInsets = _capInsets;
    image->_resizingMode = _resizingMode;
    image->_accessibilityDescription = _accessibilityDescription;
    return image;
}

- (void)addRepresentation:(id)representation {
    if (_representations.count == 0 && CGSizeEqualToSize(_size, CGSizeZero)) {
        _size = [representation size];
    }
    [_representations addObject:representation];
}

- (void)addRepresentations:(NSArray *)representations {
    for (id representation in representations) {
        [self addRepresentation:representation];
    }
}

- (void)removeRepresentation:(id)representation {
    [_representations removeObjectIdenticalTo:representation];
}

- (void)recache {
}

- (BOOL)isValid {
    return _representations.count != 0 || !CGSizeEqualToSize(_size, CGSizeZero);
}

- (NSArray *)representations {
    return _representations.copy;
}

static NSMapTable *images;

+ (instancetype)imageNamed:(NSString *)name {
    @synchronized(NSImage.class) {
        NSImage *image = [images objectForKey:name];
        if (!image) {
            image = [NSBundle.mainBundle imageForResource:name];
            [image setName:name];
        }
        return image;
    }
}

- (BOOL)setName:(NSString *)name {
    @synchronized(NSImage.class) {
        if ([name isEqual:_name]) {
            return YES;
        }
        if (name && [images objectForKey:name]) {
            return NO;
        }
        if (!images) {
            images = [NSMapTable strongToWeakObjectsMapTable];
        }
        if (_name) {
            [images removeObjectForKey:_name];
        }
        _name = name.copy;
        if (name) {
            [images setObject:self forKey:name];
        }
        return YES;
    }
}

- (NSImageRep *)bestRepresentationForRect:(CGRect)rect
                                  context:(NSGraphicsContext *)context
                                    hints:(NSDictionary *)hints {
    CGFloat scale = context_scale((context ?: NSGraphicsContext.currentContext).CGContext);
    NSString *appearance = NSAppearance.currentDrawingAppearance.name;
    BOOL dark = [appearance containsString:@"Dark"];
    NSImageRep *bitmap = nil, *drawn = nil;
    CGFloat width = (CGRectIsEmpty(rect) ? _size.width : rect.size.width) * scale;
    NSCGImageRep *best = nil;
    int score = -1;
    for (NSImageRep *rep in _representations) {
        if ([rep isKindOfClass:NSCGImageRep.class]) {
            NSCGImageRep *rendition = (NSCGImageRep *)rep;
            int rank = ([rendition.appearanceName containsString:@"Dark"] == dark ? 2 : 0) +
                       (rendition.scale == (scale > 1 ? 2 : 1));
            if (rank > score) {
                best = rendition;
                score = rank;
            }
        } else if (rep.pixelsWide == 0) {
            drawn = drawn ?: rep;
        } else if (!bitmap || (width > 0 && (bitmap.pixelsWide < width ? rep.pixelsWide > bitmap.pixelsWide
                                                                       : rep.pixelsWide >= width &&
                                                                             rep.pixelsWide < bitmap.pixelsWide))) {
            bitmap = rep;
        }
    }
    return bitmap ?: best ?: drawn;
}

- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints {
    CGRect proposed = rect ? *rect : (CGRect){CGPointZero, _size};
    return [[self bestRepresentationForRect:proposed context:context hints:hints] CGImageForProposedRect:&proposed
                                                                                                 context:context
                                                                                                   hints:hints];
}

// MARK: Drawing

- (void)drawInRect:(CGRect)rect
          fromRect:(CGRect)source
         operation:(NSUInteger)operation
          fraction:(CGFloat)fraction
    respectFlipped:(BOOL)respectFlipped
             hints:(NSDictionary *)hints {
    if (CGSizeEqualToSize(rect.size, CGSizeZero)) {
        rect.size = CGSizeEqualToSize(source.size, CGSizeZero) ? _size : source.size;
    }
    NSImageRep *rep = [self bestRepresentationForRect:rect context:nil hints:hints];
    if (!CGRectIsEmpty(source) && _size.width > 0 && _size.height > 0) {
        // The rectangle is in the coordinates of the image, whose size can differ from the representation's.
        CGFloat x = rep.size.width / _size.width, y = rep.size.height / _size.height;
        source = CGRectMake(source.origin.x * x, source.origin.y * y, source.size.width * x, source.size.height * y);
    }
    if (_backgroundColor) {
        CGContextRef context = NSGraphicsContext.currentContext.CGContext;
        if (context) {
            CGContextSaveGState(context);
            CGContextSetFillColorWithColor(context, _backgroundColor.CGColor);
            CGContextFillRect(context, rect);
            CGContextRestoreGState(context);
        }
    }
    [rep drawInRect:rect
              fromRect:source
             operation:operation
              fraction:fraction
        respectFlipped:respectFlipped
                 hints:hints];
}

- (void)drawInRect:(CGRect)rect
          fromRect:(CGRect)source
         operation:(NSUInteger)operation
          fraction:(CGFloat)fraction {
    [self drawInRect:rect fromRect:source operation:operation fraction:fraction respectFlipped:NO hints:nil];
}

- (void)drawInRect:(CGRect)rect {
    [self drawInRect:rect fromRect:CGRectZero operation:2 fraction:1 respectFlipped:YES hints:nil];
}

- (void)drawAtPoint:(CGPoint)point
           fromRect:(CGRect)source
          operation:(NSUInteger)operation
           fraction:(CGFloat)fraction {
    CGRect rect = {point, CGSizeEqualToSize(source.size, CGSizeZero) ? _size : source.size};
    [self drawInRect:rect fromRect:source operation:operation fraction:fraction respectFlipped:NO hints:nil];
}

- (BOOL)drawRepresentation:(NSImageRep *)representation inRect:(CGRect)rect {
    return [representation drawInRect:rect];
}

- (void)lockFocusFlipped:(BOOL)flipped {
    CGContextRef context = _size.width > 0 && _size.height > 0 ? create_bitmap_context(_size, _size) : NULL;
    if (!context) {
        [NSException raise:@"NSImageCacheException" format:@"Can't lock focus on an image of size %@", NSStringFromSize(_size)];
    }
    if (_representations.count) {
        draw_into(context, NO, ^{ [self drawInRect:(CGRect){CGPointZero, self->_size}]; });
    }
    if (flipped) {
        CGContextTranslateCTM(context, 0, _size.height);
        CGContextScaleCTM(context, 1, -1);
    }
    CGContextRelease(_focus);
    _focus = context;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:flipped];
}

- (void)lockFocus {
    [self lockFocusFlipped:_flipped];
}

- (void)unlockFocus {
    if (!_focus) {
        return;
    }
    [NSGraphicsContext restoreGraphicsState];
    CGImageRef drawn = CGBitmapContextCreateImage(_focus);
    CGContextRelease(_focus);
    _focus = NULL;
    if (drawn) {
        [_representations setArray:@[ [[NSCGImageSnapshotRep alloc] initWithCGImage:drawn size:_size] ]];
        CGImageRelease(drawn);
    }
}

- (void)dealloc {
    CGContextRelease(_focus);
}

// MARK: Data

- (NSArray<NSBitmapImageRep *> *)bitmaps {
    NSMutableArray *bitmaps = [NSMutableArray array];
    for (NSImageRep *rep in _representations) {
        if ([rep isKindOfClass:NSBitmapImageRep.class]) {
            [bitmaps addObject:rep];
            continue;
        }
        CGSize size = CGSizeEqualToSize(rep.size, CGSizeZero) ? _size : rep.size;
        CGRect rect = {CGPointZero, size};
        NSBitmapImageRep *bitmap =
            [[NSBitmapImageRep alloc] initWithCGImage:[rep CGImageForProposedRect:&rect context:nil hints:nil]];
        if (bitmap) {
            bitmap.size = size;
            [bitmaps addObject:bitmap];
        }
    }
    return bitmaps;
}

- (NSData *)TIFFRepresentation {
    return [NSBitmapImageRep representationOfImageRepsInArray:[self bitmaps] usingType:0 properties:nil];
}

- (NSData *)TIFFRepresentationUsingCompression:(NSUInteger)compression factor:(float)factor {
    return [NSBitmapImageRep TIFFRepresentationOfImageRepsInArray:[self bitmaps]
                                                 usingCompression:compression
                                                           factor:factor];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *name = [coder decodeObjectOfClass:NSString.class forKey:@"NSName"];
    return (name ? [NSImage imageNamed:name] : nil) ?: [self initWithSize:[coder decodeCGSizeForKey:@"NSSize"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    if (_name) {
        [coder encodeObject:_name forKey:@"NSName"];
    }
    [coder encodeCGSize:_size forKey:@"NSSize"];
}

@end

@implementation NSBundle (NSBundleImageExtension)

static NSString *const image_extensions[] = {@"tiff", @"tif", @"png", @"icns", @"pdf", @"jpg", @"jpeg", @"gif", @"heic", @"bmp"};

- (NSString *)pathForImageResource:(NSString *)name {
    if (!name.length) {
        return nil;
    }
    NSString *path = name.pathExtension.length ? [self pathForResource:name ofType:nil] : nil;
    for (size_t index = 0; !path && index < sizeof(image_extensions) / sizeof(image_extensions[0]); ++index) {
        path = [self pathForResource:name ofType:image_extensions[index]];
    }
    return path;
}

- (NSURL *)URLForImageResource:(NSString *)name {
    NSString *path = [self pathForImageResource:name];
    return path ? [NSURL fileURLWithPath:path] : nil;
}

- (NSImage *)imageForResource:(NSString *)name {
    NSImage *image = [self catalogImageForResource:name];
    if (image) {
        return image;
    }
    NSString *path = [self pathForImageResource:name];
    image = path ? [[NSImage alloc] initWithContentsOfFile:path] : nil;
    NSString *doubled = [path.stringByDeletingPathExtension stringByAppendingString:@"@2x"];
    if (path.pathExtension.length) {
        doubled = [doubled stringByAppendingPathExtension:path.pathExtension];
    }
    for (NSBitmapImageRep *rep in image ? [NSBitmapImageRep imageRepsWithData:[NSData dataWithContentsOfFile:doubled]] : nil) {
        rep.size = CGSizeMake(rep.pixelsWide / 2.0, rep.pixelsHigh / 2.0);
        [image addRepresentation:rep];
    }
    return image;
}

- (NSImage *)catalogImageForResource:(NSString *)name {
    if (!name.length) {
        return nil;
    }
    NSURL *url = [self URLForResource:@"Assets" withExtension:@"car"];
    if (!url) {
        return nil;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/Versions/A/CoreUI", RTLD_LAZY);
    });
    CUICatalog *catalog = [(CUICatalog *)[objc_lookUpClass("CUICatalog") alloc] initWithURL:url error:NULL];
    NSImage *image = nil;
    NSArray<NSString *> *appearances = catalog.appearanceNames;
    if (!appearances.count) {
        appearances = @[ @"NSAppearanceNameSystem" ];
    }
    for (NSString *appearance in appearances) {
        for (int scale = 1; scale <= 2; ++scale) {
            // AppKit requests the universal rendition (idiom 0), even on a Mac with native idiom 7.
            // Look up both layout directions and gamuts before falling back to another scale.
            CUINamedImage *rendition = nil;
            for (int gamut = 0; gamut <= 1 && !rendition; ++gamut) {
                for (int direction = 5; direction >= 4 && !rendition; --direction) {
                    rendition = [catalog imageWithName:name
                                           scaleFactor:scale
                                           deviceIdiom:0
                                         deviceSubtype:0
                                          displayGamut:gamut
                                       layoutDirection:direction
                                   sizeClassHorizontal:0
                                     sizeClassVertical:0
                                        appearanceName:appearance];
                }
            }
            if (!rendition.image || rendition.scale <= 0) {
                continue;
            }
            NSCGImageRep *rep = [[NSCGImageRep alloc] initWithRendition:rendition];
            rep.appearanceName = appearance;
            if (!image) {
                image = [[NSImage alloc] initWithSize:rep.size];
            }
            [image addRepresentation:rep];
        }
    }
    return image;
}

@end
