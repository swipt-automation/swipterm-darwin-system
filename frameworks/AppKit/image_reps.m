#import "drawing.h"
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

enum {
    BitmapAlphaFirst = 1 << 0,
    BitmapAlphaNonpremultiplied = 1 << 1,
    BitmapFloatingPointSamples = 1 << 2,
    Bitmap16Little = 1 << 8,
    Bitmap32Little = 1 << 9,
    Bitmap16Big = 1 << 10,
    Bitmap32Big = 1 << 11,
};

@implementation NSImageRep

static NSMutableArray<Class> *registry(void) {
    static NSMutableArray *classes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ classes = [@[ NSBitmapImageRep.class, NSPDFImageRep.class ] mutableCopy]; });
    return classes;
}

+ (NSArray<Class> *)registeredImageRepClasses {
    @synchronized(NSImageRep.class) {
        return registry().copy;
    }
}

+ (void)registerImageRepClass:(Class)cls {
    @synchronized(NSImageRep.class) {
        if (![registry() containsObject:cls]) {
            [registry() insertObject:cls atIndex:0];
        }
    }
}

+ (void)unregisterImageRepClass:(Class)cls {
    @synchronized(NSImageRep.class) {
        [registry() removeObject:cls];
    }
}

+ (BOOL)canInitWithData:(NSData *)data {
    return NO;
}

+ (NSArray<NSString *> *)imageTypes {
    return @[];
}

+ (NSArray<NSString *> *)imageUnfilteredTypes {
    return self.imageTypes;
}

+ (Class)imageRepClassForData:(NSData *)data {
    for (Class cls in self.registeredImageRepClasses) {
        if ([cls canInitWithData:data]) {
            return cls;
        }
    }
    return Nil;
}

+ (Class)imageRepClassForType:(NSString *)type {
    for (Class cls in self.registeredImageRepClasses) {
        if ([[cls imageTypes] containsObject:type]) {
            return cls;
        }
    }
    return Nil;
}

+ (NSArray *)imageRepsWithData:(NSData *)data {
    Class cls = [self imageRepClassForData:data];
    if (cls == Nil || cls == self) {
        return nil;
    }
    if ([cls respondsToSelector:@selector(imageRepsWithData:)] &&
        method_getImplementation(class_getClassMethod(cls, _cmd)) != [NSImageRep methodForSelector:_cmd]) {
        return [cls imageRepsWithData:data];
    }
    id rep = [cls imageRepWithData:data];
    return rep ? @[ rep ] : nil;
}

+ (instancetype)imageRepWithData:(NSData *)data {
    return [self imageRepsWithData:data].firstObject;
}

+ (NSArray *)imageRepsWithContentsOfURL:(NSURL *)url {
    NSData *data = [NSData dataWithContentsOfURL:url];
    return data ? [self imageRepsWithData:data] : nil;
}

+ (NSArray *)imageRepsWithContentsOfFile:(NSString *)path {
    return path ? [self imageRepsWithContentsOfURL:[NSURL fileURLWithPath:path]] : nil;
}

+ (instancetype)imageRepWithContentsOfURL:(NSURL *)url {
    return [self imageRepsWithContentsOfURL:url].firstObject;
}

+ (instancetype)imageRepWithContentsOfFile:(NSString *)path {
    return [self imageRepsWithContentsOfFile:path].firstObject;
}

- (id)copyWithZone:(NSZone *)zone {
    NSImageRep *copy = [[self.class allocWithZone:zone] init];
    copy->_size = _size;
    copy->_pixelsWide = _pixelsWide;
    copy->_pixelsHigh = _pixelsHigh;
    copy->_bitsPerSample = _bitsPerSample;
    copy->_alpha = _alpha;
    copy->_opaque = _opaque;
    copy->_colorSpaceName = _colorSpaceName;
    return copy;
}

- (void)takeFormat:(CGImageRef)image size:(CGSize)size {
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    _size = size;
    _pixelsWide = (NSInteger)CGImageGetWidth(image);
    _pixelsHigh = (NSInteger)CGImageGetHeight(image);
    _bitsPerSample = (NSInteger)CGImageGetBitsPerComponent(image);
    _alpha = alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst && alpha != kCGImageAlphaNoneSkipLast;
}

- (BOOL)draw {
    CGRect rect = {CGPointZero, _size};
    CGImageRef image = [self CGImageForProposedRect:&rect context:NSGraphicsContext.currentContext hints:nil];
    if (!image) {
        return NO;
    }
    CGContextDrawImage(NSGraphicsContext.currentContext.CGContext, rect, image);
    return YES;
}

