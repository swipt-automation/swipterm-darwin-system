#import "color.h"

SWIPTERM_EXPORT NSString *const NSCalibratedRGBColorSpace = @"NSCalibratedRGBColorSpace";
SWIPTERM_EXPORT NSString *const NSCalibratedWhiteColorSpace = @"NSCalibratedWhiteColorSpace";
SWIPTERM_EXPORT NSString *const NSCustomColorSpace = @"NSCustomColorSpace";

@implementation NSColorSpace

- (instancetype)initWithCGColorSpace:(CGColorSpaceRef)space {
    if (!space) {
        return nil;
    }
    self = [super init];
    if (self) {
        _CGColorSpace = CGColorSpaceRetain(space);
    }
    return self;
}

- (void)dealloc {
    CGColorSpaceRelease(_CGColorSpace);
}

+ (instancetype)specialColorSpaceWithID:(int)identifier {
    CGColorSpaceRef space;
    switch (identifier) {
    case 1:
        space = CGColorSpaceCreateWithName(kCGColorSpaceGenericRGB);
        break;
    case 2:
        space = CGColorSpaceCreateWithName(kCGColorSpaceGenericGray);
        break;
    case 3:
        space = CGColorSpaceCreateWithName(kCGColorSpaceGenericCMYK);
        break;
    case 4:
        space = CGColorSpaceCreateDeviceRGB();
        break;
    case 5:
        space = CGColorSpaceCreateDeviceGray();
        break;
    case 6:
        space = CGColorSpaceCreateDeviceCMYK();
        break;
    case 7:
        space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        break;
    case 8:
        space = CGColorSpaceCreateWithName(kCGColorSpaceAdobeRGB1998);
        break;
    case 9:
        space = CGColorSpaceCreateWithName(kCGColorSpaceGenericGrayGamma2_2);
        break;
    case 12:
        space = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
        break;
    case 13:
        space = CGColorSpaceCreateWithName(kCGColorSpaceDCIP3);
        break;
    case 14:
        space = CGColorSpaceCreateWithName(kCGColorSpaceExtendedSRGB);
        break;
    case 15:
        space = CGColorSpaceCreateWithName(kCGColorSpaceExtendedGray);
        break;
    default:
        return nil;
    }
    NSColorSpace *result = [[self alloc] initWithCGColorSpace:space];
    if (result) {
        result->_identifier = identifier;
    }
    CGColorSpaceRelease(space);
    return result;
}

+ (instancetype)genericRGBColorSpace {
    return [self specialColorSpaceWithID:1];
}

+ (instancetype)genericGrayColorSpace {
    return [self specialColorSpaceWithID:2];
}

+ (instancetype)genericCMYKColorSpace {
    return [self specialColorSpaceWithID:3];
}

+ (instancetype)deviceRGBColorSpace {
    return [self specialColorSpaceWithID:4];
}

+ (instancetype)deviceGrayColorSpace {
    return [self specialColorSpaceWithID:5];
}

+ (instancetype)deviceCMYKColorSpace {
    return [self specialColorSpaceWithID:6];
}

+ (instancetype)sRGBColorSpace {
    return [self specialColorSpaceWithID:7];
}

+ (instancetype)adobeRGB1998ColorSpace {
    return [self specialColorSpaceWithID:8];
}

+ (instancetype)genericGamma22GrayColorSpace {
    return [self specialColorSpaceWithID:9];
}

+ (instancetype)displayP3ColorSpace {
    return [self specialColorSpaceWithID:12];
}

+ (instancetype)extendedSRGBColorSpace {
    return [self specialColorSpaceWithID:14];
}

+ (instancetype)extendedGenericGamma22GrayColorSpace {
    return [self specialColorSpaceWithID:15];
}

+ (NSArray<NSColorSpace *> *)availableColorSpacesWithModel:(NSInteger)model {
    NSMutableArray *spaces = [NSMutableArray new];
    for (int identifier = 1; identifier <= 15; ++identifier) {
        NSColorSpace *space = [self specialColorSpaceWithID:identifier];
        if (space && space.colorSpaceModel == model) {
            [spaces addObject:space];
        }
    }
    return spaces;
}

- (instancetype)initWithICCProfileData:(NSData *)data {
    CGColorSpaceRef space = data ? CGColorSpaceCreateWithICCData((__bridge CFDataRef)data) : nullptr;
    self = [self initWithCGColorSpace:space];
    CGColorSpaceRelease(space);
    return self;
}

- (NSData *)ICCProfileData {
    return CFBridgingRelease(CGColorSpaceCopyICCData(_CGColorSpace));
}

