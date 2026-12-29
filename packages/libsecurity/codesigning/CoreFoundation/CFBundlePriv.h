#pragma once

#include <CoreFoundation/CoreFoundation.h>

__BEGIN_DECLS

extern const CFStringRef _kCFBundleResourceSpecificationKey;

CFBundleRef _CFBundleCreateUnique(CFAllocatorRef allocator, CFURLRef url);
CFBundleRef _CFBundleCreateWithExecutableURLIfMightBeBundle(CFAllocatorRef allocator, CFURLRef url);
CFURLRef _CFBundleCopyInfoPlistURL(CFBundleRef bundle);

__END_DECLS