// Draws into a bitmap as large as the rectangle in the context.
- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints {
    if ([self methodForSelector:@selector(draw)] == [NSImageRep instanceMethodForSelector:@selector(draw)]) {
        return NULL;
    }
    CGSize size = rect && !CGRectIsEmpty(*rect) ? rect->size : _size;
    CGFloat scale = context_scale(context.CGContext);
    CGContextRef bitmap = create_bitmap_context(CGSizeMake(size.width * scale, size.height * scale), _size);
    if (!bitmap) {
        return NULL;
    }
    __block BOOL drawn = NO;
    draw_into(bitmap, NO, ^{ drawn = [self draw]; });
    CGImageRef image = drawn ? CGBitmapContextCreateImage(bitmap) : NULL;
    CGContextRelease(bitmap);
    return image ? (CGImageRef)CFAutorelease(image) : NULL;
}

- (BOOL)drawInRect:(CGRect)rect
          fromRect:(CGRect)source
         operation:(NSUInteger)operation
          fraction:(CGFloat)fraction
    respectFlipped:(BOOL)respectFlipped
             hints:(NSDictionary *)hints {
    NSGraphicsContext *current = NSGraphicsContext.currentContext;
    CGContextRef context = current.CGContext;
    if (!context || _size.width <= 0 || _size.height <= 0 || CGRectIsEmpty(rect)) {
        return NO;
    }
    if (CGRectIsEmpty(source)) {
        source = (CGRect){CGPointZero, _size};
    }
    CGContextSaveGState(context);
    if (respectFlipped && current.flipped) {
        CGContextTranslateCTM(context, 0, CGRectGetMinY(rect) + CGRectGetMaxY(rect));
        CGContextScaleCTM(context, 1, -1);
    }
    NSNumber *interpolation = hints[@"NSImageHintInterpolation"];
    if (interpolation) {
        CGContextSetInterpolationQuality(context, (CGInterpolationQuality)interpolation.intValue);
    }
    CGContextClipToRect(context, rect);
    CGContextSetBlendMode(context, blend_mode(operation));
    CGContextSetAlpha(context, fraction);
    CGContextBeginTransparencyLayerWithRect(context, rect, NULL);
    CGContextTranslateCTM(context, rect.origin.x, rect.origin.y);
    CGContextScaleCTM(context, rect.size.width / source.size.width, rect.size.height / source.size.height);
    CGContextTranslateCTM(context, -source.origin.x, -source.origin.y);
    __block BOOL drawn = NO;
    draw_into(context, NO, ^{ drawn = [self draw]; });
    CGContextEndTransparencyLayer(context);
    CGContextRestoreGState(context);
    return drawn;
}

- (BOOL)drawInRect:(CGRect)rect {
    return [self drawInRect:rect fromRect:CGRectZero operation:2 fraction:1 respectFlipped:NO hints:nil];
}

- (BOOL)drawAtPoint:(CGPoint)point {
    return [self drawInRect:(CGRect){point, _size}];
}

@end

// MARK: - Bitmaps

@implementation NSBitmapImageRep {
    CGImageRef _image;
    // The pixels once something can change them, in place of the image.
    NSMutableData *_storage;
    unsigned char *_pixels;
    NSInteger _samplesPerPixel, _bitsPerPixel, _bytesPerRow;
    CGBitmapInfo _info;
    NSColorSpace *_space;
    NSMutableDictionary *_properties;
}

+ (NSArray<NSString *> *)imageTypes {
    return CFBridgingRelease(CGImageSourceCopyTypeIdentifiers());
}

+ (BOOL)canInitWithData:(NSData *)data {
    CGImageSourceRef source = data.length ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    if (!source) {
        return NO;
    }
    BOOL result = CGImageSourceGetCount(source) != 0;
    CFRelease(source);
    return result;
}

- (void)setImage:(CGImageRef)image size:(CGSize)size {
    _image = CGImageRetain(image);
    _info = CGImageGetBitmapInfo(image);
    _bitsPerPixel = (NSInteger)CGImageGetBitsPerPixel(image);
    _bytesPerRow = (NSInteger)CGImageGetBytesPerRow(image);
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    _space = space ? [[NSColorSpace alloc] initWithCGColorSpace:space] : nil;
    [self takeFormat:image size:size];
    _samplesPerPixel = (space ? (NSInteger)CGColorSpaceGetNumberOfComponents(space) : 1) + self.hasAlpha;
    if (space && CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed) {
        _samplesPerPixel = 1;
    }
    BOOL gray = space && CGColorSpaceGetModel(space) == kCGColorSpaceModelMonochrome;
    BOOL cmyk = space && CGColorSpaceGetModel(space) == kCGColorSpaceModelCMYK;
    self.colorSpaceName = cmyk ? @"NSDeviceCMYKColorSpace" : gray ? @"NSCalibratedWhiteColorSpace" : @"NSCalibratedRGBColorSpace";
}

- (instancetype)initWithCGImage:(CGImageRef)image {
    if (!image) {
        return nil;
    }
    if ((self = [super init])) {
        [self setImage:image size:CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image))];
    }
    return self;
}