- (NSString *)localizedName {
    static NSString *const names[] = {
        [1] = @"Generic RGB",
        [2] = @"Generic Gray",
        [3] = @"Generic CMYK",
        [4] = @"Device RGB",
        [5] = @"Device Gray",
        [6] = @"Device CMYK",
        [7] = @"sRGB IEC61966-2.1",
        [8] = @"Adobe RGB (1998)",
        [9] = @"Generic Gray Gamma 2.2 Profile",
        [12] = @"Display P3",
        [13] = @"SMPTE RP 431-2-2007 DCI (P3)",
        [14] = @"sRGB IEC61966-2.1",
        [15] = @"Generic Gray Gamma 2.2 Profile",
    };
    NSString *name = _identifier < (int)(sizeof(names) / sizeof(names[0])) ? names[_identifier] : nil;
    return name ?: CFBridgingRelease(CGColorSpaceCopyName(_CGColorSpace));
}

- (NSString *)description {
    BOOL extended = _identifier == 14 || _identifier == 15;
    return [NSString stringWithFormat:@"%@%@ colorspace", self.localizedName, extended ? @" (extended)" : @""];
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    int identifier = [coder decodeIntForKey:[coder containsValueForKey:@"NSSpaceID"] ? @"NSSpaceID" : @"NSID"];
    if (identifier) {
        return [NSColorSpace specialColorSpaceWithID:identifier];
    }
    NSData *profile = [coder decodeObjectOfClass:NSData.class forKey:@"NSICC"];
    if (!profile) {
        return nil;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithICCData((__bridge CFDataRef)profile);
    self = [self initWithCGColorSpace:space];
    CGColorSpaceRelease(space);
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    if (_identifier) {
        [coder encodeInt:_identifier forKey:_identifier > 9 ? @"NSSpaceID" : @"NSID"];
    }
    if (!_identifier || _identifier > 6) {
        NSData *profile = CFBridgingRelease(CGColorSpaceCopyICCData(_CGColorSpace));
        if (profile) {
            [coder encodeObject:profile forKey:@"NSICC"];
        }
        if (self.colorSpaceModel != kCGColorSpaceModelRGB) {
            [coder encodeInteger:self.colorSpaceModel forKey:@"NSModel"];
        }
    }
}

- (NSInteger)numberOfColorComponents {
    return CGColorSpaceGetNumberOfComponents(_CGColorSpace);
}

- (NSInteger)colorSpaceModel {
    return CGColorSpaceGetModel(_CGColorSpace);
}

- (BOOL)isEqual:(id)other {
    return [other isKindOfClass:NSColorSpace.class] && CFEqual(_CGColorSpace, [other CGColorSpace]);
}

- (NSUInteger)hash {
    return CFHash(_CGColorSpace);
}

@end

SWIPTERM_EXPORT
@interface NSColorSpaceColor : NSColor
- (instancetype)initWithSpace:(NSColorSpace *)space components:(const CGFloat *)values name:(NSString *)name;
@end

SWIPTERM_EXPORT
@interface NSCalibratedRGBColor : NSColorSpaceColor
@end
@implementation NSCalibratedRGBColor
@end

@interface NSCalibratedWhiteColor : NSColorSpaceColor
@end
@implementation NSCalibratedWhiteColor
@end

@interface _NSTaggedPointerColor : NSColorSpaceColor
@end
@implementation _NSTaggedPointerColor
@end

@implementation NSCatalogColor {
    NSColor *_genericColor;
}

- (instancetype)initWithCatalogName:(NSString *)catalog colorName:(NSString *)name genericColor:(NSColor *)color {
    if ((self = [super init])) {
        _catalogNameComponent = catalog.copy;
        _colorNameComponent = name.copy;
        _genericColor = color;
    }
    return self;
}

+ (id)newWithCoder:(NSCoder *)coder zone:(NSZone *)zone {
    return [[self allocWithZone:zone] initWithCoder:coder];
}

- (NSColor *)resolvedColor {
    return _genericColor;
}

- (NSColorSpace *)colorSpace {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSString *)localizedCatalogNameComponent {
    return [_catalogNameComponent isEqual:@"System"] ? @"Developer" : _catalogNameComponent;
}

- (NSString *)localizedColorNameComponent {
    return _colorNameComponent;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"Catalog color: %@ %@", _catalogNameComponent, _colorNameComponent];
}

- (Class)classForCoder {
    return NSColor.class;
}

- (NSString *)colorSpaceName {
    return @"NSNamedColorSpace";
}

- (CGColorRef)CGColor {
    return self.resolvedColor.CGColor;
}

