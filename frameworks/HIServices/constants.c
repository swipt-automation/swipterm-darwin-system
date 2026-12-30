#include <CoreFoundation/CoreFoundation.h>

#include "swipterm.h"

#define STRING(name, value) SWIPTERM_EXPORT const CFStringRef name = CFSTR(value)

STRING(kAXFontFamilyKey, "AXFontFamily");
STRING(kAXFontNameKey, "AXFontName");
STRING(kAXFontSizeKey, "AXFontSize");
STRING(kAXFontTextAttribute, "AXFont");
STRING(kAXForegroundColorTextAttribute, "AXForegroundColor");
STRING(kAXInterfaceCursorStatusDidChangeNotification, "AXInterfaceCursorStatusDidChangeNotification");
STRING(kAXInterfaceDifferentiateWithoutColorStatusDidChangeNotification,
       "AXInterfaceDifferentiateWithoutColorStatusDidChange");
STRING(kAXInterfaceIncreaseContrastStatusDidChangeNotification, "AXInterfaceIncreaseContrastStatusDidChange");
STRING(kAXInterfaceReduceMotionStatusDidChangeNotification, "AXInterfaceReduceMotionStatusDidChange");
STRING(kAXInterfaceReduceTransparencyStatusDidChangeNotification, "AXInterfaceReduceTransparencyStatusDidChange");
STRING(kAXLinkTextAttribute, "AXLink");
STRING(kAXTrustedCheckOptionPrompt, "AXTrustedCheckOptionPrompt");
STRING(kAXUIElementCopyHierarchyArrayAttributesKey, "AXCHAA");
STRING(kAXUIElementCopyHierarchyMaxArrayCountKey, "AXCHMAC");
STRING(kAXUIElementCopyHierarchyResultValueKey, "value");
STRING(kAXUIElementCopyHierarchyReturnAttributeErrorsKey, "AXCHRE");
STRING(kAXUIElementCopyHierarchySkipInspectionForAttributesKey, "AXCHSIA");
STRING(kAXUIElementCopyHierarchyTruncateStringsKey, "AXTRUNC");
STRING(kAXUnderlineTextAttribute, "AXUnderline");
