#import "appkit.h"

SWIPTERM_EXPORT
@interface NSUserInterfaceTheme : NSObject
@end

@implementation NSUserInterfaceTheme

+ (NSDictionary *)guideRulesForThemeName:(NSString *)name {
    if (name != nil) {
        return nil;
    }
    static const char *const edges[] = {"top", "left", "bottom", "right", "leftIndent"};

    static const struct {
        const char *view;
        const char *neighbor;
        unsigned char spacing[5];
    } rules[] = {
        {"BorderedScrollView", "WindowContentViewContainer", {20, 20, 20, 20}},
        {"Box", "View", {16, 20, 20, 20}},
        {"CheckBox", "CheckBox", {6, 0, 6}},
        {"DataBrowser", "container", {20, 20, 20, 20}},
        {"HelpButton", "View", {12, 12, 12, 12}},
        {"HorizontalLine", "BoxContainer", {0, 12, 0, 12}},
        {"HorizontalLine", "CustomViewContainer", {0, 12, 0, 12}},
        {"HorizontalLine", "InsetBoxContainer", {0, 12, 0, 12}},
        {"HorizontalLine", "TopTabViewContainer", {0, 12, 0, 12}},
        {"HorizontalLine", "WindowContentViewContainer", {0, 12, 0, 12}},
        {"HorizontalScrollBar", "container", {0, 0, 0, 14}},
        {"InsetBox", "InsetBoxContainer", {11, 16, 11, 16}},
        {"InsetBox", "TopTabViewContainer", {17, 12, 12, 12}},
        {"InsetBoxContainer", "HorizontalTickBottomSlider", {9}},
        {"InsetBoxContainer", "StaticText", {0, 0, 1}},
        {"InsetBoxContainer", "View", {20, 20, 20, 20}},
        {"MiniCheckBox", "MiniCheckBox", {5, 0, 5}},
        {"MiniPopupButton", "MiniPopupButton", {6, 0, 6}},
        {"NSBrowser", "View", {0, 0, 22}},
        {"NSBrowser", "container", {22}},
        {"PopupButton", "PopupButton", {10, 0, 10}},
        {"PopupButton", "View", {20, 0, 8}},
        {"PushButton", "PushButton", {12, 12, 12, 12}},
        {"PushButton", "View", {20, 0, 20}},
        {"RadioButton", "RadioButton", {6, 0, 6}},
        {"RadioButton", "StaticText", {0, 6, 0, 6}},
        {"RadioButtonGroup", "RadioButtonGroup", {6, 0, 6}},
        {"RadioButtonGroup", "StaticText", {0, 6, 0, 6}},
        {"SmallCheckBox", "SmallCheckBox", {6, 0, 6}},
        {"SmallHorizontalScrollBar", "container", {0, 0, 0, 14}},
        {"SmallPopupButton", "SmallPopupButton", {8, 0, 8}},
        {"SmallPushButton", "SmallPushButton", {10, 0, 10}},
        {"SmallVerticalScrollBar", "container", {0, 0, 14}},
        {"SquareButton", "SquareButton", {10, 10, 10, 10}},
        {"TextField", "BoxContainer", {16, 16, 16, 16}},
        {"TextField", "PopupButton", {0, 0, 20}},
        {"TextField", "TextField", {10, 0, 10}},
        {"TextField", "container", {20, 20, 20, 20}},
        {"TopTabView", "PushButton", {10}},
        {"TopTabView", "container", {12, 20, 20, 20}},
        {"VerticalLine", "container", {12, 0, 12}},
        {"VerticalScrollBar", "container", {0, 0, 14}},
        {"View", "Box", {20, 20, 16, 20}},
        {"View", "BoxContainer", {20, 20, 20, 20}},
        {"View", "CustomViewContainer", {20, 20, 20, 20}},
        {"View", "HelpButton", {12, 12, 12, 12}},
        {"View", "InsetBoxContainer", {20, 20, 20, 20}},
        {"View", "NSBrowser", {22}},
        {"View", "PopupButton", {8, 0, 20}},
        {"View", "PushButton", {20, 0, 20}},
        {"View", "StaticText", {8, 8, 8, 8, 12}},
        {"View", "TextField", {8, 8, 8, 8}},
        {"View", "View", {8, 8, 8, 8}},
        {"View", "container", {20, 20, 20, 20}},
    };
    Class string = NSString.class;
    Class dictionary = NSMutableDictionary.class;
    Class number = NSNumber.class;
    NSMutableDictionary *result = [dictionary dictionary];
    result[[string stringWithUTF8String:"Placard"]] = [dictionary dictionary];
    for (size_t i = 0; i < sizeof(rules) / sizeof(*rules); ++i) {
        NSString *view = [string stringWithUTF8String:rules[i].view];
        NSMutableDictionary *neighbors = result[view];
        if (!neighbors) {
            result[view] = neighbors = [dictionary dictionary];
        }
        NSMutableDictionary *distances = [dictionary dictionary];
        for (size_t j = 0; j < sizeof(edges) / sizeof(*edges); ++j) {
            unsigned char spacing = rules[i].spacing[j];
            if (spacing) {
                distances[[string stringWithUTF8String:edges[j]]] =
                    [[number numberWithUnsignedChar:spacing] stringValue];
            }
        }
        neighbors[[string stringWithUTF8String:rules[i].neighbor]] = distances;
    }
    return result;
}

@end