- (NSInteger)type {
    return 2;
}

- (NSColor *)colorUsingType:(NSInteger)type {
    if (type == 2) {
        return self;
    }
    return type == 0 ? [self.resolvedColor colorUsingType:type] : nil;
}

- (NSColor *)colorUsingColorSpace:(NSColorSpace *)space {
    return [self.resolvedColor colorUsingColorSpace:space];
}

- (BOOL)isEqual:(NSCatalogColor *)other {
    return self == other ||
           ([other isKindOfClass:NSCatalogColor.class] && [_catalogNameComponent isEqual:other.catalogNameComponent] &&
            [_colorNameComponent isEqual:other.colorNameComponent]);
}

- (NSUInteger)hash {
    return _catalogNameComponent.hash ^ _colorNameComponent.hash;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if (!coder.allowsKeyedCoding) {
        NSString *catalog = [coder decodeObject];
        NSString *name = [coder decodeObject];
        return [self initWithCatalogName:catalog colorName:name genericColor:[coder decodeObject]];
    }
    return [self initWithCatalogName:[coder decodeObjectOfClass:NSString.class forKey:@"NSCatalogName"]
                           colorName:[coder decodeObjectOfClass:NSString.class forKey:@"NSColorName"]
                        genericColor:[coder decodeObjectOfClass:NSColor.class forKey:@"NSColor"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeInt:6 forKey:@"NSColorSpace"];
    [coder encodeObject:_catalogNameComponent forKey:@"NSCatalogName"];
    [coder encodeObject:_colorNameComponent forKey:@"NSColorName"];
    [coder encodeObject:self.resolvedColor forKey:@"NSColor"];
}

@end

@interface NSCustomDynamicColor : NSDynamicNamedColor
@end

@implementation NSCustomDynamicColor {
    NSColor * (^_provider)(NSAppearance *);
}

- (instancetype)initWithName:(NSString *)name provider:(NSColor * (^)(NSAppearance *))provider {
    if ((self = [super initWithCatalogName:@"#$customDynamic"
                                 colorName:name ?: NSUUID.UUID.UUIDString
                              genericColor:nil])) {
        _provider = [provider copy];
    }
    return self;
}

- (NSColor *)resolvedColor {
    return [_provider(NSAppearance.currentDrawingAppearance) colorUsingType:0];
}

@end

SWIPTERM_EXPORT
@interface NSPatternColor : NSColor
@property(nonatomic, readonly) NSImage *patternImage;
@end

@implementation NSPatternColor {
    CGColorRef _color;
}

static void draw_pattern(void *info, CGContextRef context) {
    NSImage *image = (__bridge NSImage *)info;
    CGRect bounds = {.size = image.size};
    CGContextDrawImage(context, bounds, [image CGImageForProposedRect:nullptr context:nil hints:nil]);
}

- (instancetype)initWithPatternImage:(NSImage *)image {
    if (!image || !(self = [super init])) {
        return nil;
    }
    _patternImage = image;
    CGSize size = image.size;
    static const CGPatternCallbacks callbacks = {.drawPattern = draw_pattern};
    CGPatternRef pattern = CGPatternCreate((__bridge void *)image, (CGRect){.size = size}, CGAffineTransformIdentity,
                                           size.width, size.height, kCGPatternTilingConstantSpacing, true, &callbacks);
    CGColorSpaceRef space = CGColorSpaceCreatePattern(nullptr);
    _color = CGColorCreateWithPattern(space, pattern, (CGFloat[]){1});
    CGColorSpaceRelease(space);
    CGPatternRelease(pattern);
    return self;
}

- (void)dealloc {
    CGColorRelease(_color);
}

- (CGColorRef)CGColor {
    return _color;
}

- (NSColorSpace *)colorSpace {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSString *)colorSpaceName {
    return @"NSPatternColorSpace";
}

- (Class)classForCoder {
    return NSColor.class;
}

- (NSColor *)colorUsingType:(NSInteger)type {
    return type == 1 ? self : nil;
}

- (NSColor *)colorUsingColorSpace:(NSColorSpace *)space {
    return nil;
}

- (NSColor *)colorWithAlphaComponent:(CGFloat)alpha {
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"Pattern color: %@", _patternImage];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeInt:10 forKey:@"NSColorSpace"];
    [coder encodeObject:_patternImage forKey:@"NSImage"];
}

@end

@implementation NSDynamicNamedColor

- (CGColorRef)CGColor {
    return self.resolvedColor.CGColor;
}

@end

