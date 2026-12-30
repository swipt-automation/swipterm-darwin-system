// Shared parts of the CoreFoundation of the container, which adapts the host's CoreFoundation to guest processes. Only
// guests call what it defines; the host's libraries keep calling the host's CoreFoundation.
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>

#include "cf_file_url.h"

// The host's implementation of the function `name`.
#define HOST(name)                                                                                                     \
    ({                                                                                                                 \
        static typeof(&name) function;                                                                                 \
        if (function == nullptr) {                                                                                     \
            function = (typeof(&name))dlsym(                                                                           \
                dlopen("@host/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",           \
                       RTLD_LAZY),                                                                                     \
                #name);                                                                                                \
        }                                                                                                              \
        function;                                                                                                      \
    })

#define EXPORT SWIPTERM_EXPORT

CFStringRef host_string(CFStringRef path, bool follow);
CFURLRef path_url(CFAllocatorRef allocator, const char *path, bool directory);
CFURLRef host_url(const char *path, bool directory);
bool in_container(const char *host);
CFTypeRef guest_result(CFTypeRef result CF_CONSUMED) CF_RETURNS_RETAINED;

Boolean set_quarantine(CFURLRef url, CFTypeRef value, CFErrorRef *error);
Boolean copy_quarantine(CFURLRef url, CFTypeRef *value, CFErrorRef *error);
Class url_class(void);
void return_url_error(CFErrorRef *error, CFErrorRef failure);
Boolean _CFURLCacheResourcePropertiesForKeys(CFURLRef url, CFArrayRef keys, CFErrorRef *error);

bool guest_home(char home[PATH_MAX]);
bool user_home(const char *name, char home[PATH_MAX]);

// The identifier of the main bundle, or the name of the program when it has none, which names the preferences domain
// of the process.
CFStringRef current_application(void);
