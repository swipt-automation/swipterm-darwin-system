#import <Foundation/Foundation.h>
#import "swipterm.h"

// These macOS font weights are single-precision values widened to CGFloat.
SWIPTERM_EXPORT const CGFloat NSFontWeightBlack = 0x1.3d70a4p-1;
SWIPTERM_EXPORT const CGFloat NSFontWeightBold = 0x1.99999ap-2;
SWIPTERM_EXPORT const CGFloat NSFontWeightHeavy = 0x1.1eb852p-1;
SWIPTERM_EXPORT const CGFloat NSFontWeightLight = -0x1.99999ap-2;
SWIPTERM_EXPORT const CGFloat NSFontWeightMedium = 0x1.d70a3ep-3;
SWIPTERM_EXPORT const CGFloat NSFontWeightRegular = 0x0p+0;
SWIPTERM_EXPORT const CGFloat NSFontWeightSemibold = 0x1.333334p-2;
SWIPTERM_EXPORT const CGFloat NSFontWeightThin = -0x1.333334p-1;
SWIPTERM_EXPORT const CGFloat NSFontWeightUltraLight = -0x1.99999ap-1;

#define STRING(name, value) SWIPTERM_EXPORT NSString *const name = @value

STRING(NSFontDescriptorSystemDesignRounded, "NSCTFontUIFontDesignRounded");
STRING(NSFontFaceAttribute, "NSFontFaceAttribute");
STRING(NSFontFamilyAttribute, "NSFontFamilyAttribute");
STRING(NSFontFeatureSelectorIdentifierKey, "CTFeatureSelectorIdentifier");
STRING(NSFontFeatureSettingsAttribute, "NSCTFontFeatureSettingsAttribute");
STRING(NSFontFeatureTypeIdentifierKey, "CTFeatureTypeIdentifier");
STRING(NSFontNameAttribute, "NSFontNameAttribute");
STRING(NSFontSizeAttribute, "NSFontSizeAttribute");
STRING(NSFontSlantTrait, "NSCTFontSlantTrait");
STRING(NSFontTextStyleBody, "UICTFontTextStyleBody");
STRING(NSFontTextStyleCallout, "UICTFontTextStyleCallout");
STRING(NSFontTextStyleCaption1, "UICTFontTextStyleCaption1");
STRING(NSFontTextStyleCaption2, "UICTFontTextStyleCaption2");
STRING(NSFontTextStyleFootnote, "UICTFontTextStyleFootnote");
STRING(NSFontTextStyleHeadline, "UICTFontTextStyleHeadline");
STRING(NSFontTextStyleLargeTitle, "UICTFontTextStyleTitle0");
STRING(NSFontTextStyleSubheadline, "UICTFontTextStyleSubhead");
STRING(NSFontTextStyleTitle1, "UICTFontTextStyleTitle1");
STRING(NSFontTextStyleTitle2, "UICTFontTextStyleTitle2");
STRING(NSFontTextStyleTitle3, "UICTFontTextStyleTitle3");
STRING(NSFontTraitsAttribute, "NSCTFontTraitsAttribute");
STRING(NSFontWeightTrait, "NSCTFontWeightTrait");
STRING(NSFontWidthTrait, "NSCTFontProportionTrait");