static void encode_components(NSCoder *coder, NSString *key, const CGFloat *v, NSInteger count) {
    NSMutableArray *parts = [NSMutableArray arrayWithCapacity:count];
    for (NSInteger i = 0; i < count; i++) {
        [parts addObject:[NSString stringWithFormat:@"%.10g", v[i]]];
    }
    NSData *data = [[parts componentsJoinedByString:@" "] dataUsingEncoding:NSASCIIStringEncoding];
    [coder encodeBytes:data.bytes length:data.length forKey:key];
}

@implementation NSColorSpaceColor {
    CGColorRef _color;
    NSColorSpace *_space;
    NSString *_spaceName;
}

- (instancetype)initWithSpace:(NSColorSpace *)space components:(const CGFloat *)values name:(NSString *)name {
    if ((self = [super init])) {
        _space = space;
        _spaceName = name;
        _color = CGColorCreate(space.CGColorSpace, values);
        if (!_color) {
            return nil;
        }
    }
    return self;
}

- (void)dealloc {
    CGColorRelease(_color);
}

- (NSColorSpace *)colorSpace {
    return _space;
}

- (NSString *)colorSpaceName {
    return _spaceName;
}

- (CGColorRef)CGColor {
    return _color;
}

- (BOOL)isEqual:(NSColor *)other {
    return self == other ||
           ([other isKindOfClass:NSColorSpaceColor.class] && CGColorEqualToColor(_color, other.CGColor));
}

- (NSUInteger)hash {
    return CFHash(_color);
}

- (Class)classForCoder {
    return NSColor.class;
}

- (NSInteger)type {
    return 0;
}

- (NSColor *)colorUsingType:(NSInteger)type {
    return type == 0 ? self : nil;
}

- (NSString *)description {
    NSMutableString *text = [NSMutableString
        stringWithString:[_spaceName isEqual:NSCustomColorSpace] ? _space.description : self.colorSpaceName];
    const CGFloat *values = CGColorGetComponents(_color);
    for (NSInteger index = 0; index < self.numberOfComponents; ++index) {
        [text appendFormat:@" %g", values[index]];
    }
    return text;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    BOOL gray = self.colorSpace.colorSpaceModel == kCGColorSpaceModelMonochrome;
    [coder encodeInt:gray ? 3 : 1 forKey:@"NSColorSpace"];
    NSColor *fallback = self;
    if ([self.colorSpaceName isEqual:NSCustomColorSpace]) {
        [coder encodeObject:self.colorSpace forKey:@"NSCustomColorSpace"];
        encode_components(coder, @"NSComponents", CGColorGetComponents(self.CGColor), self.numberOfComponents);
        [coder encodeDouble:[self isKindOfClass:_NSTaggedPointerColor.class] ? 1 : 0 forKey:@"NSLinearExposure"];
        fallback =
            [self colorUsingColorSpace:gray ? NSColorSpace.genericGrayColorSpace : NSColorSpace.genericRGBColorSpace];
    }
    if (fallback) {
        encode_components(coder, gray ? @"NSWhite" : @"NSRGB", CGColorGetComponents(fallback.CGColor),
                          fallback.numberOfComponents - (fallback.alphaComponent == 1));
    }
}

@end

static NSColor *component_color(NSColorSpace *space, const CGFloat *values, NSString *name) {
    if (!space) {
        return nil;
    }
    Class cls = NSColorSpaceColor.class;
    if (name == NSCalibratedRGBColorSpace) {
        cls = NSCalibratedRGBColor.class;
    }
    if (name == NSCalibratedWhiteColorSpace) {
        cls = NSCalibratedWhiteColor.class;
    }
    NSInteger count = space.numberOfColorComponents + 1;
    const int scales[] = {255, 256, 100};
    for (size_t i = 0; i < sizeof(scales) / sizeof(scales[0]); i++) {
        BOOL exact = YES;
        for (NSInteger j = 0; j < count; j++) {
            CGFloat n = values[j] * scales[i];
            if (n < 0 || n > scales[i] || n != round(n)) {
                exact = NO;
            }
        }
        if (exact && (i != 2 || count == 2 || (count == 4 && values[0] == values[1] && values[1] == values[2]))) {
            cls = _NSTaggedPointerColor.class;
            break;
        }
    }
    return [[cls alloc] initWithSpace:space components:values name:name];
}

