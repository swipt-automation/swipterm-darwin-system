#pragma once

#import "productbuild.h"

// What each kind of component determines.
@interface ProductComponent () {
@protected
    NSString *_identifier;
    NSString *_packageName;
    NSString *_packageVersion;
    NSString *_location;
    uint64_t _installSize;
    NSArray<NSDictionary<NSString *, NSString *> *> *_bundles;
}
@end
