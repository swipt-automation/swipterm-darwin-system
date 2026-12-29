#import <ColorSync/ColorSync.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>
#import <sys/stat.h>

#define SIPS_VERSION "sips-316"

typedef enum {
    kUnknownFunction = 1,
    kMissingParameters = 2,
    kGetAndModify = 6,
    kExtractAndModify = 7,
    kVerifyAndModify = 8,
    kNoDestinationDirectory = 9,
    kDestinationNotFound = 10,
    kUnknownError = 13,
} FailureCode;

typedef enum {
    kGetProperty,
    kExtractProfile,
    kVerify,
    kModify,
    kOutput,
    kOneLine,
    kIgnored,
    kHelp,
    kHelpProperties,
    kVersion,
    kFormats,
} FunctionKind;

typedef struct {
    char letter;
    const char *name;
    const char *parameters;
    const char *help;
    FunctionKind kind;
} Function;

static const Function kFunctions[] = {
    {'g', "getProperty", "key", "Output the value of a property.", kGetProperty},
    {'x', "extractProfile", "profile", "Write the embedded profile to a file.", kExtractProfile},
    {'1', "oneLine", "", "Output each file on a single line.", kOneLine},
    {0, "verify", "", "Verify the file.", kVerify},
    {'s', "setProperty", "key value", "Set the value of a property.", kModify},
    {'d', "deleteProperty", "key", "Remove a property.", kModify},
    {'e', "embedProfile", "profile", "Embed a profile.", kModify},
    {'E', "embedProfileIfNone", "profile", "Embed a profile if there is none.", kModify},
    {'m', "matchTo", "profile", "Color match to a profile.", kModify},
    {'M', "matchToWithIntent", "profile intent", "Match perceptual | relative | saturation | absolute.", kModify},
    {0, "deleteColorManagementProperties", "", "Remove color properties from TIFF, PNG and Exif.", kModify},
    {'r', "rotate", "degreesCW", "Rotate clockwise.", kModify},
    {'f', "flip", "horizontal|vertical", "Mirror the image.", kModify},
    {'c', "cropToHeightWidth", "pixelsH pixelsW", "Crop to a size.", kModify},
    {0, "cropOffset", "offsetY offsetH", "Crop from the top left corner.", kModify},
    {'p', "padToHeightWidth", "pixelsH pixelsW", "Pad to a size.", kModify},
    {0, "padColor", "hexcolor", "Color to pad with, black by default.", kModify},
    {'z', "resampleHeightWidth", "pixelsH pixelsW", "Resample to a size.", kModify},
    {0, "resampleWidth", "pixelsW", "Resample to a width.", kModify},
    {0, "resampleHeight", "pixelsH", "Resample to a height.", kModify},
    {'Z', "resampleHeightWidthMax", "pixelsWH", "Resample so that the longest edge has a size.", kModify},
    {'i', "addIcon", "", "Add a Finder icon.", kModify},
    {0, "optimizeColorForSharing", "", "Optimize color for sharing.", kModify},
    {'o', "out", "file-or-directory", "Write to a file or directory.", kOutput},
    {0, "debug", "", "Enable debugging output.", kIgnored},
    {'h', "help", "", "Show help.", kHelp},
    {'H', "helpProperties", "", "Show help for properties.", kHelpProperties},
    {'v', "version", "", "Show the version.", kVersion},
    {0, "formats", "", "Show the read and write formats.", kFormats},
};

// The order in which "-g all" prints them.
static NSString *const kPropertyNames[] = {
    @"pixelWidth",    @"pixelHeight", @"typeIdentifier", @"format",    @"formatOptions", @"dpiWidth", @"dpiHeight",
    @"samplesPerPixel", @"bitsPerSample", @"hasAlpha",   @"space",     @"profile",       @"creation", @"make",
    @"model",         @"software",    @"description",    @"copyright", @"artist",
};

@interface Format : NSObject
@property NSString *type;
@property NSString *name;
@property BOOL writable;
@end

@implementation Format
@end

@interface Invocation : NSObject
@property const Function *function;
@property NSArray<NSString *> *parameters;
@end

@implementation Invocation

- (instancetype)initWithFunction:(const Function *)function parameters:(NSArray<NSString *> *)parameters {
    self = [super init];
    _function = function;
    _parameters = parameters;
    return self;
}

- (BOOL)is:(const char *)name {
    return strcmp(_function->name, name) == 0;
}

@end

static bool failed;

static void __attribute__((format(printf, 1, 2))) report_error(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    fputs("Error: ", stderr);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
    failed = true;
}

static void __attribute__((format(printf, 1, 2))) report_warning(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    fputs("Warning: ", stderr);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
}

static int fail(FailureCode code, NSString *message) {
    fflush(stdout);
    fprintf(stderr, "Error %d: %s\nTry 'sips --help' for help using this tool\n", code, message.UTF8String);
    return code;
}

static void print_usage_header(void) {
    puts("sips - scriptable image processing system.\n"
         "This tool is used to query or modify raster image files.\n");
}

static void print_help(void) {
    print_usage_header();
    puts("  Usages:\n    sips [image-functions] imagefile ... \n");
    for (size_t index = 0; index < sizeof(kFunctions) / sizeof(*kFunctions); index++) {
        const Function *function = &kFunctions[index];
        char letter[] = {'-', function->letter, ',', 0};
        printf("    %3s --%s %s\n", function->letter ? letter : "", function->name, function->parameters);
        printf("            %s\n", function->help);
    }
}