static void hue_components(CGFloat hue, CGFloat s, CGFloat v, CGFloat a, CGFloat values[4]) {
    CGFloat h = (hue - floor(hue)) * 6;
    CGFloat x = v * (1 - s), y = v * (1 - s * (h - floor(h))), z = v * (1 - s * (1 - h + floor(h)));
    const CGFloat sectors[6][4] = {{v, z, x, a}, {y, v, x, a}, {x, v, z, a}, {x, y, v, a}, {z, x, v, a}, {v, x, y, a}};
    memcpy(values, sectors[(int)h % 6], sizeof(sectors[0]));
}

@implementation NSColor (AppKitColors)
@dynamic CGColor, colorSpace, colorSpaceName;
static BOOL ignores_alpha;

+ (BOOL)ignoresAlpha {
    return ignores_alpha;
}

+ (void)setIgnoresAlpha:(BOOL)value {
    ignores_alpha = value;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;
}

- (Class)classForCoder {
    return self.class;
}

- (Class)classForKeyedArchiver {
    return self.classForCoder;
}

- (NSInteger)type {
    NSString *name = self.colorSpaceName;
    if ([name isEqualToString:@"NSNamedColorSpace"]) {
        return 2;
    }
    if ([name isEqualToString:@"NSPatternColorSpace"]) {
        return 1;
    }
    return 0;
}

- (NSColor *)colorUsingType:(NSInteger)type {
    NSString *name = nil;
    switch (type) {
    case 0:
        name = NSCustomColorSpace;
        break;
    case 1:
        name = @"NSPatternColorSpace";
        break;
    case 2:
        name = @"NSNamedColorSpace";
        break;
    }
    return [self colorUsingColorSpaceName:name device:nil];
}

- (NSColor *)colorUsingColorSpaceName:(NSString *)name device:(NSDictionary *)device {
    return [name isEqualToString:self.colorSpaceName] ? self : nil;
}

- (NSInteger)numberOfComponents {
    return CGColorGetNumberOfComponents(self.CGColor);
}

- (void)getComponents:(CGFloat *)components {
    memcpy(components, CGColorGetComponents(self.CGColor), self.numberOfComponents * sizeof(CGFloat));
}

+ (NSColor *)colorWithColorSpace:(NSColorSpace *)space components:(const CGFloat *)values count:(NSInteger)count {
    if (count != space.numberOfColorComponents + 1) {
        return nil;
    }
    return component_color(space, values, NSCustomColorSpace);
}

+ (NSColor *)colorWithSRGBRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    return component_color(NSColorSpace.sRGBColorSpace, (CGFloat[]){r, g, b, a}, NSCustomColorSpace);
}

+ (NSColor *)colorWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    return [self colorWithSRGBRed:r green:g blue:b alpha:a];
}

+ (NSColor *)colorWithDisplayP3Red:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    return component_color(NSColorSpace.displayP3ColorSpace, (CGFloat[]){r, g, b, a}, NSCustomColorSpace);
}

+ (NSColor *)colorWithCalibratedRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    return component_color(NSColorSpace.genericRGBColorSpace, (CGFloat[]){r, g, b, a}, NSCalibratedRGBColorSpace);
}

+ (NSColor *)colorWithCalibratedWhite:(CGFloat)white alpha:(CGFloat)alpha {
    return component_color(NSColorSpace.genericGrayColorSpace, (CGFloat[]){white, alpha}, NSCalibratedWhiteColorSpace);
}

+ (NSColor *)colorWithCalibratedHue:(CGFloat)hue saturation:(CGFloat)s brightness:(CGFloat)v alpha:(CGFloat)a {
    CGFloat values[4];
    hue_components(hue, s, v, a, values);
    return component_color(NSColorSpace.genericRGBColorSpace, values, NSCalibratedRGBColorSpace);
}

+ (NSColor *)colorWithGenericGamma22White:(CGFloat)white alpha:(CGFloat)alpha {
    return component_color(NSColorSpace.genericGamma22GrayColorSpace, (CGFloat[]){white, alpha}, NSCustomColorSpace);
}

+ (NSColor *)colorWithWhite:(CGFloat)w alpha:(CGFloat)a {
    return [self colorWithGenericGamma22White:w alpha:a];
}

+ (NSColor *)blackColor {
    return [self colorWithWhite:0 alpha:1];
}

+ (NSColor *)whiteColor {
    return [self colorWithWhite:1 alpha:1];
}

+ (NSColor *)clearColor {
    return [self colorWithWhite:0 alpha:0];
}

+ (NSColor *)darkGrayColor {
    return [self colorWithWhite:1.0 / 3 alpha:1];
}

+ (NSColor *)lightGrayColor {
    return [self colorWithWhite:2.0 / 3 alpha:1];
}

+ (NSColor *)grayColor {
    return [self colorWithWhite:0.5 alpha:1];
}