- (instancetype)initWithSource:(CGImageSourceRef)source index:(size_t)index {
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, index, NULL);
    self = [self initWithCGImage:image];
    CGImageRelease(image);
    if (!self) {
        return nil;
    }
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
    CGFloat x = [properties[(__bridge NSString *)kCGImagePropertyDPIWidth] doubleValue];
    CGFloat y = [properties[(__bridge NSString *)kCGImagePropertyDPIHeight] doubleValue];
    self.size = CGSizeMake(x > 0 ? self.pixelsWide * 72.0 / x : self.pixelsWide,
                           y > 0 ? self.pixelsHigh * 72.0 / y : self.pixelsHigh);
    return self;
}

- (instancetype)initWithData:(NSData *)data {
    CGImageSourceRef source = data.length ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    if (!source) {
        return nil;
    }
    self = [self initWithSource:source index:0];
    CFRelease(source);
    return self;
}

- (instancetype)initWithBitmapDataPlanes:(unsigned char **)planes
                              pixelsWide:(NSInteger)width
                              pixelsHigh:(NSInteger)height
                           bitsPerSample:(NSInteger)bps
                         samplesPerPixel:(NSInteger)spp
                                hasAlpha:(BOOL)alpha
                                isPlanar:(BOOL)planar
                          colorSpaceName:(NSString *)name
                            bitmapFormat:(NSUInteger)format
                             bytesPerRow:(NSInteger)rowBytes
                            bitsPerPixel:(NSInteger)pixelBits {
    NSDictionary *spaces = @{
        @"NSDeviceRGBColorSpace" : NSColorSpace.deviceRGBColorSpace,
        @"NSCalibratedRGBColorSpace" : NSColorSpace.genericRGBColorSpace,
        @"NSDeviceWhiteColorSpace" : NSColorSpace.deviceGrayColorSpace,
        @"NSCalibratedWhiteColorSpace" : NSColorSpace.genericGrayColorSpace,
        @"NSDeviceCMYKColorSpace" : NSColorSpace.deviceCMYKColorSpace,
    };
    NSColorSpace *space = name ? spaces[name] : nil;
    // CoreGraphics has no images with a plane for every component.
    if (width <= 0 || height <= 0 || planar || !space || spp != space.numberOfColorComponents + (alpha ? 1 : 0) ||
        !(bps == 1 || bps == 2 || bps == 4 || bps == 8 || bps == 16 || bps == 32)) {
        return nil;
    }
    if ((self = [super init])) {
        _samplesPerPixel = spp;
        _bitsPerPixel = pixelBits ?: bps * spp;
        _bytesPerRow = rowBytes ?: (((width * _bitsPerPixel + 7) / 8 + 31) & ~(NSInteger)31);
        _space = space;
        self.size = CGSizeMake(width, height);
        self.pixelsWide = width;
        self.pixelsHigh = height;
        self.bitsPerSample = bps;
        self.alpha = alpha;
        self.colorSpaceName = name;
        BOOL first = (format & BitmapAlphaFirst) != 0;
        if (alpha) {
            _info = (CGBitmapInfo)(format & BitmapAlphaNonpremultiplied
                                       ? (first ? kCGImageAlphaFirst : kCGImageAlphaLast)
                                       : (first ? kCGImageAlphaPremultipliedFirst : kCGImageAlphaPremultipliedLast));
        } else if (_bitsPerPixel > bps * spp) {
            _info = (CGBitmapInfo)(first ? kCGImageAlphaNoneSkipFirst : kCGImageAlphaNoneSkipLast);
        }
        if (format & BitmapFloatingPointSamples) {
            _info |= kCGBitmapFloatComponents;
        }
        // Samples of more than a byte are in the order of the processor unless the format tells another.
        if (format & Bitmap16Little || (bps == 16 && !(format & Bitmap16Big))) {
            _info |= kCGBitmapByteOrder16Little;
        } else if (format & Bitmap32Little || (bps == 32 && !(format & Bitmap32Big))) {
            _info |= kCGBitmapByteOrder32Little;
        } else if (format & Bitmap16Big) {
            _info |= kCGBitmapByteOrder16Big;
        } else if (format & Bitmap32Big) {
            _info |= kCGBitmapByteOrder32Big;
        }
        // The caller keeps the pixels that it passes.
        if (planes && planes[0]) {
            _pixels = planes[0];
        } else {
            _storage = [NSMutableData dataWithLength:(NSUInteger)(_bytesPerRow * height)];
            _pixels = _storage.mutableBytes;
        }
    }
    return self;
}

