#pragma once

#import <Foundation/Foundation.h>
#import "swipterm.h"

// A class that programs can refer to, look up by name and derive from, but that has no behavior of its own.
// Archiving an instance would leave out its state without a notice.
#define TYPE_ONLY_CLASS(name, superclass)                                                                              \
    SWIPTERM_EXPORT                                                                                                    \
    @interface name : superclass                                                                                       \
    @end                                                                                                               \
    @implementation name                                                                                               \
    -(void)encodeWithCoder : (NSCoder *)coder {                                                                        \
        [NSException raise:NSInvalidArchiveOperationException                                                          \
                    format:@"%@ cannot be archived: " #name " is not implemented", self.class];                        \
    }                                                                                                                  \
    @end
