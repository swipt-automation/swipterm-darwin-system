#pragma once

#import <Foundation/Foundation.h>

#include "swipterm.h"

static NSString *sqlite_path(NSString *filename, bool to_host) {
    NSURLComponents *uri = nil;
    NSString *path = filename;
    if ([filename hasPrefix:@"file:"]) {
        uri = [NSURLComponents componentsWithString:filename];
        path = uri.path;
        for (NSURLQueryItem *item in uri.queryItems) {
            if ([item.name isEqualToString:@"mode"] && [item.value isEqualToString:@"memory"]) {
                return filename;
            }
        }
    }
    const char *source = path.UTF8String;
    if (!source) {
        return nil;
    }
    if (!*source || [path isEqualToString:@":memory:"]) {
        return filename;
    }
    char translated[PATH_MAX];
    if (to_host) {
        if (!swipterm_path_to_host(source, translated, true)) {
            return nil;
        }
    } else if (!swipterm_path_to_guest(source, translated)) {
        return filename;
    }
    if (!uri) {
        return @(translated);
    }
    uri.path = @(translated);
    return uri.string;
}