+ (NSColor *)redColor {
    return [self colorWithSRGBRed:1 green:0 blue:0 alpha:1];
}

+ (NSColor *)greenColor {
    return [self colorWithSRGBRed:0 green:1 blue:0 alpha:1];
}

+ (NSColor *)blueColor {
    return [self colorWithSRGBRed:0 green:0 blue:1 alpha:1];
}

+ (NSColor *)cyanColor {
    return [self colorWithSRGBRed:0 green:1 blue:1 alpha:1];
}

+ (NSColor *)yellowColor {
    return [self colorWithSRGBRed:1 green:1 blue:0 alpha:1];
}

+ (NSColor *)magentaColor {
    return [self colorWithSRGBRed:1 green:0 blue:1 alpha:1];
}

+ (NSColor *)orangeColor {
    return [self colorWithSRGBRed:1 green:0.5 blue:0 alpha:1];
}

+ (NSColor *)purpleColor {
    return [self colorWithSRGBRed:0.5 green:0 blue:0.5 alpha:1];
}

+ (NSColor *)brownColor {
    return [self colorWithSRGBRed:0.6 green:0.4 blue:0.2 alpha:1];
}

+ (NSColor *)colorWithDeviceRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    return component_color(NSColorSpace.deviceRGBColorSpace, (CGFloat[]){r, g, b, a}, @"NSDeviceRGBColorSpace");
}

+ (NSColor *)colorWithDeviceWhite:(CGFloat)white alpha:(CGFloat)alpha {
    return component_color(NSColorSpace.deviceGrayColorSpace, (CGFloat[]){white, alpha}, @"NSDeviceWhiteColorSpace");
}

+ (NSColor *)colorWithDeviceCyan:(CGFloat)c magenta:(CGFloat)m yellow:(CGFloat)y black:(CGFloat)k alpha:(CGFloat)a {
    return component_color(NSColorSpace.deviceCMYKColorSpace, (CGFloat[]){c, m, y, k, a}, @"NSDeviceCMYKColorSpace");
}

+ (NSColor *)colorWithDeviceHue:(CGFloat)hue saturation:(CGFloat)s brightness:(CGFloat)v alpha:(CGFloat)a {
    CGFloat values[4];
    hue_components(hue, s, v, a, values);
    return component_color(NSColorSpace.deviceRGBColorSpace, values, @"NSDeviceRGBColorSpace");
}

+ (NSColor *)colorWithHue:(CGFloat)hue saturation:(CGFloat)s brightness:(CGFloat)v alpha:(CGFloat)a {
    return [self colorWithColorSpace:NSColorSpace.sRGBColorSpace hue:hue saturation:s brightness:v alpha:a];
}

+ (NSColor *)colorWithColorSpace:(NSColorSpace *)space
                             hue:(CGFloat)hue
                      saturation:(CGFloat)s
                      brightness:(CGFloat)v
                           alpha:(CGFloat)a {
    CGFloat values[4];
    hue_components(hue, s, v, a, values);
    return [self colorWithColorSpace:space components:values count:4];
}

+ (NSColor *)colorWithName:(NSString *)name dynamicProvider:(NSColor * (^)(NSAppearance *))provider {
    return [[NSCustomDynamicColor alloc] initWithName:name provider:provider];
}

+ (NSColor *)colorWithPatternImage:(NSImage *)image {
    return [[NSPatternColor alloc] initWithPatternImage:image];
}

+ (NSUInteger)currentControlTint {
    return 1;
}

+ (NSColor *)colorForControlTint:(NSUInteger)tint {
    switch (tint) {
    case 0:
    case 1:
        return self.blueControlTintColor;
    case 6:
        return self.graphiteControlTintColor;
    case 7:
        return self.clearControlTintColor;
    default:
        return nil;
    }
}

+ (NSArray<NSColor *> *)alternatingContentBackgroundColors {
    return @[ self.controlBackgroundColor, self.alternatingContentBackgroundColor ];
}

+ (NSArray<NSColor *> *)controlAlternatingRowBackgroundColors {
    return self.alternatingContentBackgroundColors;
}

+ (NSColor *)colorWithCGColor:(CGColorRef)color {
    if (!color) {
        return nil;
    }
    NSColorSpace *space = [[NSColorSpace alloc] initWithCGColorSpace:CGColorGetColorSpace(color)];
    return component_color(space, CGColorGetComponents(color), NSCustomColorSpace);
}