static void print_property_help(void) {
    print_usage_header();
    puts("  Special property keys: \n"
         "    all                  binary data\n"
         "    allxml               binary data\n"
         "\n"
         "  Image property keys: \n"
         "    dpiHeight            float\n"
         "    dpiWidth             float\n"
         "    pixelHeight          integer (read-only)\n"
         "    pixelWidth           integer (read-only)\n"
         "    typeIdentifier       string (read-only)\n"
         "    format               string jpeg | tiff | png | gif | jp2 | pict | bmp | qtif | psd | sgi | tga\n"
         "    formatOptions        string default | [low|normal|high|best|<percent>] | [lzw|packbits]\n"
         "    space                string (read-only)\n"
         "    samplesPerPixel      integer (read-only)\n"
         "    bitsPerSample        integer (read-only)\n"
         "    creation             string (read-only)\n"
         "    make                 string\n"
         "    model                string\n"
         "    software             string (read-only)\n"
         "    description          string\n"
         "    copyright            string\n"
         "    artist               string\n"
         "    profile              binary data\n"
         "    hasAlpha             boolean (read-only)");
}

static NSArray<Format *> *image_formats(void) {
    static NSArray<Format *> *formats;
    if (formats != nil) {
        return formats;
    }
    NSMutableSet<NSString *> *types =
        [NSMutableSet setWithArray:CFBridgingRelease(CGImageSourceCopyTypeIdentifiers())];
    [types addObject:UTTypePDF.identifier];
    [types addObject:UTTypeSVG.identifier];
    NSArray<NSString *> *writable = CFBridgingRelease(CGImageDestinationCopyTypeIdentifiers());
    NSMutableArray<Format *> *result = [NSMutableArray array];
    for (NSString *type in [types.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
        Format *format = [[Format alloc] init];
        format.type = type;
        format.name = [UTType typeWithIdentifier:type].preferredFilenameExtension;
        format.writable = [writable containsObject:type];
        [result addObject:format];
    }
    formats = result;
    return formats;
}

static void print_formats(void) {
    int type_width = 0, name_width = 0;
    for (Format *format in image_formats()) {
        type_width = MAX(type_width, (int)format.type.length);
        name_width = MAX(name_width, (int)format.name.length);
    }
    puts("Supported Formats:");
    for (int column = 0; column < type_width + name_width + (int)strlen("Writable") + 2; column++) {
        putchar('-');
    }
    putchar('\n');
    for (Format *format in image_formats()) {
        printf("%-*s %-*s %s\n", type_width, format.type.UTF8String, name_width, format.name.UTF8String ?: "--",
               format.writable ? "Writable" : "");
    }
}

static NSString *type_with_format_name(NSString *name) {
    for (Format *format in image_formats()) {
        if ([format.name isEqualToString:name] || [format.type isEqualToString:name]) {
            return format.type;
        }
    }
    return nil;
}

// A PDF page or an SVG document, which are rendered at the size they are resampled to.
typedef struct {
    CGSize (*canvas_size)(void *document);
    void (*draw)(CGContextRef context, void *document);
    void (*release)(void *document);
    void *document;
} VectorImage;

static CGRect pdf_box(CGPDFDocumentRef document) {
    return CGPDFPageGetBoxRect(CGPDFDocumentGetPage(document, 1), kCGPDFCropBox);
}

static CGSize pdf_canvas_size(void *document) {
    return pdf_box(document).size;
}

static void pdf_draw(CGContextRef context, void *document) {
    CGRect box = pdf_box(document);
    CGContextTranslateCTM(context, -box.origin.x, -box.origin.y);
    CGContextDrawPDFPage(context, CGPDFDocumentGetPage(document, 1));
}

static bool vector_image_open(NSURL *url, NSString *type, VectorImage *image) {
    *image = (VectorImage){};
    if ([type isEqualToString:UTTypePDF.identifier]) {
        CGPDFDocumentRef document = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
        if (document != NULL && CGPDFDocumentGetNumberOfPages(document) == 0) {
            CGPDFDocumentRelease(document);
            document = NULL;
        }
        *image = (VectorImage){pdf_canvas_size, pdf_draw, (void (*)(void *))CGPDFDocumentRelease, document};
    } else if ([type isEqualToString:UTTypeSVG.identifier]) {
        void *library = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_LAZY);
        void *(*create)(CFURLRef, CFDictionaryRef) =
            library ? (void *(*)(CFURLRef, CFDictionaryRef))dlsym(library, "CGSVGDocumentCreateFromURL") : NULL;
        if (create != NULL) {
            *image = (VectorImage){
                (CGSize(*)(void *))dlsym(library, "CGSVGDocumentGetCanvasSize"),
                (void (*)(CGContextRef, void *))dlsym(library, "CGContextDrawSVGDocument"),
                (void (*)(void *))dlsym(library, "CGSVGDocumentRelease"),
                create((__bridge CFURLRef)url, NULL),
            };
        }
    }
    return image->document != NULL;
}

// Without a size for both sides the image is rendered at its own size and resampled later.
static CGImageRef vector_image_render(VectorImage *image, CGSize requested) {
    CGSize canvas = image->canvas_size(image->document);
    CGFloat horizontal = 1, vertical = 1;
    if (canvas.width > 0 && canvas.height > 0 && requested.width > 0 && requested.height > 0) {
        horizontal = requested.width / canvas.width;
        vertical = requested.height / canvas.height;
        if (requested.width == requested.height) {
            horizontal = vertical = requested.width / MAX(canvas.width, canvas.height);
        }
    }
    CGColorSpaceRef space =
        CGColorSpaceCreateWithName(image->draw == pdf_draw ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB);
    CGContextRef context =
        CGBitmapContextCreate(NULL, (size_t)round(canvas.width * horizontal), (size_t)round(canvas.height * vertical),
                              8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (context == NULL) {
        return NULL;
    }
    CGContextScaleCTM(context, horizontal, vertical);
    image->draw(context, image->document);
    CGImageRef result = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return result;
}

static bool image_has_transparency(CGImageRef image) {
    // Like Apple's, this includes the bytes that pad each row, so most widths count as transparent.
    NSData *data = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(image)));
    const uint8_t *bytes = data.bytes;
    for (size_t index = 3; index < data.length; index += 4) {
        if (bytes[index] != UINT8_MAX) {
            return true;
        }
    }
    return false;
}