- (instancetype)initWithBitmapDataPlanes:(unsigned char **)planes
                              pixelsWide:(NSInteger)width
                              pixelsHigh:(NSInteger)height
                           bitsPerSample:(NSInteger)bps
                         samplesPerPixel:(NSInteger)spp
                                hasAlpha:(BOOL)alpha
                                isPlanar:(BOOL)planar
                          colorSpaceName:(NSString *)name
                             bytesPerRow:(NSInteger)rowBytes
                            bitsPerPixel:(NSInteger)pixelBits {
    return [self initWithBitmapDataPlanes:planes
                               pixelsWide:width
                               pixelsHigh:height
                            bitsPerSample:bps
                          samplesPerPixel:spp
                                 hasAlpha:alpha
                                 isPlanar:planar
                           colorSpaceName:name
                             bitmapFormat:0
                              bytesPerRow:rowBytes
                             bitsPerPixel:pixelBits];
}

- (instancetype)initWithFocusedViewRect:(CGRect)rect {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGImageRef whole = context ? CGBitmapContextCreateImage(context) : NULL;
    if (!whole) {
        return nil;
    }
    // Images have their first row at the top.
    CGRect device = CGContextConvertRectToDeviceSpace(context, rect);
    device.origin.y = CGImageGetHeight(whole) - CGRectGetMaxY(device);
    CGImageRef part = CGImageCreateWithImageInRect(whole, device);
    CGImageRelease(whole);
    self = [self initWithCGImage:part];
    CGImageRelease(part);
    self.size = rect.size;
    return self;
}

+ (instancetype)imageRepWithData:(NSData *)data {
    return [[self alloc] initWithData:data];
}

+ (NSArray *)imageRepsWithData:(NSData *)data {
    CGImageSourceRef source = data.length ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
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

- (id)copyWithZone:(NSZone *)zone {
    NSBitmapImageRep *copy = [super copyWithZone:zone];
    copy->_image = CGImageRetain(self.CGImage);
    copy->_samplesPerPixel = _samplesPerPixel;
    copy->_bitsPerPixel = _bitsPerPixel;
    copy->_bytesPerRow = _bytesPerRow;
    copy->_info = _info;
    copy->_space = _space;
    copy->_properties = _properties.mutableCopy;
    return copy;
}

- (void)dealloc {
    CGImageRelease(_image);
}

- (CGImageRef)CGImage {
    if (_image) {
        return _image;
    }
    // A copy, because the pixels can change afterwards.
    NSData *pixels = [NSData dataWithBytes:_pixels length:(NSUInteger)(_bytesPerRow * self.pixelsHigh)];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGImageRef image = CGImageCreate((size_t)self.pixelsWide, (size_t)self.pixelsHigh, (size_t)self.bitsPerSample,
                                     (size_t)_bitsPerPixel, (size_t)_bytesPerRow, _space.CGColorSpace, _info, provider,
                                     NULL, true, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    return image ? (CGImageRef)CFAutorelease(image) : NULL;
}

- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints {
    return self.CGImage;
}

- (unsigned char *)bitmapData {
    if (!_pixels && _image) {
        NSData *pixels = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(_image)));
        _storage = pixels.mutableCopy;
        _storage.length = MAX(_storage.length, (NSUInteger)(_bytesPerRow * self.pixelsHigh));
        _pixels = _storage.mutableBytes;
        CGImageRelease(_image);
        _image = NULL;
    }
    return _pixels;
}

- (void)getBitmapDataPlanes:(unsigned char **)planes {
    memset(planes, 0, 5 * sizeof(*planes));
    planes[0] = self.bitmapData;
}

- (BOOL)isPlanar {
    return NO;
}

- (NSInteger)numberOfPlanes {
    return 1;
}

- (NSInteger)samplesPerPixel {
    return _samplesPerPixel;
}

- (NSInteger)bitsPerPixel {
    return _bitsPerPixel;
}

- (NSInteger)bytesPerRow {
    return _bytesPerRow;
}

- (NSInteger)bytesPerPlane {
    return _bytesPerRow * self.pixelsHigh;
}

- (NSColorSpace *)colorSpace {
    return _space;
}

- (BOOL)alphaIsFirst {
    CGImageAlphaInfo alpha = (CGImageAlphaInfo)(_info & kCGBitmapAlphaInfoMask);
    return alpha == kCGImageAlphaFirst || alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaNoneSkipFirst;
}

- (BOOL)isPremultiplied {
    CGImageAlphaInfo alpha = (CGImageAlphaInfo)(_info & kCGBitmapAlphaInfoMask);
    return alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaPremultipliedLast;
}

