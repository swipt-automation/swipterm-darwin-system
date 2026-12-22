#include <CoreFoundation/CoreFoundation.h>

#include "swipterm.h"

#define CONSTANT(symbol, value) SWIPTERM_EXPORT const CFStringRef symbol = CFSTR(value);

CONSTANT(kLSQuarantineAgentNameKey, "LSQuarantineAgentName")
CONSTANT(kLSQuarantineAgentBundleIdentifierKey, "LSQuarantineAgentBundleIdentifier")
CONSTANT(kLSQuarantineTimeStampKey, "LSQuarantineTimeStamp")
CONSTANT(kLSQuarantineDataURLKey, "LSQuarantineDataURL")
CONSTANT(kLSQuarantineOriginURLKey, "LSQuarantineOriginURL")
CONSTANT(kLSQuarantineTypeKey, "LSQuarantineType")
CONSTANT(kLSQuarantineTypeWebDownload, "LSQuarantineTypeWebDownload")
CONSTANT(kLSQuarantineTypeOtherDownload, "LSQuarantineTypeOtherDownload")
CONSTANT(kLSQuarantineTypeEmailAttachment, "LSQuarantineTypeEmailAttachment")
CONSTANT(kLSQuarantineTypeInstantMessageAttachment, "LSQuarantineTypeInstantMessageAttachment")
CONSTANT(kLSQuarantineTypeCalendarEventAttachment, "LSQuarantineTypeCalendarEventAttachment")
CONSTANT(kLSQuarantineTypeOtherAttachment, "LSQuarantineTypeOtherAttachment")