@interface ImageFile : NSObject
@property NSURL *url;
@property id source;
@property NSString *type;
@end

@implementation ImageFile

- (instancetype)initWithPath:(NSString *)path {
    self = [super init];
    _url = [NSURL fileURLWithPath:path isDirectory:NO];
    _source = CFBridgingRelease(CGImageSourceCreateWithURL((__bridge CFURLRef)_url, NULL));
    if (_source == nil) {
        return nil;
    }
    _type = (__bridge NSString *)CGImageSourceGetType((__bridge CGImageSourceRef)_source)
                ?: type_with_format_name(path.pathExtension) ?: path.pathExtension;
    return self;
}

- (CGImageRef)createImageWithSize:(CGSize)size {
    CGImageRef image = CGImageSourceCreateImageAtIndex((__bridge CGImageSourceRef)_source, 0, NULL);
    VectorImage vector;
    if (image == NULL && vector_image_open(_url, _type, &vector)) {
        image = vector_image_render(&vector, size);
        vector.release(vector.document);
    }
    return image;
}

- (NSDictionary *)imageProperties {
    NSDictionary *properties =
        CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex((__bridge CGImageSourceRef)_source, 0, NULL));
    VectorImage vector;
    if (!vector_image_open(_url, _type, &vector)) {
        return properties;
    }
    CGSize size = vector.canvas_size(vector.document);
    NSMutableDictionary *result = [@{
        (id)kCGImagePropertyPixelWidth : [NSNumber numberWithDouble:size.width],
        (id)kCGImagePropertyPixelHeight : [NSNumber numberWithDouble:size.height],
    } mutableCopy];
    if (vector.draw == pdf_draw) {
        CGImageRef image = vector_image_render(&vector, CGSizeZero);
        result[(id)kCGImagePropertyHasAlpha] = [NSNumber numberWithBool:image != NULL && image_has_transparency(image)];
        CGImageRelease(image);
        NSMutableDictionary *tiff = [NSMutableDictionary dictionary];
        CGPDFDictionaryRef information = CGPDFDocumentGetInfo(vector.document);
        CGPDFStringRef string;
        if (information != NULL && CGPDFDictionaryGetString(information, "CreationDate", &string)) {
            NSDate *date = CFBridgingRelease(CGPDFStringCopyDate(string));
            tiff[(id)kCGImagePropertyTIFFDateTime] = date.description;
        }
        if (information != NULL && CGPDFDictionaryGetString(information, "Creator", &string)) {
            tiff[(id)kCGImagePropertyTIFFArtist] = CFBridgingRelease(CGPDFStringCopyTextString(string));
        }
        if (information != NULL && CGPDFDictionaryGetString(information, "Producer", &string)) {
            tiff[(id)kCGImagePropertyTIFFSoftware] = CFBridgingRelease(CGPDFStringCopyTextString(string));
        }
        if (tiff.count > 0) {
            result[(id)kCGImagePropertyTIFFDictionary] = tiff;
        }
    }
    vector.release(vector.document);
    return result;
}

- (NSData *)copyProfile {
    CGImageRef image = [self createImageWithSize:CGSizeZero];
    if (image == NULL) {
        return nil;
    }
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    NSData *profile = space != NULL ? CFBridgingRelease(CGColorSpaceCopyICCData(space)) : nil;
    CGImageRelease(image);
    return profile;
}

- (NSDictionary<NSString *, id> *)properties {
    NSMutableDictionary<NSString *, id> *result = [NSMutableDictionary dictionary];
    result[@"path"] = _url.path;
    result[@"typeIdentifier"] = _type;
    result[@"format"] = _type;
    for (Format *format in image_formats()) {
        if ([format.type isEqualToString:_type] && format.name != nil) {
            result[@"format"] = format.name;
        }
    }
    result[@"formatOptions"] = @"default";
    NSDictionary *image = self.imageProperties;
    if (image == nil) {
        image = @{};
    }
    result[@"pixelWidth"] = image[(id)kCGImagePropertyPixelWidth];
    result[@"pixelHeight"] = image[(id)kCGImagePropertyPixelHeight];
    result[@"bitsPerSample"] = image[(id)kCGImagePropertyDepth];
    result[@"hasAlpha"] = image[(id)kCGImagePropertyHasAlpha] ?: @NO;
    result[@"dpiWidth"] = image[(id)kCGImagePropertyDPIWidth] ?: [NSNumber numberWithFloat:72];
    result[@"dpiHeight"] = image[(id)kCGImagePropertyDPIHeight] ?: [NSNumber numberWithFloat:72];
    NSString *space = image[(id)kCGImagePropertyColorModel];
    if (space != nil) {
        result[@"space"] = space;
        int samples = [@{
            (id)kCGImagePropertyColorModelRGB : @3,
            (id)kCGImagePropertyColorModelLab : @3,
            (id)kCGImagePropertyColorModelGray : @1,
            (id)kCGImagePropertyColorModelCMYK : @4,
        }[space] intValue] +
                      [result[@"hasAlpha"] boolValue];
        if (samples > 0) {
            result[@"samplesPerPixel"] = @(samples);
        }
    }
    NSDictionary *tiff = image[(id)kCGImagePropertyTIFFDictionary];
    result[@"creation"] = tiff[(id)kCGImagePropertyTIFFDateTime];
    result[@"make"] = tiff[(id)kCGImagePropertyTIFFMake];
    result[@"model"] = tiff[(id)kCGImagePropertyTIFFModel];
    result[@"software"] = tiff[(id)kCGImagePropertyTIFFSoftware];
    result[@"description"] = tiff[(id)kCGImagePropertyTIFFImageDescription];
    result[@"copyright"] = tiff[(id)kCGImagePropertyTIFFCopyright];
    result[@"artist"] = tiff[(id)kCGImagePropertyTIFFArtist];
    result[@"TIFFWhitePoint"] = tiff[(id)kCGImagePropertyTIFFWhitePoint];
    result[@"TIFFPrimaryChromaticities"] = tiff[(id)kCGImagePropertyTIFFPrimaryChromaticities];
    switch ([tiff[(id)kCGImagePropertyTIFFCompression] intValue]) {
        case 5:
            result[@"formatOptions"] = @"lzw";
            break;
        case 0x8005:
            result[@"formatOptions"] = @"pacbits";
            break;
    }
    NSDictionary *exif = image[(id)kCGImagePropertyExifDictionary];
    result[@"ExifColorSpace"] = exif[(id)kCGImagePropertyExifColorSpace];
    result[@"ExifGamma"] = exif[(id)kCGImagePropertyExifGamma];
    NSDictionary *png = image[(id)kCGImagePropertyPNGDictionary];
    result[@"PNGGamma"] = png[(id)kCGImagePropertyPNGGamma];
    result[@"PNGsRGBIntent"] = png[(id)kCGImagePropertyPNGsRGBIntent];
    result[@"PNGChromaticities"] = png[(id)kCGImagePropertyPNGChromaticities];
    if (image[(id)kCGImagePropertyProfileName] != nil) {
        result[@"profile"] = [self copyProfile];
    }
    return result;
}

