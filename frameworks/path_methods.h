#pragma once

#import "file_url.h"
#include <errno.h>

typedef struct {
    const char *cls;
    const char *selector;
    // Bit n set: argument n is a path or URL. 'creates' also tracks ownership of the new file.
    uint8_t paths;
    uint8_t creates;
    // Output arguments after the first argument, or zero for none.
    uint8_t error;
    uint8_t output;
    bool class_method;
    bool translate_result;
} path_method;

// A host implementation can tail-call another routed method with the guest's return address.
static thread_local id __strong *forwarded_files;

static bool already_forwarded(id argument) {
    if (forwarded_files != nullptr) {
        for (int index = 0; index < 6; ++index) {
            id file = forwarded_files[index];
            if (argument == file || ([file isKindOfClass:NSURL.class] && [argument isEqual:[file path]])) {
                return true;
            }
        }
    }
    return false;
}

static id path_implementation(IMP original, path_method method) {
    SEL selector = sel_registerName(method.selector);
    void *(*call)(void *, SEL, void *, void *, void *, void *, void *, void *) = (void *)original;
    return ^void *(void *self, void *a0, void *a1, void *a2, void *a3, void *a4, void *a5) {
        void *arguments[6] = {a0, a1, a2, a3, a4, a5};
        NSError *__autoreleasing *error = method.error ? (NSError *__autoreleasing *)arguments[method.error] : nullptr;
        id files[6];
        for (int index = 0; index < 6; ++index) {
            if ((((method.paths | method.creates) >> index) & 1) == 0 || arguments[index] == nullptr) {
                continue;
            }
            id argument = (__bridge id)arguments[index];
            if (already_forwarded(argument)) {
                files[index] = argument;
                continue;
            }
            files[index] =
                [argument isKindOfClass:NSURL.class] ? resource_url(argument, true) : host_path(argument, true);
            if (files[index] == nil) {
                if (error != nullptr) {
                    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
                }
                if (strncmp(method.selector, "init", 4) == 0) {
                    CFRelease(self);
                }
                return nullptr;
            }
            arguments[index] = (__bridge void *)files[index];
        }
        void *creations[6] = {};
        id __strong *previous = forwarded_files;
        forwarded_files = files;
        void *result;
        @try {
            for (int index = 0; index < 6; ++index) {
                if ((method.creates >> index) & 1) {
                    creations[index] = swipterm_creation_begin([files[index] fileSystemRepresentation]);
                }
            }
            result = call(self, selector, arguments[0], arguments[1], arguments[2], arguments[3], arguments[4],
                          arguments[5]);
        } @finally {
            forwarded_files = previous;
            for (int index = 0; index < 6; ++index) {
                swipterm_creation_end(creations[index]);
            }
        }
        if (result == nullptr && error != nullptr) {
            *error = guest_file_error(*error);
        }
        if (result != nullptr && method.output && arguments[method.output] != nullptr) {
            id __autoreleasing *output = (id __autoreleasing *)arguments[method.output];
            *output = guest_result(*output);
        }
        if (method.translate_result && result != nullptr) {
            id guest = guest_result((__bridge id)result);
            if (guest != (__bridge id)result) {
                return (void *)CFAutorelease((__bridge_retained CFTypeRef)guest);
            }
        }
        return result;
    };
}

static void route_path_methods(const path_method *methods, size_t count) {
    for (size_t index = 0; index < count; ++index) {
        Class cls = objc_getClass(methods[index].cls);
        cls = methods[index].class_method ? object_getClass(cls) : cls;
        SEL selector = sel_registerName(methods[index].selector);
        IMP original = swipterm_objc_original(cls, selector);
        if (original != nullptr) {
            id implementation = path_implementation(original, methods[index]);
            swipterm_objc_route(cls, selector, imp_implementationWithBlock(implementation));
        }
    }
}
