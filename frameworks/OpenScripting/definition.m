#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>
#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

SWIPTERM_EXPORT OSAError OSACopyScriptingDefinition(const FSRef *ref, SInt32, CFDataRef *sdef) {
    UInt8 path[PATH_MAX];
    OSStatus status = FSRefMakePath(ref, path, sizeof(path));
    if (status) {
        return status;
    }
    NSBundle *bundle = [NSBundle bundleWithPath:@((const char *)path)];
    NSString *name = [bundle objectForInfoDictionaryKey:@"OSAScriptingDefinition"];
    NSString *file = name.length ? [bundle pathForResource:name ofType:nil] : nil;
    NSData *definition = file ? [NSData dataWithContentsOfFile:file] : nil;
    if (!definition) {
        return resNotFound;
    }
    *sdef = CFBridgingRetain(definition);
    return noErr;
}