- (NSUInteger)bitmapFormat {
    NSUInteger format = [self alphaIsFirst] ? BitmapAlphaFirst : 0;
    if (self.hasAlpha && ![self isPremultiplied]) {
        format |= BitmapAlphaNonpremultiplied;
    }
    if (_info & kCGBitmapFloatComponents) {
        format |= BitmapFloatingPointSamples;
    }
    switch (_info & kCGBitmapByteOrderMask) {
    case kCGBitmapByteOrder16Little:
        return self.bitsPerSample == 16 ? format : format | Bitmap16Little;
    case kCGBitmapByteOrder32Little:
        return self.bitsPerSample == 32 ? format : format | Bitmap32Little;
    case kCGBitmapByteOrder16Big:
        return format | Bitmap16Big;
    case kCGBitmapByteOrder32Big:
        return format | Bitmap32Big;
    default:
        return format;
    }
}

static void release_bitmap_owner(void *info, void *data) {
    (void)data;
    CFBridgingRelease(info);
}

- (CGContextRef)createContext {
    unsigned char *pixels = self.bitmapData;
    if (!pixels) {
        return NULL;
    }
    void *owner = (__bridge_retained void *)self;
    CGContextRef context = CGBitmapContextCreateWithData(
        pixels, (size_t)self.pixelsWide, (size_t)self.pixelsHigh, (size_t)self.bitsPerSample, (size_t)_bytesPerRow,
        _space.CGColorSpace, _info, release_bitmap_owner, owner);
    if (!context) {
        CFBridgingRelease(owner);
        return NULL;
    }
    if (self.size.width > 0 && self.size.height > 0) {
        CGContextScaleCTM(context, self.pixelsWide / self.size.width, self.pixelsHigh / self.size.height);
    }
    return context;
}

// MARK: Pixels

// Performs the access with the address of every sample of a pixel, which has whole bytes.
- (BOOL)samplesAtX:(NSInteger)x y:(NSInteger)y access:(void (^)(NSInteger index, unsigned char *sample))access {
    unsigned char *pixels = self.bitmapData;
    NSInteger bytes = self.bitsPerSample / 8;
    if (!pixels || x < 0 || y < 0 || x >= self.pixelsWide || y >= self.pixelsHigh || bytes == 0) {
        return NO;
    }
    NSInteger offset = x * _bitsPerPixel / 8;
    NSInteger skipped = !self.hasAlpha && [self alphaIsFirst] ? 1 : 0;
    for (NSInteger index = 0; index < _samplesPerPixel; ++index) {
        NSInteger position = offset + (index + skipped) * bytes;
        // The words are reversed, with the samples in them.
        if (bytes == 1 && (_info & kCGBitmapByteOrderMask) == kCGBitmapByteOrder32Little) {
            position ^= 3;
        } else if (bytes == 1 && (_info & kCGBitmapByteOrderMask) == kCGBitmapByteOrder16Little) {
            position ^= 1;
        }
        access(index, pixels + y * _bytesPerRow + position);
    }
    return YES;
}

- (uint32_t)read:(const unsigned char *)sample {
    NSUInteger order = _info & kCGBitmapByteOrderMask;
    if (self.bitsPerSample == 8) {
        return *sample;
    }
    if (self.bitsPerSample == 16) {
        uint16_t value;
        memcpy(&value, sample, sizeof(value));
        return order == kCGBitmapByteOrder16Little ? value : CFSwapInt16(value);
    }
    uint32_t value;
    memcpy(&value, sample, sizeof(value));
    return order == kCGBitmapByteOrder32Little ? value : CFSwapInt32(value);
}

- (void)write:(uint32_t)value to:(unsigned char *)sample {
    NSUInteger order = _info & kCGBitmapByteOrderMask;
    if (self.bitsPerSample == 8) {
        *sample = (unsigned char)value;
    } else if (self.bitsPerSample == 16) {
        uint16_t half = order == kCGBitmapByteOrder16Little ? (uint16_t)value : CFSwapInt16((uint16_t)value);
        memcpy(sample, &half, sizeof(half));
    } else {
        value = order == kCGBitmapByteOrder32Little ? value : CFSwapInt32(value);
        memcpy(sample, &value, sizeof(value));
    }
}

- (void)getPixel:(NSUInteger[])pixel atX:(NSInteger)x y:(NSInteger)y {
    [self samplesAtX:x y:y access:^(NSInteger index, unsigned char *sample) { pixel[index] = [self read:sample]; }];
}

- (void)setPixel:(NSUInteger[])pixel atX:(NSInteger)x y:(NSInteger)y {
    [self samplesAtX:x
                   y:y
              access:^(NSInteger index, unsigned char *sample) { [self write:(uint32_t)pixel[index] to:sample]; }];
}

- (CGFloat)component:(uint32_t)value {
    if (_info & kCGBitmapFloatComponents) {
        if (self.bitsPerSample == 16) {
            uint16_t half = (uint16_t)value;
            __fp16 number;
            memcpy(&number, &half, sizeof(number));
            return number;
        }
        float number;
        memcpy(&number, &value, sizeof(number));
        return number;
    }
    return value / (CGFloat)((1ull << self.bitsPerSample) - 1);
}

