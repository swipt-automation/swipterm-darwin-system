#include <CoreServices/CoreServices.h>

#include "swipterm.h"

SWIPTERM_EXPORT OSStatus CSBackupSetItemExcluded(CFURLRef item, Boolean exclude, Boolean exclude_by_path) {
    (void)exclude;
    if (item == nullptr) {
        return paramErr;
    }
    return exclude_by_path ? errFSOperationNotSupported : noErr;
}

SWIPTERM_EXPORT Boolean CSBackupIsItemExcluded(CFURLRef item, Boolean *exclude_by_path) {
    (void)item;
    if (exclude_by_path != nullptr) {
        *exclude_by_path = false;
    }
    return false;
}
