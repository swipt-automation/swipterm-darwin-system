#pragma once

#include <CoreFoundation/CoreFoundation.h>

__BEGIN_DECLS

typedef struct __CFRuntimeClass {
    CFIndex version;
    const char *className;
    void (*init)(CFTypeRef object);
    CFTypeRef (*copy)(CFAllocatorRef allocator, CFTypeRef object);
    void (*finalize)(CFTypeRef object);
    Boolean (*equal)(CFTypeRef first, CFTypeRef second);
    CFHashCode (*hash)(CFTypeRef object);
    CFStringRef (*copyFormattingDesc)(CFTypeRef object, CFDictionaryRef options);
    CFStringRef (*copyDebugDesc)(CFTypeRef object);
    void (*reclaim)(CFTypeRef object);
    uint32_t (*refcount)(intptr_t operation, CFTypeRef object);
    uintptr_t requiredAlignment;
} CFRuntimeClass;

typedef struct __CFRuntimeBase {
    uintptr_t _cfisa;
    uint64_t _cfinfoa;
} CFRuntimeBase;

enum {
    _kCFRuntimeNotATypeID = 0,
    _kCFRuntimeCustomRefCount = 1UL << 3,
};

CFTypeID _CFRuntimeRegisterClass(const CFRuntimeClass *runtimeClass);
CFTypeRef _CFRuntimeCreateInstance(CFAllocatorRef allocator, CFTypeID type, CFIndex extraBytes,
                                   unsigned char *category);

__END_DECLS