@end

static NSString *profile_description(NSData *data) {
    ColorSyncProfileRef profile = ColorSyncProfileCreate((__bridge CFDataRef)data, NULL);
    if (profile == NULL) {
        return nil;
    }
    NSString *description = CFBridgingRelease(ColorSyncProfileCopyDescriptionString(profile));
    CFRelease(profile);
    return description;
}

static NSString *property_text(id value) {
    if (value == nil) {
        return @"<nil>";
    }
    if ([value isKindOfClass:NSString.class]) {
        return value;
    }
    if ([value isKindOfClass:NSData.class]) {
        return profile_description(value) ?: [NSString stringWithFormat:@"%lu bytes", (unsigned long)[value length]];
    }
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
            return [value boolValue] ? @"yes" : @"no";
        }
        if (CFNumberIsFloatType((__bridge CFNumberRef)value)) {
            return [NSString stringWithFormat:@"%.3f", [value floatValue]];
        }
        return [NSString stringWithFormat:@"%ld", [value longValue]];
    }
    return @"???";
}

static void query(ImageFile *file, NSArray<Invocation *> *functions, bool one_line) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary<NSString *, id> *properties = file.properties;
    bool xml = false;
    for (Invocation *invocation in functions) {
        NSString *name = invocation.parameters.firstObject;
        if (invocation.function->kind == kExtractProfile) {
            NSData *profile = [file copyProfile];
            if (profile == nil) {
                report_error("No profile in image");
            } else if (![profile writeToFile:name atomically:NO]) {
                report_error("Cannot open file %s for writing", name.fileSystemRepresentation);
            }
        } else if (invocation.function->kind == kVerify) {
            continue;
        } else if ([name isEqualToString:@"all"]) {
            for (size_t index = 0; index < sizeof(kPropertyNames) / sizeof(*kPropertyNames); index++) {
                if (properties[kPropertyNames[index]] != nil) {
                    [names addObject:kPropertyNames[index]];
                }
            }
        } else if ([name isEqualToString:@"allxml"]) {
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:properties
                                                                      format:NSPropertyListXMLFormat_v1_0
                                                                     options:0
                                                                       error:NULL];
            fwrite(data.bytes, 1, data.length, stdout);
            xml = true;
        } else {
            [names addObject:name];
        }
    }
    if (xml) {
        return;
    }
    printf("%s%c", file.url.path.fileSystemRepresentation, one_line ? '|' : '\n');
    for (NSString *name in names) {
        printf("%s%s: %s%c", one_line ? "" : "  ", name.UTF8String, property_text(properties[name]).UTF8String,
               one_line ? '|' : '\n');
    }
    if (one_line) {
        putchar('\n');
    }
}

static CGColorSpaceRef create_profile_space(NSString *path) {
    ColorSyncProfileRef profile =
        ColorSyncProfileCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path isDirectory:NO], NULL);
    if (profile == NULL) {
        report_error("Profile at %s cannot be opened", path.fileSystemRepresentation);
        return NULL;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithColorSyncProfile(profile, NULL);
    CFRelease(profile);
    return space;
}

// Tags the pixels with another profile of the same model without converting them. NULL removes the profile.
static CGImageRef create_retagged_image(CGImageRef image, CGColorSpaceRef space) {
    CGColorSpaceRef current = CGImageGetColorSpace(image);
    if (current == NULL) {
        return NULL;
    }
    CGColorSpaceModel model = CGColorSpaceGetModel(current);
    CGColorSpaceRef base = CGColorSpaceRetain(space);
    if (base == NULL) {
        base = model == kCGColorSpaceModelMonochrome ? CGColorSpaceCreateDeviceGray()
               : model == kCGColorSpaceModelRGB      ? CGColorSpaceCreateDeviceRGB()
               : model == kCGColorSpaceModelCMYK     ? CGColorSpaceCreateDeviceCMYK()
                                                     : NULL;
    }
    if (base == NULL || CGColorSpaceGetModel(base) != model) {
        CGColorSpaceRelease(base);
        return NULL;
    }
    CGImageRef result = CGImageCreateCopyWithColorSpace(image, base);
    CGColorSpaceRelease(base);
    return result;
}

