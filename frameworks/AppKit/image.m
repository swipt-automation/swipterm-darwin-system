#import "appkit.h"
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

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
@interface NSGraphicsContext : NSObject
@property(nonatomic, readonly) CGContextRef CGContext;
@property(nonatomic, readonly, getter=isFlipped) BOOL flipped;
@end

@implementation NSGraphicsContext

+ (instancetype)graphicsContextWithCGContext:(CGContextRef)context flipped:(BOOL)flipped {
    if (!context) {
        return nil;
    }
    NSGraphicsContext *result = [self new];
    result->_CGContext = CGContextRetain(context);
    result->_flipped = flipped;
    return result;
}

- (void)dealloc {
    CGContextRelease(_CGContext);
}

@end

SWIPTERM_EXPORT
@interface NSImageRep : NSObject
@property(nonatomic) CGSize size;
@property(nonatomic) NSInteger pixelsWide;
@property(nonatomic) NSInteger pixelsHigh;
@end
SWIPTERM_EXPORT
@interface NSBitmapImageRep : NSImageRep
@property(nonatomic, readonly) CGImageRef CGImage;
@end

@implementation NSImageRep

+ (Class)imageRepClassForData:(NSData *)data {
    if (!data.length) {
        return Nil;
    }
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) {
        return Nil;
    }
    Class result = CGImageSourceGetCount(source) ? NSBitmapImageRep.class : Nil;
    CFRelease(source);
    return result;
}

@end

@implementation NSBitmapImageRep

- (instancetype)initWithSource:(CGImageSourceRef)source index:(size_t)index {
    if (!(self = [super init])) {
        return nil;
    }
    _CGImage = CGImageSourceCreateImageAtIndex(source, index, NULL);
    if (!_CGImage) {
        return nil;
    }
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
    self.pixelsWide = CGImageGetWidth(_CGImage);
    self.pixelsHigh = CGImageGetHeight(_CGImage);
    CGFloat x = [properties[(__bridge NSString *)kCGImagePropertyDPIWidth] doubleValue];
    CGFloat y = [properties[(__bridge NSString *)kCGImagePropertyDPIHeight] doubleValue];
    self.size = CGSizeMake(x > 0 ? self.pixelsWide * 72.0 / x : self.pixelsWide,
                           y > 0 ? self.pixelsHigh * 72.0 / y : self.pixelsHigh);
    return self;
}

- (instancetype)initWithData:(NSData *)data {
    if (!data.length) {
        return nil;
    }
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) {
        return nil;
    }
    self = [self initWithSource:source index:0];
    CFRelease(source);
    return self;
}

+ (instancetype)imageRepWithData:(NSData *)data {
    return [[self alloc] initWithData:data];
}

+ (NSArray *)imageRepsWithData:(NSData *)data {
    if (!data.length) {
        return nil;
    }
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) {
        return nil;
    }
    NSMutableArray *images = [NSMutableArray new];
    for (size_t i = 0; i < CGImageSourceGetCount(source); i++) {
        NSBitmapImageRep *rep = [[self alloc] initWithSource:source index:i];
        if (!rep) {
            images = nil;
            break;
        }
        [images addObject:rep];
    }
    CFRelease(source);
    return images.count ? images : nil;
}

- (void)dealloc {
    CGImageRelease(_CGImage);
}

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

- (void)dealloc {
    CGImageRelease(_CGImage);
}

@end

SWIPTERM_EXPORT
@interface NSImage : NSObject <NSCopying, NSSecureCoding>
@property(nonatomic) CGSize size;
@property(nonatomic, readonly, copy) NSString *name;
@end

@implementation NSImage {
    NSMutableArray *_representations;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithSize:(CGSize)size {
    if ((self = [super init])) {
        _size = size;
        _representations = [NSMutableArray new];
    }
    return self;
}

- (instancetype)init {
    return [self initWithSize:CGSizeZero];
}

- (instancetype)initWithData:(NSData *)data {
    NSArray<NSBitmapImageRep *> *reps = [NSBitmapImageRep imageRepsWithData:data];
    if (!reps.count) {
        return nil;
    }
    if ((self = [self initWithSize:reps.firstObject.size])) {
        [_representations addObjectsFromArray:reps];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NSImage *image = [[self.class allocWithZone:zone] initWithSize:_size];
    image->_representations = _representations.mutableCopy;
    return image;
}

- (void)addRepresentation:(id)representation {
    [_representations addObject:representation];
}

- (NSArray *)representations {
    return _representations.copy;
}

static NSMapTable *images;

+ (instancetype)imageNamed:(NSString *)name {
    @synchronized(NSImage.class) {
        return [images objectForKey:name];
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

- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints {
    CGFloat scale = 1;
    if (context.CGContext) {
        CGAffineTransform transform = CGContextGetCTM(context.CGContext);
        scale = hypot(transform.a, transform.b);
    }
    NSString *appearance = NSAppearance.currentDrawingAppearance.name;
    BOOL dark = [appearance containsString:@"Dark"];
    NSBitmapImageRep *bitmap = nil;
    CGFloat width = (rect ? rect->size.width : _size.width) * scale;
    NSCGImageRep *best = nil;
    int score = -1;
    for (NSCGImageRep *rep in _representations) {
        if ([rep isKindOfClass:NSBitmapImageRep.class]) {
            if (!bitmap || (width > 0 && (bitmap.pixelsWide < width
                                              ? rep.pixelsWide > bitmap.pixelsWide
                                              : rep.pixelsWide >= width && rep.pixelsWide < bitmap.pixelsWide))) {
                bitmap = (NSBitmapImageRep *)rep;
            }
            continue;
        }
        if (![rep isKindOfClass:NSCGImageRep.class]) {
            continue;
        }
        int rank = ([rep.appearanceName containsString:@"Dark"] == dark ? 2 : 0) + (rep.scale == (scale > 1 ? 2 : 1));
        if (rank > score) {
            best = rep;
            score = rank;
        }
    }
    return bitmap ? bitmap.CGImage : best.CGImage;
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

- (NSImage *)imageForResource:(NSString *)name {
    if (!name.length) {
        return nil;
    }
    NSURL *url = [self URLForResource:@"Assets" withExtension:@"car"];
    if (!url) {
        return nil;
    }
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

SWIPTERM_EXPORT
@interface NSGradient : NSObject
@property(nonatomic, readonly, copy) NSArray *colors;
@property(nonatomic, readonly) NSInteger numberOfColorStops;
@end

@implementation NSGradient

- (instancetype)initWithColors:(NSArray *)colors {
    if (colors.count < 2) {
        [NSException raise:NSInvalidArgumentException format:@"A gradient requires at least two colors"];
    }
    if ((self = [super init])) {
        _colors = colors.copy;
        _numberOfColorStops = colors.count;
    }
    return self;
}

- (void)getColor:(id *)color location:(CGFloat *)location atIndex:(NSInteger)index {
    if (color) {
        *color = _colors[index];
    }
    if (location) {
        *location = index / (CGFloat)(_numberOfColorStops - 1);
    }
}

- (id)copyWithZone:(void *)zone {
    return self;
}

@end