- (NSColor *)colorUsingColorSpace:(NSColorSpace *)space {
    if ([space isEqual:self.colorSpace]) {
        return self;
    }
    CGColorRef converted =
        CGColorCreateCopyByMatchingToColorSpace(space.CGColorSpace, kCGRenderingIntentDefault, self.CGColor, NULL);
    if (!converted) {
        return nil;
    }
    NSColor *color = component_color(space, CGColorGetComponents(converted), NSCustomColorSpace);
    CGColorRelease(converted);
    return color;
}

- (CGFloat)alphaComponent {
    return CGColorGetAlpha(self.CGColor);
}

- (void)raiseForSelector:(SEL)selector {
    [NSException raise:NSInvalidArgumentException
                format:@"*** -%@ not valid for the NSColor %@; need to first convert colorspace.",
                       NSStringFromSelector(selector), self];
}

- (CGFloat)componentAtIndex:(NSUInteger)index model:(CGColorSpaceModel)model selector:(SEL)selector {
    if (self.type != 0 || self.colorSpace.colorSpaceModel != model) {
        [self raiseForSelector:selector];
    }
    return CGColorGetComponents(self.CGColor)[index];
}

- (CGFloat)redComponent {
    return [self componentAtIndex:0 model:kCGColorSpaceModelRGB selector:_cmd];
}

- (CGFloat)greenComponent {
    return [self componentAtIndex:1 model:kCGColorSpaceModelRGB selector:_cmd];
}

- (CGFloat)blueComponent {
    return [self componentAtIndex:2 model:kCGColorSpaceModelRGB selector:_cmd];
}

- (CGFloat)whiteComponent {
    return [self componentAtIndex:0 model:kCGColorSpaceModelMonochrome selector:_cmd];
}

- (CGFloat)cyanComponent {
    return [self componentAtIndex:0 model:kCGColorSpaceModelCMYK selector:_cmd];
}

- (CGFloat)magentaComponent {
    return [self componentAtIndex:1 model:kCGColorSpaceModelCMYK selector:_cmd];
}

- (CGFloat)yellowComponent {
    return [self componentAtIndex:2 model:kCGColorSpaceModelCMYK selector:_cmd];
}

- (CGFloat)blackComponent {
    return [self componentAtIndex:3 model:kCGColorSpaceModelCMYK selector:_cmd];
}

- (void)getCyan:(CGFloat *)cyan
        magenta:(CGFloat *)magenta
         yellow:(CGFloat *)yellow
          black:(CGFloat *)black
          alpha:(CGFloat *)alpha {
    CGFloat *targets[] = {cyan, magenta, yellow, black, alpha};
    for (NSUInteger index = 0; index < 5; ++index) {
        CGFloat value = [self componentAtIndex:index model:kCGColorSpaceModelCMYK selector:_cmd];
        if (targets[index]) {
            *targets[index] = value;
        }
    }
}

- (void)getHue:(CGFloat *)hue saturation:(CGFloat *)saturation brightness:(CGFloat *)brightness alpha:(CGFloat *)alpha {
    CGFloat red = [self componentAtIndex:0 model:kCGColorSpaceModelRGB selector:_cmd];
    CGFloat green = self.greenComponent, blue = self.blueComponent;
    CGFloat high = MAX(red, MAX(green, blue)), range = high - MIN(red, MIN(green, blue));
    CGFloat sector = range == 0      ? 0
                     : high == red   ? (green - blue) / range
                     : high == green ? 2 + (blue - red) / range
                                     : 4 + (red - green) / range;
    if (hue) {
        *hue = (sector < 0 ? sector + 6 : sector) / 6;
    }
    if (saturation) {
        *saturation = high == 0 ? 0 : range / high;
    }
    if (brightness) {
        *brightness = high;
    }
    if (alpha) {
        *alpha = self.alphaComponent;
    }
}

- (CGFloat)hueComponent {
    CGFloat value;
    [self getHue:&value saturation:nullptr brightness:nullptr alpha:nullptr];
    return value;
}

- (CGFloat)saturationComponent {
    CGFloat value;
    [self getHue:nullptr saturation:&value brightness:nullptr alpha:nullptr];
    return value;
}

- (CGFloat)brightnessComponent {
    CGFloat value;
    [self getHue:nullptr saturation:nullptr brightness:&value alpha:nullptr];
    return value;
}

- (NSString *)catalogNameComponent {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSString *)colorNameComponent {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSString *)localizedCatalogNameComponent {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSString *)localizedColorNameComponent {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSImage *)patternImage {
    [self raiseForSelector:_cmd];
    return nil;
}