static bool image_has_profile(CGImageRef image) {
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    if (space != NULL && CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed) {
        space = CGColorSpaceGetBaseColorSpace(space);
    }
    NSData *profile = space != NULL ? CFBridgingRelease(CGColorSpaceCopyICCData(space)) : nil;
    return profile != nil;
}

static CGAffineTransform rotate(CGAffineTransform transform, double degrees) {
    degrees = fmod(degrees, 360);
    if (degrees < 0) {
        degrees += 360;
    }
    // Multiples of 90 degrees must not leave rounding errors in the matrix.
    if (degrees == 90) {
        return CGAffineTransformConcat(CGAffineTransformMake(0, 1, -1, 0, 0, 0), transform);
    }
    if (degrees == 180) {
        return CGAffineTransformConcat(CGAffineTransformMake(-1, 0, 0, -1, 0, 0), transform);
    }
    if (degrees == 270) {
        return CGAffineTransformConcat(CGAffineTransformMake(0, -1, 1, 0, 0, 0), transform);
    }
    return CGAffineTransformRotate(transform, (float)(degrees * M_PI / 180));
}

// Moves the transformed rectangle to the origin and centers it on whole pixels.
static CGAffineTransform fit(CGAffineTransform transform, CGSize size, CGSize *result) {
    transform.tx = transform.ty = 0;
    float left = 0, right = 0, bottom = 0, top = 0;
    const CGPoint corners[] = {{size.width, 0}, {0, size.height}, {size.width, size.height}};
    for (size_t index = 0; index < sizeof(corners) / sizeof(*corners); index++) {
        CGPoint corner = CGPointApplyAffineTransform(corners[index], transform);
        left = MIN(left, (float)corner.x);
        right = MAX(right, (float)corner.x);
        bottom = MIN(bottom, (float)corner.y);
        top = MAX(top, (float)corner.y);
    }
    float width = right - left, height = top - bottom;
    *result = CGSizeMake((long)(width + 0.2), (long)(height + 0.2));
    transform.tx = ((float)result->width - width) / 2 - left;
    transform.ty = ((float)result->height - height) / 2 - bottom;
    return transform;
}

typedef struct {
    CGAffineTransform image;
    CGAffineTransform canvas;
    CGSize canvas_size;
    CGPoint canvas_offset;
    CGFloat pad[3];
    bool has_pad_color;
    CGColorSpaceRef space;
    CGColorRenderingIntent intent;
} Drawing;

// Declared by neither SDK. ImageIO of iOS 15 and later exports them.
CGImageRef CGImageCreateCopyWithParameters(CGImageRef image, CGColorRef background, const CGAffineTransform *transform,
                                           size_t width, size_t height, size_t bitsPerComponent, size_t bitsPerPixel,
                                           size_t bytesPerRow, CGColorSpaceRef space, CGBitmapInfo information,
                                           bool interpolate, CGColorRenderingIntent intent);
CFArrayRef CGImageSourceCopyTypeExtensions(CFStringRef type);
CGImageRef CGImageGetMask(CGImageRef image);
const CGFloat *CGImageGetMaskingColors(CGImageRef image);

static CGImageRef create_drawn_image(CGImageRef image, const Drawing *drawing) {
    CGSize source = CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image)), size;
    CGAffineTransform transform = fit(drawing->image, source, &size);
    if (drawing->canvas_size.width > 0) {
        CGSize canvas;
        fit(drawing->canvas, drawing->canvas_size, &canvas);
        if (!CGPointEqualToPoint(drawing->canvas_offset, CGPointZero)) {
            transform.tx -= drawing->canvas_offset.x;
            transform.ty -= size.height - (drawing->canvas_offset.y + canvas.height);
        } else {
            transform.tx += (canvas.width - size.width) / 2;
            transform.ty += (canvas.height - size.height) / 2;
        }
        size = canvas;
    }
    CGColorSpaceRef space = drawing->space ?: CGImageGetColorSpace(image);
    if (space != NULL && CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed) {
        space = CGColorSpaceGetBaseColorSpace(space);
    }
    if (space == NULL) {
        return NULL;
    }
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    bool has_alpha = CGImageGetMask(image) != NULL || CGImageGetMaskingColors(image) != NULL ||
                     (alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst &&
                      alpha != kCGImageAlphaNoneSkipLast);
    CGBitmapInfo information = CGImageGetBitmapInfo(image) & kCGBitmapFloatComponents;
    size_t component_bits = information != 0 ? 32 : 8;
    size_t pixel_bits = component_bits * (CGColorSpaceGetNumberOfComponents(space) + has_alpha);
    if (has_alpha) {
        information |= (CGBitmapInfo)kCGImageAlphaPremultipliedLast;
    }
    CGColorRef background =
        drawing->has_pad_color ? CGColorCreateSRGB(drawing->pad[0], drawing->pad[1], drawing->pad[2], 1) : NULL;
    CGImageRef result = CGImageCreateCopyWithParameters(
        image, background, &transform, (size_t)size.width, (size_t)size.height, component_bits, pixel_bits,
        (size_t)size.width * pixel_bits / 8, space, information, true, drawing->intent);
    CGColorRelease(background);
    return result;
}

