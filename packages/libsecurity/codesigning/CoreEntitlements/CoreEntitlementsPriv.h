#pragma once

#include <CoreEntitlements/CoreEntitlements.h>

__BEGIN_DECLS

CEError_t CESizeDeserialization(CEQueryContext_t context, size_t *count);
CEError_t CEDeserialize(CEQueryContext_t context, CESerializedElement_t *elements, size_t count);

__END_DECLS
