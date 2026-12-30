#pragma once

#import <Foundation/Foundation.h>

#include "swipterm.h"
#include <string.h>

static inline NSString *host_path(NSString *path, bool follow) {
    if (path.length == 0) {
        return path;
    }
    const char *guest = path.UTF8String;
    char host[PATH_MAX];
    const char *translated = host_cpath(guest, follow, host);
    if (translated == nullptr) {
        return nil;
    }
    return strcmp(translated, guest) == 0 ? path : @(translated);
}

static inline NSString *guest_path(NSString *host) {
    if (![host hasPrefix:@"/"]) {
        return host;
    }
    char guest[PATH_MAX];
    swipterm_path_to_guest(host.UTF8String, guest);
    return strcmp(guest, host.UTF8String) == 0 ? host : @(guest);
}

static inline NSURL *url_for_host_path(NSString *host, BOOL directory) {
    return host == nil ? nil : [NSURL fileURLWithPath:host isDirectory:directory];
}

static inline NSURL *resource_url(NSURL *url, bool follow) {
    if (!url.isFileURL) {
        return url;
    }
    NSString *source = url.path;
    NSString *host = host_path(source, follow);
    return source == host ? url : url_for_host_path(host, url.hasDirectoryPath);
}

static inline NSURL *guest_url(NSURL *url) {
    if (!url.isFileURL) {
        return url;
    }
    NSURL *base = url.baseURL;
    if (base != nil && !url.relativePath.isAbsolutePath) {
        NSURL *guest = guest_url(base);
        return guest == base ? url : [NSURL URLWithString:url.relativeString relativeToURL:guest];
    }
    NSString *path = url.path;
    NSString *guest = guest_path(path);
    if (path == guest) {
        return url;
    }
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:YES];
    if (url.hasDirectoryPath && ![guest hasSuffix:@"/"]) {
        guest = [guest stringByAppendingString:@"/"];
    }
    components.path = guest;
    return components.URL;
}

static inline NSError *guest_file_error(NSError *error);

static inline id guest_result(id value) {
    if ([value isKindOfClass:NSURL.class]) {
        return guest_url(value);
    }
    if ([value isKindOfClass:NSError.class]) {
        return guest_file_error(value);
    }
    if ([value isKindOfClass:NSString.class]) {
        if ([value hasPrefix:@"file:"]) {
            NSURL *url = [NSURL URLWithString:value];
            NSURL *guest = guest_url(url);
            return guest != url ? guest.absoluteString : value;
        }
        return guest_path(value);
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSArray *array = value;
        NSMutableArray *mapped = nil;
        for (NSUInteger i = 0; i < array.count; i++) {
            id entry = array[i];
            id guest = guest_result(entry);
            if (guest != entry) {
                mapped = mapped ?: [array mutableCopy];
                mapped[i] = guest;
            }
        }
        return mapped ?: array;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSDictionary *dictionary = value;
        NSMutableDictionary *mapped = nil;
        for (id key in dictionary) {
            id entry = dictionary[key];
            id guest = guest_result(entry);
            if (guest != entry) {
                mapped = mapped ?: [dictionary mutableCopy];
                mapped[key] = guest;
            }
        }
        return mapped ?: dictionary;
    }
    return value;
}

static inline NSError *guest_file_error(NSError *error) {
    NSDictionary *info = error.userInfo;
    NSDictionary *guest = guest_result(info);
    return guest == info ? error : [NSError errorWithDomain:error.domain code:error.code userInfo:guest];
}
