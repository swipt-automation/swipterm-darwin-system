#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include "swipterm.h"

// SymbolicationDT passes 0x2ff to keep the image name. OSAnalytics would otherwise classify
// guest paths by the host's home and mount table, including iOS's separate /private/var volume.
SWIPTERM_EXPORT NSString *CRCopySanitizedPath(NSString *path, unsigned) NS_RETURNS_RETAINED {
    static NSString *(*sanitize)(NSString *, NSDictionary *);
    static NSDictionary *options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *library =
            dlopen("@host/System/Library/PrivateFrameworks/OSAnalytics.framework/Versions/A/OSAnalytics", RTLD_LAZY);
        if (!library) {
            return;
        }
        sanitize = dlsym(library, "OSASanitizePath");
        NSString *const *keep = (NSString *const *)dlsym(library, "OSASanitizeOptionKeepFilename");
        NSString *const *home = (NSString *const *)dlsym(library, "OSASanitizeOptionHomeDirectory");
        NSString *const *volume = (NSString *const *)dlsym(library, "OSASanitizeOptionMountedVolume");
        NSString *const *network = (NSString *const *)dlsym(library, "OSASanitizeOptionNetworkVolume");
        if (keep && home && volume && network) {
            options = @{ *keep : @YES, *home : @NO, *volume : @NO, *network : @NO};
        }
    });
    if (!sanitize || !options) {
        return nil;
    }
    if ([path isEqualToString:@"/"]) {
        return @"/Volumes/VOLUME";
    }
    if (![path hasSuffix:@"/"]) {
        return sanitize(path, options);
    }

    // OSASanitizePath strips a trailing slash before identifying the filename. Keep the
    // directory in the sanitized part, then remove the temporary filename.
    NSString *result = sanitize([path stringByAppendingString:@"_"], options);
    return [result hasSuffix:@"_"] ? [result substringToIndex:result.length - 1] : result;
}
