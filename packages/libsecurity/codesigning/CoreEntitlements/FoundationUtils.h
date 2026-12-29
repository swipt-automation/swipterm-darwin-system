#pragma once

#include <CoreEntitlements/CoreEntitlements.h>
#include <CoreFoundation/CoreFoundation.h>

__BEGIN_DECLS

extern const CERuntime_t CECRuntime;

CEError_t CESerializeCFDictionary(CERuntime_t runtime, CFDictionaryRef dictionary, CFDataRef *data);
CEError_t CEManagedContextFromCFData(CERuntime_t runtime, CFDataRef data, CEQueryContext_t *context);
CEError_t CEQueryContextToCFDictionary(CEQueryContext_t context, CFMutableDictionaryRef *dictionary);

__END_DECLS
