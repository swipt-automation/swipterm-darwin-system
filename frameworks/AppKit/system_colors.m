#import "color.h"

typedef struct {
    int space;
    CGFloat values[4];
} color_components;

// MARK: - Colors

// In the order of the columns of the table.
typedef enum : uint8_t {
    LIGHT,
    DARK,
    VIBRANT_LIGHT,
    VIBRANT_DARK,
    ACCESSIBILITY_LIGHT,
    ACCESSIBILITY_DARK,
    APPEARANCES,
} appearance_kind;

typedef struct {
    const char *name;
    bool listed;
    color_components components[APPEARANCES];
} system_color;

#define COMPONENTS(space, ...)                                                                                         \
    {                                                                                                                  \
        space, {                                                                                                       \
            __VA_ARGS__                                                                                                \
        }                                                                                                              \
    }
#define SYSTEM_COLOR_SELECTOR(selector, name)
#define LIST_COLOR(list, name, components)
#define SYSTEM_COLOR(name, listed, ...) {#name, listed, {__VA_ARGS__}},
static const system_color system_colors[] = {
#include "system_colors.inc"
};
#undef SYSTEM_COLOR
#undef SYSTEM_COLOR_SELECTOR
#undef LIST_COLOR

static NSColor *components_color(const color_components *components) {
    NSColorSpace *space = [NSColorSpace specialColorSpaceWithID:components->space];
    return [NSColor colorWithColorSpace:space components:components->values count:space.numberOfColorComponents + 1];
}

@interface NSDynamicSystemColor : NSDynamicNamedColor
@end

@implementation NSDynamicSystemColor {
    NSArray<NSColor *> *_colors;
}

- (instancetype)initWithColor:(const system_color *)color {
    if ((self = [super initWithCatalogName:@"System" colorName:@(color->name) genericColor:nil])) {
        NSMutableArray *colors = [NSMutableArray new];
        for (size_t index = 0; index < APPEARANCES; ++index) {
            [colors addObject:components_color(&color->components[index])];
        }
        _colors = colors;
    }
    return self;
}

- (NSColor *)resolvedColor {
    NSString *name = NSAppearance.currentDrawingAppearance.name;
    BOOL dark = [name containsString:@"Dark"];
    if ([name containsString:@"Vibrant"]) {
        return _colors[dark ? VIBRANT_DARK : VIBRANT_LIGHT];
    }
    if ([name containsString:@"Accessibility"]) {
        return _colors[dark ? ACCESSIBILITY_DARK : ACCESSIBILITY_LIGHT];
    }
    return _colors[dark ? DARK : LIGHT];
}

@end

static NSDictionary<NSString *, NSColor *> *system_catalog(void) {
    static NSDictionary *catalog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *colors = [NSMutableDictionary new];
        for (size_t index = 0; index < sizeof(system_colors) / sizeof(system_colors[0]); ++index) {
            colors[@(system_colors[index].name)] = [[NSDynamicSystemColor alloc] initWithColor:&system_colors[index]];
        }
        catalog = colors;
    });
    return catalog;
}

@implementation NSColor (SystemColors)

+ (NSColor *)colorWithCatalogName:(NSString *)catalog colorName:(NSString *)name {
    if ([catalog isEqual:@"System"]) {
        return name ? system_catalog()[name] : nil;
    }
    return [[NSColorList colorListNamed:catalog] colorWithKey:name];
}

#define SYSTEM_COLOR(name, listed, ...)
#define SYSTEM_COLOR_SELECTOR(selector, name)                                                                          \
    +(NSColor *)selector {                                                                                             \
        return system_catalog()[@ #name];                                                                              \
    }
#define LIST_COLOR(list, name, components)
#include "system_colors.inc"
#undef SYSTEM_COLOR
#undef SYSTEM_COLOR_SELECTOR
#undef LIST_COLOR

@end

// MARK: - Lists

static const struct {
    NSString *__unsafe_unretained list;
    NSString *__unsafe_unretained name;
    color_components components;
} list_colors[] = {

#define SYSTEM_COLOR(name, listed, ...)
#define SYSTEM_COLOR_SELECTOR(selector, name)
#define LIST_COLOR(list, name, ...)                                                                                    \
    { @ #list, @name, __VA_ARGS__ }                                                                                    \
    ,
#include "system_colors.inc"
};

NSArray<NSColorList *> *system_color_lists(void) {
    static NSArray *lists;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSColorList *system = [[NSColorList alloc] initWithName:@"System"];
        for (size_t index = 0; index < sizeof(system_colors) / sizeof(system_colors[0]); ++index) {
            if (system_colors[index].listed) {
                NSString *name = @(system_colors[index].name);
                [system setColor:system_catalog()[name] forKey:name];
            }
        }
        NSMutableArray<NSColorList *> *result = [NSMutableArray arrayWithObject:system];
        for (size_t index = 0; index < sizeof(list_colors) / sizeof(list_colors[0]); ++index) {
            if (![result.lastObject.name isEqual:list_colors[index].list]) {
                [result addObject:[[NSColorList alloc] initWithName:list_colors[index].list]];
            }
            [result.lastObject setColor:components_color(&list_colors[index].components)
                                 forKey:list_colors[index].name];
        }
        for (NSColorList *list in result) {
            list.editable = NO;
        }
        lists = result;
    });
    return lists;
}