- (uint32_t)sample:(CGFloat)component {
    if (_info & kCGBitmapFloatComponents) {
        if (self.bitsPerSample == 16) {
            __fp16 number = (__fp16)component;
            uint16_t half;
            memcpy(&half, &number, sizeof(half));
            return half;
        }
        float number = (float)component;
        uint32_t value;
        memcpy(&value, &number, sizeof(value));
        return value;
    }
    return (uint32_t)llround(MIN(MAX(component, 0), 1) * ((1ull << self.bitsPerSample) - 1));
}

- (NSColor *)colorAtX:(NSInteger)x y:(NSInteger)y {
    NSMutableData *values = [NSMutableData dataWithLength:(NSUInteger)(_samplesPerPixel + 1) * sizeof(CGFloat)];
    CGFloat *samples = values.mutableBytes;
    if (![self samplesAtX:x
                        y:y
                   access:^(NSInteger index, unsigned char *sample) {
                       samples[index] = [self component:[self read:sample]];
                   }]) {
        return nil;
    }
    NSInteger colors = _samplesPerPixel - (self.hasAlpha ? 1 : 0);
    if (!self.hasAlpha) {
        samples[colors] = 1;
    } else if ([self alphaIsFirst]) {
        CGFloat alpha = samples[0];
        memmove(samples, samples + 1, (size_t)colors * sizeof(CGFloat));
        samples[colors] = alpha;
    }
    CGFloat alpha = samples[colors];
    for (NSInteger index = 0; index < colors && [self isPremultiplied] && alpha > 0; ++index) {
        samples[index] = _info & kCGBitmapFloatComponents ? samples[index] / alpha : MIN(samples[index] / alpha, 1);
    }
    return [NSColor colorWithColorSpace:_space components:samples count:colors + 1];
}

- (void)setColor:(NSColor *)color atX:(NSInteger)x y:(NSInteger)y {
    NSColor *converted = [color colorUsingColorSpace:_space];
    if (!converted) {
        return;
    }
    NSInteger colors = _samplesPerPixel - (self.hasAlpha ? 1 : 0);
    NSMutableData *values =
        [NSMutableData dataWithLength:(NSUInteger)MAX(converted.numberOfComponents, colors + 1) * sizeof(CGFloat)];
    CGFloat *components = values.mutableBytes;
    [converted getComponents:components];
    CGFloat alpha = components[colors];
    BOOL first = self.hasAlpha && [self alphaIsFirst];
    [self samplesAtX:x
                   y:y
              access:^(NSInteger index, unsigned char *sample) {
                  NSInteger component = first ? (index == 0 ? colors : index - 1) : index;
                  CGFloat value = components[component];
                  if (component < colors && [self isPremultiplied]) {
                      value *= alpha;
                  }
                  [self write:[self sample:value] to:sample];
              }];
}

- (void)colorizeByMappingGray:(CGFloat)middle
                      toColor:(NSColor *)middleColor
                 blackMapping:(NSColor *)black
                 whiteMapping:(NSColor *)white {
    black = black ?: NSColor.blackColor;
    white = white ?: NSColor.whiteColor;
    for (NSInteger y = 0; y < self.pixelsHigh; ++y) {
        for (NSInteger x = 0; x < self.pixelsWide; ++x) {
            NSColor *color = [self colorAtX:x y:y];
            NSColor *gray = [color colorUsingColorSpace:NSColorSpace.genericGrayColorSpace];
            if (!gray) {
                continue;
            }
            CGFloat values[2] = {0, 1};
            [gray getComponents:values];
            NSColor *mapped;
            if (!middleColor) {
                mapped = [black blendedColorWithFraction:values[0] ofColor:white];
            } else if (values[0] <= middle) {
                mapped = [black blendedColorWithFraction:middle > 0 ? values[0] / middle : 1 ofColor:middleColor];
            } else {
                mapped = [middleColor blendedColorWithFraction:middle < 1 ? (values[0] - middle) / (1 - middle) : 1
                                                       ofColor:white];
            }
            if (!mapped) {
                continue;
            }
            CGColorRef faded = CGColorCreateCopyWithAlpha(mapped.CGColor, values[1]);
            size_t count = CGColorGetNumberOfComponents(faded);
            NSColorSpace *space = [[NSColorSpace alloc] initWithCGColorSpace:CGColorGetColorSpace(faded)];
            [self setColor:[NSColor colorWithColorSpace:space
                                             components:CGColorGetComponents(faded)
                                                  count:(NSInteger)count]
                       atX:x
                         y:y];
            CGColorRelease(faded);
        }
    }
}

- (NSBitmapImageRep *)bitmapImageRepByRetaggingWithColorSpace:(NSColorSpace *)space {
    CGImageRef image = CGImageCreateCopyWithColorSpace(self.CGImage, space.CGColorSpace);
    NSBitmapImageRep *result = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);
    result.size = self.size;
    return result;
}