static bool set_format_option(NSString *option, NSMutableDictionary *properties, NSMutableDictionary *tiff) {
    NSString *quality = (id)kCGImageDestinationLossyCompressionQuality;
    NSNumber *level = @{@"low" : @0.25f, @"normal" : @0.5f, @"high" : @0.75f, @"best" : @1.0f}[option];
    if ([option isEqualToString:@"default"]) {
        [tiff removeObjectForKey:(id)kCGImagePropertyTIFFCompression];
        [properties removeObjectForKey:quality];
    } else if ([option isEqualToString:@"lzw"]) {
        tiff[(id)kCGImagePropertyTIFFCompression] = @5;
    } else if ([option isEqualToString:@"packbits"] || [option isEqualToString:@"pacbits"]) {
        tiff[(id)kCGImagePropertyTIFFCompression] = @0x8005;
    } else if ([option isEqualToString:@"noChromaSubSampling"]) {
        properties[@"kCGImageDestinationChromaSubSamplingX"] = @1;
        properties[@"kCGImageDestinationChromaSubSamplingY"] = @1;
    } else if (level != nil) {
        properties[quality] = level;
    } else {
        const char *text = option.UTF8String;
        char *end;
        float percent = strtof(text, &end);
        if (end == text || percent < 0 || percent > 100) {
            return false;
        }
        properties[quality] = [NSNumber numberWithFloat:percent / 100];
    }
    return true;
}

static bool parse_color(NSString *text, CGFloat color[3]) {
    const char *string = text.UTF8String;
    unsigned red, green, blue;
    if (strlen(string) != 6 || strspn(string, "0123456789abcdefABCDEF") != 6 ||
        sscanf(string, "%2x%2x%2x", &red, &green, &blue) != 3) {
        return false;
    }
    color[0] = red / 255.0;
    color[1] = green / 255.0;
    color[2] = blue / 255.0;
    return true;
}

// The size asked for by the resample functions, 0 for a side that follows the other one.
static CGSize requested_size(NSArray<Invocation *> *functions) {
    CGSize size = CGSizeZero;
    for (Invocation *invocation in functions) {
        double first = invocation.parameters.firstObject.floatValue;
        if ([invocation is:"resampleHeightWidthMax"]) {
            size = CGSizeMake(first, first);
        } else if ([invocation is:"resampleHeight"]) {
            size.height = first;
        } else if ([invocation is:"resampleWidth"]) {
            size.width = first;
        } else if ([invocation is:"resampleHeightWidth"]) {
            size = CGSizeMake(invocation.parameters[1].floatValue, first);
        }
    }
    return size;
}

static NSString *output_path_with_suffix(NSString *path, NSString *type, bool in_directory) {
    NSArray<NSString *> *extensions =
        CFBridgingRelease(CGImageSourceCopyTypeExtensions((__bridge CFStringRef)type));
    NSString *current = path.pathExtension;
    if (current.length == 0 || extensions.count == 0) {
        return path;
    }
    for (NSString *extension in extensions) {
        if ([extension caseInsensitiveCompare:current] == NSOrderedSame) {
            return path;
        }
    }
    NSString *expected = extensions.firstObject;
    if (!in_directory) {
        report_warning("Output file suffix should be %s", expected.UTF8String);
        return path;
    }
    report_warning("Output file suffix changed to %s", expected.UTF8String);
    return [path.stringByDeletingPathExtension stringByAppendingPathExtension:expected];
}

