#pragma once

#include <dispatch/dispatch.h>
#include <dlfcn.h>

static inline void *host_function(const char *name) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ library = dlopen("@host/System/Library/" HOST_FRAMEWORK, RTLD_LAZY); });
    return library != nullptr ? dlsym(library, name) : nullptr;
}

#define HOST(name) ((typeof(&name))host_function(#name))
