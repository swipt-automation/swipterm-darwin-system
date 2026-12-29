#import "icns.h"
#import "swipterm.h"

@interface IFImage : NSObject
@property(readonly) CGImageRef CGImage;
@property(readonly) CGFloat scale;
@end

SWIPTERM_EXPORT
@interface ISIcns : NSObject
@property(nonatomic, readonly) NSData *data;
@property(nonatomic, readonly) uint32_t type;
@end

@implementation ISIcns

+ (instancetype)icnsWithType:(uint32_t)type images:(NSArray<IFImage *> *)images {
    static const struct {
        size_t points;
        uint32_t standard, retina;
    } sizes[] = {
        {16, 'ic04', 'ic11'}, {32, 'ic05', 'ic12'}, {128, 'ic07', 'ic13'}, {256, 'ic08', 'ic14'}, {512, 'ic09', 'ic10'},
    };

    enum { count = sizeof(sizes) / sizeof(*sizes) };

    IFImage *slots[count][2] = {};

    for (IFImage *image in images) {
        CGImageRef cg = image.CGImage;
        CGFloat scale = image.scale;
        if (!cg || (scale != 1 && scale != 2) || CGImageGetHeight(cg) != CGImageGetWidth(cg)) {
            return nil;
        }
        size_t pixels = CGImageGetWidth(cg);
        size_t i = 0;
        while (i + 1 < count && pixels >= sizes[i + 1].points * scale) {
            ++i;
        }
        IFImage *existing = slots[i][(size_t)scale - 1];
        if (!existing || pixels < CGImageGetWidth(existing.CGImage)) {
            slots[i][(size_t)scale - 1] = image;
        }
    }

    // IconServices requests representations in ascending point size, then scale.
    // Insertion order affects the enumeration of colliding element types.
    NSMutableDictionary *chunks = [NSMutableDictionary new];
    for (size_t i = 0; i < count; ++i) {
        for (size_t scale = 1; scale <= 2; ++scale) {
            IFImage *image = slots[i][scale - 1];
            if (!image) {
                continue;
            }
            CGImageRef cg = image.CGImage;
            size_t pixels = CGImageGetWidth(cg);
            NSNumber *key = @(scale == 1 ? sizes[i].standard : sizes[i].retina);
            size_t width = sizes[i].points * scale;
            CGImageRef scaled = NULL;
            if (pixels != width) {
                CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                CGContextRef context = CGBitmapContextCreate(
                    NULL, width, width, 8, 0, space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
                CGColorSpaceRelease(space);
                if (!context) {
                    return nil;
                }
                CGContextDrawImage(context, CGRectMake(0, 0, width, width), cg);
                scaled = CGBitmapContextCreateImage(context);
                CGContextRelease(context);
                if (!scaled) {
                    return nil;
                }
                cg = scaled;
            }
            NSData *bytes = scale == 1 && width <= 32 ? encode_argb(cg) : encode_png(cg);
            if (scaled) {
                CGImageRelease(scaled);
            }
            if (!bytes) {
                return nil;
            }
            chunks[key] = bytes;
        }
    }
    ISIcns *result = [self new];
    result->_type = type;
    result->_data = icns_data(type, chunks);
    return result;
}

@end