static bool modify(ImageFile *file, NSArray<Invocation *> *functions, NSString *output, bool in_directory) {
    CGImageRef image = [file createImageWithSize:requested_size(functions)];
    if (image == NULL) {
        report_error("Cannot extract image from file.");
        return false;
    }
    __block CGImageRef current = image;
    Drawing drawing = {
        .image = CGAffineTransformIdentity,
        .canvas = CGAffineTransformIdentity,
        .intent = kCGRenderingIntentDefault,
    };
    @try {
        const CGSize source = CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image));
        NSMutableDictionary *properties = [file.imageProperties mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *tiff = [properties[(id)kCGImagePropertyTIFFDictionary] mutableCopy] ?: [@{} mutableCopy];
        NSMutableDictionary *exif = [properties[(id)kCGImagePropertyExifDictionary] mutableCopy] ?: [@{} mutableCopy];
        NSMutableDictionary *png = [properties[(id)kCGImagePropertyPNGDictionary] mutableCopy] ?: [@{} mutableCopy];
        properties[(id)kCGImagePropertyTIFFDictionary] = tiff;
        properties[(id)kCGImagePropertyExifDictionary] = exif;
        properties[(id)kCGImagePropertyPNGDictionary] = png;
        NSDictionary<NSString *, NSString *> *texts = @{
            @"make" : (id)kCGImagePropertyTIFFMake,
            @"model" : (id)kCGImagePropertyTIFFModel,
            @"description" : (id)kCGImagePropertyTIFFImageDescription,
            @"copyright" : (id)kCGImagePropertyTIFFCopyright,
            @"artist" : (id)kCGImagePropertyTIFFArtist,
        };
        NSString *type = file.type;
        bool changed = false;
        for (Invocation *invocation in functions) {
            NSArray<NSString *> *parameters = invocation.parameters;
            NSString *first = parameters.firstObject, *second = parameters.count > 1 ? parameters[1] : nil;
            const char *name = invocation.function->name;
            bool embeds = [invocation is:"embedProfile"] || [invocation is:"embedProfileIfNone"];
            bool sets = [invocation is:"setProperty"], deletes = [invocation is:"deleteProperty"];
            float horizontal = 0, vertical = 0;
            if ([invocation is:"embedProfileIfNone"] && image_has_profile(current)) {
                continue;
            }
            changed = changed || embeds || sets || deletes || [invocation is:"deleteColorManagementProperties"] ||
                      [invocation is:"optimizeColorForSharing"];
            if (drawing.space != NULL && (embeds || (sets && [first isEqualToString:@"profile"]))) {
                if (embeds) {
                    report_error("Cannot do --%s after --matchTo.", name);
                } else {
                    report_error("Cannot do --%s %s after --matchTo.", name, first.UTF8String);
                }
                return false;
            } else if (embeds || ((sets || deletes) && [first isEqualToString:@"profile"])) {
                CGColorSpaceRef space = deletes ? NULL : create_profile_space(sets ? second : first);
                CGImageRef retagged = deletes || space != NULL ? create_retagged_image(current, space) : NULL;
                CGColorSpaceRelease(space);
                if (retagged == NULL) {
                    report_error(deletes ? "Cannot delete profile from file" : "Invalid replacement profile");
                    return false;
                }
                CGImageRelease(current);
                current = retagged;
                if (deletes) {
                    properties[@"kCGImageMetadataShouldExcludeICC"] = @YES;
                    [properties removeObjectForKey:(id)kCGImagePropertyProfileName];
                }
            } else if (sets && [first isEqualToString:@"format"]) {
                type = type_with_format_name(second);
            } else if (sets && [first isEqualToString:@"formatOptions"]) {
                if (!set_format_option(second, properties, tiff)) {
                    report_warning("Unknown format option %s", second.UTF8String);
                }
            } else if (sets && [first isEqualToString:@"dpiWidth"]) {
                properties[(id)kCGImagePropertyDPIWidth] = @(second.floatValue);
            } else if (sets && [first isEqualToString:@"dpiHeight"]) {
                properties[(id)kCGImagePropertyDPIHeight] = @(second.floatValue);
            } else if (sets && texts[first] != nil) {
                tiff[texts[first]] = second;
            } else if (deletes && texts[first] != nil) {
                [tiff removeObjectForKey:texts[first]];
            } else if (sets || deletes) {
                report_error("Cannot do --%s %s on file", name, first.UTF8String);
                return false;
            } else if ([invocation is:"matchTo"] || [invocation is:"matchToWithIntent"]) {
                CGColorSpaceRef space = create_profile_space(first);
                if (space == NULL) {
                    report_error("Invalid profile");
                    return false;
                }
                CGColorSpaceRelease(drawing.space);
                drawing.space = space;
                if (second != nil) {
                    NSNumber *intent = @{
                        @"perceptual" : @(kCGRenderingIntentPerceptual),
                        @"relative" : @(kCGRenderingIntentRelativeColorimetric),
                        @"saturation" : @(kCGRenderingIntentSaturation),
                        @"absolute" : @(kCGRenderingIntentAbsoluteColorimetric),
                    }[second];
                    if (intent == nil) {
                        report_error("Not a valid intent value: %s", second.UTF8String);
                    }
                    drawing.intent = intent.intValue;
                }
            } else if ([invocation is:"deleteColorManagementProperties"]) {
                exif[(id)kCGImagePropertyExifColorSpace] = @0xFFFF;
                [exif removeObjectForKey:(id)kCGImagePropertyExifGamma];
                [tiff removeObjectsForKeys:@[
                    (id)kCGImagePropertyTIFFWhitePoint, (id)kCGImagePropertyTIFFPrimaryChromaticities
                ]];
                [png removeObjectsForKeys:@[
                    (id)kCGImagePropertyPNGGamma, (id)kCGImagePropertyPNGsRGBIntent,
                    (id)kCGImagePropertyPNGChromaticities
                ]];
            } else if ([invocation is:"rotate"]) {
                drawing.image = rotate(drawing.image, -first.doubleValue);
                drawing.canvas = rotate(drawing.canvas, -first.doubleValue);
            } else if ([invocation is:"flip"]) {
                bool is_horizontal = [first hasPrefix:@"h"];
                horizontal = is_horizontal ? -1 : 1;
                vertical = is_horizontal ? 1 : -1;
            } else if ([invocation is:"cropToHeightWidth"] || [invocation is:"padToHeightWidth"]) {
                drawing.canvas_size = CGSizeMake(second.intValue, first.intValue);
                drawing.canvas = CGAffineTransformIdentity;
                if (drawing.canvas_size.width <= 0 || drawing.canvas_size.height <= 0) {
                    report_error("Not a valid pixelsH pixelsW value");
                    return false;
                }
            } else if ([invocation is:"cropOffset"]) {
                drawing.canvas_offset = CGPointMake(second.intValue, first.intValue);
            } else if ([invocation is:"padColor"]) {
                if (!parse_color(first, drawing.pad)) {
                    report_error("Invalid pad color");
                    return false;
                }
                drawing.has_pad_color = true;
            } else if ([invocation is:"optimizeColorForSharing"]) {
                properties[(id)kCGImageDestinationOptimizeColorForSharing] = @YES;
                properties[(id)kCGImageDestinationImageMaxPixelSize] = @(MAX(source.width, source.height));
            } else if ([invocation is:"addIcon"]) {
                report_warning("Unable to set icon");
            } else {
                int height = first.intValue, width = second == nil ? height : second.intValue;
                if (height <= 0 || width <= 0) {
                    report_error("Not a valid resample value");
                    return false;
                }
                horizontal = width / (float)source.width;
                vertical = height / (float)source.height;
                if ([invocation is:"resampleHeightWidthMax"]) {
                    horizontal = vertical = height / (float)MAX(source.width, source.height);
                } else if ([invocation is:"resampleHeight"]) {
                    horizontal = vertical;
                } else if ([invocation is:"resampleWidth"]) {
                    vertical = horizontal;
                }
            }
            if (horizontal != 0) {
                drawing.image = CGAffineTransformScale(drawing.image, horizontal, vertical);
                drawing.canvas = CGAffineTransformScale(drawing.canvas, horizontal, vertical);
            }
        }
        if (!CGAffineTransformIsIdentity(drawing.image) || drawing.canvas_size.width > 0 || drawing.space != NULL) {
            CGImageRef drawn = create_drawn_image(current, &drawing);
            if (drawn == NULL) {
                report_error("Unable to render destination image");
                return false;
            }
            CGImageRelease(current);
            current = drawn;
            changed = true;
        }
        NSArray<NSString *> *writable = CFBridgingRelease(CGImageDestinationCopyTypeIdentifiers());
        if (![writable containsObject:type]) {
            report_error("Can't write format: %s", type.UTF8String);
            return false;
        }
        output = output_path_with_suffix(output, type, in_directory);
        NSMutableData *data = [NSMutableData data];
        if (!changed) {
            data = [NSMutableData dataWithContentsOfURL:file.url];
        } else {
            CGImageDestinationRef destination =
                CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type, 1, NULL);
            bool written = destination != NULL;
            if (written) {
                CGImageDestinationAddImage(destination, current, (__bridge CFDictionaryRef)properties);
                written = CGImageDestinationFinalize(destination);
                CFRelease(destination);
            }
            if (!written) {
                report_error("Unable to write image to file %s", output.fileSystemRepresentation);
                return false;
            }
        }
        if (![data writeToFile:output atomically:YES]) {
            report_error("Cannot write to file %s", output.fileSystemRepresentation);
            return false;
        }
        return true;
    } @finally {
        CGImageRelease(current);
        CGColorSpaceRelease(drawing.space);
    }
}

