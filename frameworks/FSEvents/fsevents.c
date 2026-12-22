#include <CoreServices/CoreServices.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

#include "swipterm.h"

#define EXPORT SWIPTERM_EXPORT

#define HOST(name)                                                                                                     \
    ({                                                                                                                 \
        static typeof(&name) function;                                                                                 \
        if (function == nullptr) {                                                                                     \
            function = (typeof(&name))dlsym(                                                                           \
                dlopen("@host/System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices", RTLD_LAZY),   \
                #name);                                                                                                \
        }                                                                                                              \
        function;                                                                                                      \
    })

typedef struct {
    FSEventStreamCallback callback;
    FSEventStreamContext context;
    bool cf_types;
} stream;

// Events about the stream rather than a path (kFSEventStreamEventFlagUserDropped, KernelDropped, EventIdsWrapped and
// HistoryDone), which the guest gets whatever their path.
#define STREAM_EVENT_FLAGS 0x1Eu

static void stream_release(const void *info) {
    stream *own = (stream *)info;
    if (own->context.release != nullptr) {
        own->context.release(own->context.info);
    }
    free(own);
}

static void stream_forward(ConstFSEventStreamRef ref, void *info, size_t count, void *paths,
                           const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    stream *own = info;
    CFMutableArrayRef strings =
        own->cf_types ? CFArrayCreateMutable(nullptr, (CFIndex)count, &kCFTypeArrayCallBacks) : nullptr;
    char **names = own->cf_types ? nullptr : calloc(count, sizeof(char *));
    FSEventStreamEventFlags *visible_flags = malloc(count * sizeof(*visible_flags));
    FSEventStreamEventId *visible_ids = malloc(count * sizeof(*visible_ids));
    size_t visible = 0;
    for (size_t index = 0; index < count; ++index) {
        char host[PATH_MAX], guest[PATH_MAX];
        if (own->cf_types) {
            if (!CFStringGetFileSystemRepresentation(CFArrayGetValueAtIndex(paths, (CFIndex)index), host,
                                                     sizeof(host))) {
                continue;
            }
        } else {
            strlcpy(host, ((char **)paths)[index], sizeof(host));
        }
        if (!swipterm_path_to_guest(host, guest)) {
            if ((flags[index] & STREAM_EVENT_FLAGS) == 0) {
                continue;
            }
            guest[0] = '\0';
        }
        if (own->cf_types) {
            CFStringRef path = CFStringCreateWithFileSystemRepresentation(nullptr, guest);
            CFArrayAppendValue(strings, path);
            CFRelease(path);
        } else {
            names[visible] = strdup(guest);
        }
        visible_flags[visible] = flags[index];
        visible_ids[visible++] = ids[index];
    }
    if (visible > 0) {
        own->callback(ref, own->context.info, visible, own->cf_types ? (void *)strings : (void *)names, visible_flags,
                      visible_ids);
    }
    if (strings != nullptr) {
        CFRelease(strings);
    } else {
        for (size_t index = 0; index < visible; ++index) {
            free(names[index]);
        }
        free(names);
    }
    free(visible_flags);
    free(visible_ids);
}

EXPORT FSEventStreamRef FSEventStreamCreate(CFAllocatorRef allocator, FSEventStreamCallback callback,
                                            FSEventStreamContext *context, CFArrayRef paths, FSEventStreamEventId since,
                                            CFTimeInterval latency, FSEventStreamCreateFlags flags) {
    // Extended data carries paths in dictionaries, which this does not rewrite.
    if ((flags & kFSEventStreamCreateFlagUseExtendedData) != 0) {
        return nullptr;
    }
    CFIndex count = CFArrayGetCount(paths);
    CFMutableArrayRef hosts = CFArrayCreateMutable(nullptr, count, &kCFTypeArrayCallBacks);
    for (CFIndex index = 0; index < count; ++index) {
        char guest[PATH_MAX], host[PATH_MAX];
        if (!CFStringGetFileSystemRepresentation(CFArrayGetValueAtIndex(paths, index), guest, sizeof(guest)) ||
            !swipterm_path_to_host(guest, host, true)) {
            continue;
        }
        CFStringRef path = CFStringCreateWithFileSystemRepresentation(nullptr, host);
        CFArrayAppendValue(hosts, path);
        CFRelease(path);
    }
    stream *own = calloc(1, sizeof(*own));
    own->callback = callback;
    own->cf_types = (flags & kFSEventStreamCreateFlagUseCFTypes) != 0;
    if (context != nullptr) {
        own->context = *context;
        if (context->retain != nullptr) {
            own->context.info = (void *)context->retain(context->info);
        }
    }
    FSEventStreamContext host_context = {.info = own, .release = stream_release};
    FSEventStreamRef ref =
        HOST(FSEventStreamCreate)(allocator, stream_forward, &host_context, hosts, since, latency, flags);
    CFRelease(hosts);
    if (ref == nullptr) {
        stream_release(own);
    }
    return ref;
}

EXPORT CFArrayRef FSEventStreamCopyPathsBeingWatched(ConstFSEventStreamRef ref) {
    CFArrayRef paths = HOST(FSEventStreamCopyPathsBeingWatched)(ref);
    CFIndex count = CFArrayGetCount(paths);
    CFMutableArrayRef result = CFArrayCreateMutable(nullptr, count, &kCFTypeArrayCallBacks);
    for (CFIndex index = 0; index < count; ++index) {
        char host[PATH_MAX], guest[PATH_MAX];
        if (CFStringGetFileSystemRepresentation(CFArrayGetValueAtIndex(paths, index), host, sizeof(host)) &&
            swipterm_path_to_guest(host, guest)) {
            CFStringRef path = CFStringCreateWithFileSystemRepresentation(nullptr, guest);
            CFArrayAppendValue(result, path);
            CFRelease(path);
        }
    }
    CFRelease(paths);
    return result;
}