- (NSColor *)colorWithAlphaComponent:(CGFloat)alpha {
    NSColor *color = [self colorUsingType:0];
    CGFloat values[CGColorGetNumberOfComponents(color.CGColor)];
    [color getComponents:values];
    values[color.numberOfComponents - 1] = alpha;
    return component_color(color.colorSpace, values, color.colorSpaceName);
}

- (NSColor *)highlightWithLevel:(CGFloat)level {
    return [self blendedColorWithFraction:level ofColor:NSColor.highlightColor];
}

- (NSColor *)shadowWithLevel:(CGFloat)level {
    return [self blendedColorWithFraction:level ofColor:NSColor.shadowColor];
}

- (void)setFill {
    CGContextSetFillColorWithColor(NSGraphicsContext.currentContext.CGContext, self.CGColor);
}

- (void)setStroke {
    CGContextSetStrokeColorWithColor(NSGraphicsContext.currentContext.CGContext, self.CGColor);
}

- (void)set {
    [self setFill];
    [self setStroke];
}

- (void)drawSwatchInRect:(CGRect)rect {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    CGContextSetFillColorWithColor(context, self.CGColor);
    CGContextFillRect(context, rect);
    CGContextRestoreGState(context);
}

- (void)getRed:(CGFloat *)red green:(CGFloat *)green blue:(CGFloat *)blue alpha:(CGFloat *)alpha {
    if (red) {
        *red = self.redComponent;
    }
    if (green) {
        *green = self.greenComponent;
    }
    if (blue) {
        *blue = self.blueComponent;
    }
    if (alpha) {
        *alpha = self.alphaComponent;
    }
}

- (void)getWhite:(CGFloat *)white alpha:(CGFloat *)alpha {
    if (white) {
        *white = self.whiteComponent;
    }
    if (alpha) {
        *alpha = self.alphaComponent;
    }
}

- (NSColor *)blendedColorWithFraction:(CGFloat)fraction ofColor:(NSColor *)color {
    CGFloat a[4], b[4];
    NSColor *left = [self colorUsingColorSpace:NSColorSpace.genericRGBColorSpace];
    NSColor *right = [color colorUsingColorSpace:NSColorSpace.genericRGBColorSpace];
    if (!left || !right) {
        return nil;
    }
    [left getComponents:a];
    [right getComponents:b];
    fraction = MIN(1, MAX(0, fraction));
    for (size_t i = 0; i < 4; i++) {
        a[i] += (b[i] - a[i]) * fraction;
    }
    return [NSColor colorWithCalibratedRed:a[0] green:a[1] blue:a[2] alpha:a[3]];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if (!coder.allowsKeyedCoding) {
        float r, g, b, a;
        [coder decodeValuesOfObjCTypes:"ffff", &r, &g, &b, &a];
        return [NSColor colorWithCalibratedRed:r green:g blue:b alpha:a];
    }
    int code = [coder decodeIntForKey:@"NSColorSpace"];
    if (code == 6) {
        return [NSCatalogColor newWithCoder:coder zone:NSDefaultMallocZone()];
    }
    if (code == 10) {
        return [NSColor colorWithPatternImage:[coder decodeObjectOfClass:NSImage.class forKey:@"NSImage"]];
    }
    BOOL gray = code == 3 || code == 4;
    NSColorSpace *space = [coder decodeObjectOfClass:NSColorSpace.class forKey:@"NSCustomColorSpace"];
    if (!space) {
        space = [NSColorSpace specialColorSpaceWithID:code == 2 ? 4 : code == 4 ? 5 : gray ? 2 : 1];
    }
    NSString *key = [coder containsValueForKey:@"NSComponents"] ? @"NSComponents" : gray ? @"NSWhite" : @"NSRGB";
    NSUInteger length = 0;
    const uint8_t *bytes = [coder decodeBytesForKey:key returnedLength:&length];
    if (!bytes) {
        return nil;
    }
    NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSASCIIStringEncoding];
    NSScanner *scanner = [NSScanner scannerWithString:text];
    CGFloat values[5] = {0};
    NSInteger n = space.numberOfColorComponents;
    if (!space || n > 4) {
        return nil;
    }
    values[n] = 1;
    for (NSInteger i = 0; i <= n; i++) {
        [scanner scanDouble:values + i];
    }
    NSString *name = [coder containsValueForKey:@"NSCustomColorSpace"] ? NSCustomColorSpace
                     : gray                                            ? NSCalibratedWhiteColorSpace
                                                                       : NSCalibratedRGBColorSpace;
    return component_color(space, values, name);
}

// Concrete colors own their archive format. Subclasses may have no component color space.
- (void)encodeWithCoder:(NSCoder *)coder {
}

@end
