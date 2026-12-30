// The private interface of the container's libSystem to the libraries of the system that stand in front of host
// libraries. The runtime provides these functions; nothing else does.
#pragma once

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __OBJC__
#include <objc/runtime.h>
#include <xpc/xpc.h>
#define SWIPTERM_PACKAGE_TYPES sel_registerName("swiptermRegisteredPackageTypes")
#else
typedef struct objc_class *Class;
typedef struct objc_selector *SEL;
typedef void (*IMP)(void);
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define SWIPTERM_EXPORT __attribute__((visibility("default")))

// Only guest paths, absolute or relative to the guest working directory. Failure sets errno.
bool swipterm_path_to_host(const char *guest, char host[PATH_MAX], bool follow);

static inline const char *host_cpath(const char *guest, bool follow, char host[PATH_MAX]) {
    if (guest == nullptr || guest[0] == '\0') {
        return guest;
    }
    return swipterm_path_to_host(guest, host, follow) ? host : nullptr;
}

// Returns whether the container shows `host`, even if the guest path is identical.
// Writes the guest path when visible and the original host path otherwise.
bool swipterm_path_to_guest(const char *host, char guest[PATH_MAX]);

// Host code creates files that belong to the owner of the container. Around a call that can create the file or the
// directory at the host path `host`, these give what it creates to the current user.
void *swipterm_creation_begin(const char *host);
void swipterm_creation_end(void *creation);
// An output stream creates its file when it opens, which takes the host path from an NSString associated by this
// selector. CoreFoundation and Foundation share the streams.
#define SWIPTERM_STREAM_PATH "swiptermStreamPath"

// Whether the guest loader has mapped this host library. Older runners do not expose their mappings.
bool swipterm_host_library_is_mapped(const char *host_executable) __attribute__((weak_import));

// Shows the directory `source` at `path`, as the volume `device` of `owner`. Only for root.
// `flags` may have MNT_RDONLY and MNT_DONTBROWSE.
int swipterm_mount(const char *source, const char *path, uid_t owner, dev_t device, int flags);
// unmount(2) that tells which process keeps the volume busy.
int swipterm_unmount(const char *path, int flags, pid_t *busy);

// A connection to the USB devices of the container, which only read, write and close accept, or -1. Older runners do
// not have it.
int swipterm_usb_connect(void) __attribute__((weak_import));
int swipterm_device_connect(void) __attribute__((weak_import));

int swipterm_crash_reporting(bool enabled);
void swipterm_distributed_listen(void (*handler)(const void *bytes, size_t length));
void swipterm_distributed_post(const void *bytes, size_t length);

// Runs the host command at `path` with the three descriptors, in place of a process. Returns the connection that keeps
// it running, or -1 with errno.
int swipterm_command_open(const char *path, char *const argv[], const int stdio[3]);
void swipterm_command_close(int connection);

// notify_register_check(3) for a notification of the host instead of one of the container.
uint32_t swipterm_notify_register_host_check(const char *name, int *token);

void *swipterm_missing_symbol(const char *library, const char *name);

#ifdef __OBJC__
// Performs a request that names what to do to the services of launchd under the key "launchd", as launchctl(1) does.
// Returns the reply, or NULL with errno, which can be an error number of launchd.
xpc_object_t swipterm_launchd_request(xpc_object_t request) XPC_RETURNS_RETAINED;
xpc_connection_t swipterm_xpc_register_listener(const char *name, xpc_connection_t listener) XPC_RETURNS_RETAINED;
#endif

IMP swipterm_objc_original(Class cls, SEL selector);
IMP swipterm_objc_route(Class cls, SEL selector, IMP guest_caller);

#ifdef __cplusplus
}
#endif