- (NSBitmapImageRep *)bitmapImageRepByConvertingToColorSpace:(NSColorSpace *)space renderingIntent:(NSInteger)intent {
    size_t width = (size_t)self.pixelsWide, height = (size_t)self.pixelsHigh;
    CGColorSpaceModel model = CGColorSpaceGetModel(space.CGColorSpace);
    CGImageAlphaInfo alpha = model == kCGColorSpaceModelRGB
                                 ? (self.hasAlpha ? kCGImageAlphaPremultipliedLast : kCGImageAlphaNoneSkipLast)
                                 : kCGImageAlphaNone;
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space.CGColorSpace, (CGBitmapInfo)alpha);
    if (!context) {
        return nil;
    }
    CGContextSetRenderingIntent(context, (CGColorRenderingIntent)intent);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), self.CGImage);
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    NSBitmapImageRep *result = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);
    result.size = self.size;
    return result;
}

// MARK: Files

- (id)valueForProperty:(NSString *)name {
    return _properties[name];
}

- (void)setProperty:(NSString *)name withValue:(id)value {
    if (!_properties) {
        _properties = [NSMutableDictionary new];
    }
    _properties[name] = value;
}

// NSBitmapImageFileType in its order.
static NSString *const file_types[] = {
    @"public.tiff", @"com.microsoft.bmp", @"com.compuserve.gif", @"public.jpeg", @"public.png", @"public.jpeg-2000",
};

+ (NSData *)representationOfImageRepsInArray:(NSArray<NSBitmapImageRep *> *)reps
                                   usingType:(NSUInteger)type
                                  properties:(NSDictionary *)options {
    if (reps.count == 0 || type >= sizeof(file_types) / sizeof(file_types[0])) {
        return nil;
    }
    BOOL several = type == 0 || type == 2;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, (__bridge CFStringRef)file_types[type], several ? reps.count : 1, NULL);
    if (!destination) {
        return nil;
    }
    for (NSBitmapImageRep *rep in several ? reps : @[ reps[0] ]) {
        NSMutableDictionary *all = rep->_properties.mutableCopy ?: [NSMutableDictionary dictionary];
        [all addEntriesFromDictionary:options ?: @{}];
        NSMutableDictionary *properties = [NSMutableDictionary dictionary];
        if (rep.size.width > 0 && rep.size.height > 0) {
            properties[(__bridge NSString *)kCGImagePropertyDPIWidth] = @(rep.pixelsWide / rep.size.width * 72);
            properties[(__bridge NSString *)kCGImagePropertyDPIHeight] = @(rep.pixelsHigh / rep.size.height * 72);
        }
        properties[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = all[@"NSImageCompressionFactor"];
        properties[(__bridge NSString *)kCGImageDestinationBackgroundColor] =
            (__bridge id)[all[@"NSImageFallbackBackgroundColor"] CGColor];
        // NSTIFFCompression has the numbers of the file format.
        NSNumber *method = all[@"NSImageCompressionMethod"];
        if (type == 0 && method) {
            properties[(__bridge NSString *)kCGImagePropertyTIFFDictionary] =
                @{(__bridge NSString *)kCGImagePropertyTIFFCompression : method};
        }
        if (type == 4 && [all[@"NSImageInterlaced"] boolValue]) {
            properties[(__bridge NSString *)kCGImagePropertyPNGDictionary] =
                @{(__bridge NSString *)kCGImagePropertyPNGInterlaceType : @1};
        }
        if (type == 3 && [all[@"NSImageProgressive"] boolValue]) {
            properties[(__bridge NSString *)kCGImagePropertyJFIFDictionary] =
                @{(__bridge NSString *)kCGImagePropertyJFIFIsProgressive : @YES};
        }
        CGImageRef image = rep.CGImage;
        if (image) {
            CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        }
    }
    BOOL written = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return written ? data : nil;
}

- (NSData *)representationUsingType:(NSUInteger)type properties:(NSDictionary *)properties {
    return [NSBitmapImageRep representationOfImageRepsInArray:@[ self ] usingType:type properties:properties];
}

+ (NSData *)TIFFRepresentationOfImageRepsInArray:(NSArray *)reps
                                usingCompression:(NSUInteger)compression
                                          factor:(float)factor {
    return [self representationOfImageRepsInArray:reps
                                        usingType:0
                                       properties:@{
                                           @"NSImageCompressionMethod" : @(compression),
                                           @"NSImageCompressionFactor" : @(factor)
                                       }];
}

+ (NSData *)TIFFRepresentationOfImageRepsInArray:(NSArray *)reps {
    return [self representationOfImageRepsInArray:reps usingType:0 properties:nil];
}

