#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include "swipterm.h"

// The flags of CRCopySanitizedPath on macOS 26C60. Its callers always ask for the other bits, one for each kind of name
// to mask.
enum {
    NormalizePath = 0x100,
    KeepFilename = 0x200,
};

static NSString *normalized(NSString *path) {
    NSMutableArray<NSString *> *components = [NSMutableArray array];
    for (NSString *component in [path componentsSeparatedByString:@"/"]) {
        if ([component isEqualToString:@".."]) {
            [components removeLastObject];
        } else if (component.length && ![component isEqualToString:@"."]) {
            [components addObject:component];
        }
    }
    NSString *relative = [components componentsJoinedByString:@"/"];
    return path.isAbsolutePath ? [@"/" stringByAppendingString:relative] : relative;
}

SWIPTERM_EXPORT NSString *CRCopySanitizedPath(NSString *path, unsigned flags) NS_RETURNS_RETAINED {
    static NSString *(*sanitize)(NSString *, NSDictionary *);
    static NSDictionary *location;
    static NSString *keepOption;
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
            keepOption = *keep;
            // OSAnalytics would classify guest paths by the host's home and mount table, including iOS's separate
            // /private/var volume.
            location = @{ *home : @NO, *volume : @NO, *network : @NO};
        }
    });
    if (!path || !sanitize || !location) {
        return nil;
    }
    if (flags & NormalizePath) {
        path = normalized(path);
    }
    if ([path isEqualToString:@"/"]) {
        return @"/Volumes/VOLUME";
    }
    BOOL keepFilename = (flags & KeepFilename) != 0;
    NSMutableDictionary *options = [location mutableCopy];
    options[keepOption] = @(keepFilename);
    if (![path hasSuffix:@"/"]) {
        return sanitize(path, options);
    }
    if (!keepFilename) {
        return [sanitize(path, options) stringByAppendingString:@"/"];
    }

    // OSASanitizePath strips a trailing slash before identifying the filename. Keep the
    // directory in the sanitized part, then remove the temporary filename.
    NSString *result = sanitize([path stringByAppendingString:@"_"], options);
    return [result hasSuffix:@"_"] ? [result substringToIndex:result.length - 1] : result;
}
