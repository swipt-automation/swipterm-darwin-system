#pragma once

#include <xar/xar.h>
#import "productbuild.h"

// Adds the signatures that closing the archive makes. Returns the reason of a failure.
NSString *add_signatures(xar_t archive, const product_signature *signature);
