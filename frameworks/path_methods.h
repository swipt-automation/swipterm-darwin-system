// Routes methods of host classes that take or return file paths as strings.
#pragma once

#import <Foundation/Foundation.h>

#include "swipterm.h"

typedef struct {
    const char *cls;
    const char *selector;
    // Bit n set: argument n is a path, or the path or the URL of a file that the method can create.
    uint8_t paths;
    uint8_t creates;
    bool class_method;
    bool returns_path;
} path_method;

static id path_implementation(IMP original, path_method method) {
    SEL selector = sel_registerName(method.selector);
    void *(*call)(void *, SEL, void *, void *, void *, void *, void *, void *) = (void *)original;
    return ^void *(void *self, void *a0, void *a1, void *a2, void *a3, void *a4, void *a5) {
        void *arguments[6] = {a0, a1, a2, a3, a4, a5};
        __attribute__((objc_precise_lifetime)) NSString *paths[6];
        void *creations[6] = {};
        for (int index = 0; index < 6; ++index) {
            if ((((method.paths | method.creates) >> index) & 1) == 0 || arguments[index] == nullptr) {
                continue;
            }
            char host[PATH_MAX];
            id argument = (__bridge id)arguments[index];
            NSString *path = [argument isKindOfClass:NSURL.class] ? [argument path] : argument;
            if (path.length != 0 && !swipterm_path_to_host(path.fileSystemRepresentation, host, true)) {
                if (strncmp(method.selector, "init", 4) == 0) {
                    CFRelease(self);
                }
                return nullptr;
            }
            paths[index] = path.length != 0 ? @(host) : path;
            if (path == argument) {
                arguments[index] = (__bridge void *)paths[index];
            }
        }
        void *result;
        @try {
            for (int index = 0; index < 6; ++index) {
                if ((method.creates >> index) & 1) {
                    creations[index] = swipterm_creation_begin(paths[index].fileSystemRepresentation);
                }
            }
            result = call(self, selector, arguments[0], arguments[1], arguments[2], arguments[3], arguments[4],
                          arguments[5]);
        } @finally {
            for (int index = 0; index < 6; ++index) {
                swipterm_creation_end(creations[index]);
            }
        }
        char guest[PATH_MAX];
        if (!method.returns_path || result == nullptr ||
            !swipterm_path_to_guest([(__bridge NSString *)result fileSystemRepresentation], guest)) {
            return result;
        }
        return (void *)CFAutorelease((__bridge_retained CFTypeRef) @(guest));
    };
}

static void route_path_methods(const path_method *methods, size_t count) {
    for (size_t index = 0; index < count; ++index) {
        Class cls = objc_getClass(methods[index].cls);
        cls = methods[index].class_method ? object_getClass(cls) : cls;
        SEL selector = sel_registerName(methods[index].selector);
        Method method = class_getInstanceMethod(cls, selector);
        if (method != nullptr) {
            id implementation = path_implementation(method_getImplementation(method), methods[index]);
            swipterm_objc_route(cls, selector, imp_implementationWithBlock(implementation));
        }
    }
}
