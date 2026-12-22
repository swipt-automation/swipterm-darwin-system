#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

#include "swipterm.h"

extern OSStatus swipterm_register_application(NSURL *url, BOOL add, NSString *trustedExecutable);

typedef struct {
    NSInteger major, minor, patch, revision;
} LSVersionNumber;

SWIPTERM_EXPORT LSVersionNumber _LSVersionNumberGetCurrentSystemVersion(void) {
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    return (LSVersionNumber){v.majorVersion, v.minorVersion, v.patchVersion, 0};
}

// macOS lsregister passes -f as bit 0 and -trusted as bit 1.
SWIPTERM_EXPORT OSStatus _LSRegisterURLWithOptions(CFURLRef url, NSUInteger options) {
    BOOL update = (options & 1) != 0;
    NSURL *bundle = (__bridge NSURL *)url;
    if (!bundle.isFileURL) {
        return paramErr;
    }
    NSURL *info = [bundle URLByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *properties = [NSDictionary dictionaryWithContentsOfURL:info error:nil];
    if (properties == nil) {
        return kLSNoRegistrationInfoErr;
    }
    BOOL application = [properties[@"CFBundlePackageType"] isEqual:@"APPL"];
    if (application) {
        NSString *executable = properties[@"CFBundleExecutable"];
        BOOL trusted = (options & 2) && [executable isKindOfClass:NSString.class] &&
                       [executable.lastPathComponent isEqual:executable];
        OSStatus status = swipterm_register_application(bundle, YES, trusted ? executable : nil);
        if (status != noErr) {
            return status;
        }
    }
    NSArray *declarations = properties[@"UTExportedTypeDeclarations"];
    if (![declarations isKindOfClass:NSArray.class]) {
        return application ? noErr : kLSNoRegistrationInfoErr;
    }
    NSMutableDictionary *types = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in declarations) {
        if (![entry isKindOfClass:NSDictionary.class]) {
            continue;
        }
        id parents = entry[@"UTTypeConformsTo"];
        NSString *identifier = entry[@"UTTypeIdentifier"];
        NSDictionary *tags = entry[@"UTTypeTagSpecification"];
        if (![identifier isKindOfClass:NSString.class] || ![tags isKindOfClass:NSDictionary.class] ||
            !([parents isEqual:@"com.apple.package"] ||
              ([parents isKindOfClass:NSArray.class] && [parents containsObject:@"com.apple.package"]))) {
            continue;
        }
        id extensions = tags[@"public.filename-extension"];
        if ([extensions isKindOfClass:NSString.class]) {
            extensions = @[ extensions ];
        }
        if ([extensions isKindOfClass:NSArray.class]) {
            for (NSString *extension in extensions) {
                if ([extension isKindOfClass:NSString.class] && extension.length != 0) {
                    types[extension.lowercaseString] = identifier;
                }
            }
        }
    }
    if (types.count == 0) {
        return application ? noErr : kLSNoRegistrationInfoErr;
    }
    @synchronized(NSURL.class) {
        NSMutableDictionary *registered = [objc_getAssociatedObject(NSURL.class, SWIPTERM_PACKAGE_TYPES) mutableCopy]
                                              ?: [NSMutableDictionary dictionary];
        for (NSString *extension in types) {
            if (update || registered[extension] == nil) {
                registered[extension] = types[extension];
            }
        }
        objc_setAssociatedObject(NSURL.class, SWIPTERM_PACKAGE_TYPES, registered, OBJC_ASSOCIATION_COPY);
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus LSRegisterURL(CFURLRef url, Boolean update) {
    return _LSRegisterURLWithOptions(url, update ? 1 : 0);
}