static const Function *find_function(const char *argument) {
    for (size_t index = 0; index < sizeof(kFunctions) / sizeof(*kFunctions); index++) {
        const Function *function = &kFunctions[index];
        if ((argument[1] == function->letter && function->letter != 0 && argument[2] == 0) ||
            (argument[1] == '-' && strcmp(argument + 2, function->name) == 0)) {
            return function;
        }
    }
    return NULL;
}

static size_t parameter_count(const Function *function) {
    size_t count = function->parameters[0] != 0;
    for (const char *space = strchr(function->parameters, ' '); space != NULL; space = strchr(space + 1, ' ')) {
        count++;
    }
    return count;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSMutableArray<Invocation *> *queries = [NSMutableArray array], *modifications = [NSMutableArray array];
        NSMutableArray<NSString *> *files = [NSMutableArray array];
        NSString *output = nil;
        bool one_line = false, is_directory = false, gets = false, extracts = false, verifies = false;
        char path[PATH_MAX];
        struct stat status;
        if (argc == 1) {
            print_help();
        }
        for (int index = 1; index < argc; index++) {
            const char *argument = argv[index];
            if (argument[0] != '-') {
                if (stat(argument, &status) != 0 || !S_ISREG(status.st_mode) || realpath(argument, path) == NULL) {
                    report_warning("%s not a valid file - skipping", argument);
                } else {
                    [files addObject:@(path)];
                }
                continue;
            }
            const Function *function = find_function(argument);
            if (function == NULL) {
                return fail(kUnknownFunction, [NSString stringWithFormat:@"unknown function \"%s\"", argument]);
            }
            size_t count = parameter_count(function);
            if ((size_t)(argc - index - 1) < count) {
                return fail(kMissingParameters,
                            [NSString stringWithFormat:@"missing parameters for function \"%s\"", argument]);
            }
            NSMutableArray<NSString *> *parameters = [NSMutableArray array];
            for (; count > 0; count--) {
                [parameters addObject:@(argv[++index])];
            }
            Invocation *invocation = [[Invocation alloc] initWithFunction:function parameters:parameters];
            switch (function->kind) {
                case kGetProperty:
                    gets = true;
                    [queries addObject:invocation];
                    break;
                case kExtractProfile:
                    extracts = true;
                    [queries addObject:invocation];
                    break;
                case kVerify:
                    verifies = true;
                    [queries addObject:invocation];
                    break;
                case kModify:
                    [modifications addObject:invocation];
                    break;
                case kOutput: {
                    const char *destination = argv[index];
                    is_directory = (stat(destination, &status) == 0 && S_ISDIR(status.st_mode)) ||
                                   (destination[0] != 0 && destination[strlen(destination) - 1] == '/');
                    if (realpath(destination, path) == NULL && is_directory) {
                        return fail(kDestinationNotFound,
                                    [NSString stringWithFormat:@"out_dir_not_found %s", path]);
                    }
                    output = @(path);
                    break;
                }
                case kOneLine:
                    one_line = true;
                    break;
                case kIgnored:
                    break;
                case kHelp:
                    print_help();
                    return EXIT_SUCCESS;
                case kHelpProperties:
                    print_property_help();
                    return EXIT_SUCCESS;
                case kVersion:
                    puts(SIPS_VERSION);
                    return EXIT_SUCCESS;
                case kFormats:
                    print_formats();
                    return EXIT_SUCCESS;
            }
        }
        bool modifies = modifications.count > 0;
        if (modifies && gets) {
            return fail(kGetAndModify, @"cannot get properties and modify file in the same invocation");
        }
        if (modifies && extracts) {
            return fail(kExtractAndModify, @"cannot extract and modify file in the same invocation");
        }
        if (modifies && verifies) {
            return fail(kVerifyAndModify, @"cannot verify and modify file in the same invocation");
        }
        if (modifies && files.count > 1 && output != nil && !is_directory) {
            return fail(kNoDestinationDirectory,
                        @"cannot perform functions on files because no destination dir was specified");
        }
        for (NSString *file in files) {
            @autoreleasepool {
                ImageFile *image = [[ImageFile alloc] initWithPath:file];
                if (!modifies) {
                    query(image, queries, one_line);
                    continue;
                }
                NSString *destination = output == nil ? file
                                        : is_directory ? [output stringByAppendingPathComponent:file.lastPathComponent]
                                                       : output;
                modify(image, modifications, destination, is_directory);
                printf("%s\n  %s\n", file.fileSystemRepresentation, destination.fileSystemRepresentation);
            }
        }
        return failed ? fail(kUnknownError, @"an unknown error occurred") : EXIT_SUCCESS;
    }
}