- (NSData *)TIFFRepresentation {
    return [NSBitmapImageRep TIFFRepresentationOfImageRepsInArray:@[ self ]];
}

- (NSData *)TIFFRepresentationUsingCompression:(NSUInteger)compression factor:(float)factor {
    return [NSBitmapImageRep TIFFRepresentationOfImageRepsInArray:@[ self ] usingCompression:compression factor:factor];
}

@end

@implementation NSCGImageSnapshotRep

- (instancetype)initWithCGImage:(CGImageRef)image size:(CGSize)size {
    if (!image) {
        return nil;
    }
    if ((self = [super init])) {
        _CGImage = CGImageRetain(image);
        [self takeFormat:image size:size];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NSCGImageSnapshotRep *copy = [super copyWithZone:zone];
    copy->_CGImage = CGImageRetain(_CGImage);
    return copy;
}

- (void)dealloc {
    CGImageRelease(_CGImage);
}

- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints {
    return _CGImage;
}

@end

// MARK: - Drawings

@implementation NSCustomImageRep

- (instancetype)initWithSize:(CGSize)size flipped:(BOOL)flipped drawingHandler:(BOOL (^)(CGRect rect))handler {
    if ((self = [super init])) {
        _drawingHandler = [handler copy];
        _flipped = flipped;
        self.size = size;
    }
    return self;
}

- (instancetype)initWithDrawSelector:(SEL)selector delegate:(id)delegate {
    if ((self = [super init])) {
        _drawSelector = selector;
        _delegate = delegate;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NSCustomImageRep *copy = [super copyWithZone:zone];
    copy->_drawingHandler = _drawingHandler;
    copy->_drawSelector = _drawSelector;
    copy->_delegate = _delegate;
    copy->_flipped = _flipped;
    return copy;
}

- (BOOL)draw {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    if (_flipped) {
        CGContextTranslateCTM(context, 0, self.size.height);
        CGContextScaleCTM(context, 1, -1);
    }
    __block BOOL drawn = NO;
    draw_into(context, _flipped, ^{
        if (self->_drawingHandler) {
            drawn = self->_drawingHandler((CGRect){CGPointZero, self.size});
        } else if ([self->_delegate respondsToSelector:self->_drawSelector]) {
            void (*draw)(id, SEL, id) = (void (*)(id, SEL, id))[self->_delegate methodForSelector:self->_drawSelector];
            draw(self->_delegate, self->_drawSelector, self);
            drawn = YES;
        }
    });
    CGContextRestoreGState(context);
    return drawn;
}

@end

@implementation NSPDFImageRep {
    CGPDFDocumentRef _document;
}

+ (NSArray<NSString *> *)imageTypes {
    return @[ @"com.adobe.pdf" ];
}

+ (BOOL)canInitWithData:(NSData *)data {
    return data.length >= 4 && memcmp(data.bytes, "%PDF", 4) == 0;
}

+ (instancetype)imageRepWithData:(NSData *)data {
    return [[self alloc] initWithData:data];
}

- (instancetype)initWithData:(NSData *)data {
    if (![NSPDFImageRep canInitWithData:data] || !(self = [super init])) {
        return nil;
    }
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    _document = CGPDFDocumentCreateWithProvider(provider);
    CGDataProviderRelease(provider);
    if (!_document || CGPDFDocumentGetNumberOfPages(_document) == 0) {
        return nil;
    }
    _PDFRepresentation = [data copy];
    self.size = self.bounds.size;
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NSPDFImageRep *copy = [super copyWithZone:zone];
    copy->_document = CGPDFDocumentRetain(_document);
    copy->_PDFRepresentation = _PDFRepresentation;
    copy->_currentPage = _currentPage;
    return copy;
}

- (void)dealloc {
    CGPDFDocumentRelease(_document);
}

- (NSInteger)pageCount {
    return (NSInteger)CGPDFDocumentGetNumberOfPages(_document);
}

- (CGPDFPageRef)page {
    return _currentPage >= 0 ? CGPDFDocumentGetPage(_document, (size_t)_currentPage + 1) : NULL;
}

- (CGRect)bounds {
    CGPDFPageRef page = [self page];
    return page ? CGPDFPageGetBoxRect(page, kCGPDFCropBox) : CGRectZero;
}

- (BOOL)draw {
    CGPDFPageRef page = [self page];
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGRect bounds = self.bounds;
    if (!page || !context || bounds.size.width <= 0 || bounds.size.height <= 0) {
        return NO;
    }
    CGContextSaveGState(context);
    CGContextScaleCTM(context, self.size.width / bounds.size.width, self.size.height / bounds.size.height);
    CGContextTranslateCTM(context, -bounds.origin.x, -bounds.origin.y);
    CGContextDrawPDFPage(context, page);
    CGContextRestoreGState(context);
    return YES;
}

@end
