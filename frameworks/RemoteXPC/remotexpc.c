#include <dlfcn.h>
#include <objc/runtime.h>
#include <stdint.h>
#include <sys/socket.h>
#include <unistd.h>
#include <xpc/xpc.h>

#include "swipterm.h"

extern id objc_retain(id object);
extern void objc_release(id object);

typedef id remote_device_t;
typedef id remote_service_t;
typedef xpc_object_t xpc_remote_connection_t;

static char service_version_key;
static char remote_device_key;

static struct {
    uint64_t (*version_flags)(remote_service_t);
    int64_t (*service_version)(remote_service_t);
    remote_device_t (*copy_device)(remote_service_t);
    uint64_t (*mode_flags)(remote_device_t);
    int (*create_socket)(remote_service_t);
    void (*heartbeat)(remote_device_t, dispatch_queue_t, void (^)(bool));
} rsd;

static struct {
    xpc_remote_connection_t (*create_with_fd)(int, dispatch_queue_t, uint64_t, uint64_t);
    int64_t (*service_version)(xpc_remote_connection_t);
    remote_device_t (*copy_device)(xpc_remote_connection_t);
} host;

static void load_apis(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *discovery = dlopen(
            "/System/Library/PrivateFrameworks/RemoteServiceDiscovery.framework/Versions/A/RemoteServiceDiscovery",
            RTLD_LAZY);
        if (discovery) {
            rsd.version_flags = dlsym(discovery, "remote_service_get_xpc_remote_connection_version_flags");
            rsd.service_version = dlsym(discovery, "remote_service_get_version");
            rsd.copy_device = dlsym(discovery, "remote_service_copy_device");
            rsd.mode_flags = dlsym(discovery, "remote_device_get_xpc_remote_connection_mode_flags");
            rsd.create_socket = dlsym(discovery, "remote_service_create_connected_socket");
            rsd.heartbeat = dlsym(discovery, "remote_device_heartbeat");
        }
        void *remote =
            dlopen("@host/System/Library/PrivateFrameworks/RemoteXPC.framework/Versions/A/RemoteXPC", RTLD_LAZY);
        if (remote) {
            host.create_with_fd = dlsym(remote, "xpc_remote_connection_create_with_connected_fd");
            host.service_version = dlsym(remote, "xpc_remote_connection_get_remote_service_version");
            host.copy_device = dlsym(remote, "xpc_remote_connection_copy_remote_device");
        }
    });
}

// Host RemoteXPC rejects guest OS_remote_service objects and accepts a connected socket.
SWIPTERM_EXPORT xpc_remote_connection_t xpc_remote_connection_create_with_remote_service(remote_service_t service,
                                                                                         dispatch_queue_t queue,
                                                                                         uint64_t flags) {
    load_apis();
    if (!host.create_with_fd) {
        return NULL;
    }

    uint64_t version_flags = rsd.version_flags ? rsd.version_flags(service) : 0;
    if ((version_flags >> 56) == 0 || (version_flags & 1ULL) != 0) {
        version_flags = 0x0100000000000006ULL;
    }
    remote_device_t device = rsd.copy_device ? rsd.copy_device(service) : NULL;
    if (device && rsd.mode_flags) {
        flags |= rsd.mode_flags(device);
    }

    int fd = rsd.create_socket ? rsd.create_socket(service) : -1;
    if (fd < 0 && device && rsd.heartbeat && rsd.create_socket) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        rsd.heartbeat(device, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(bool alive) {
            (void)alive;
            dispatch_semaphore_signal(done);
        });
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        dispatch_release(done);
        fd = rsd.create_socket(service);
    }
    if (fd < 0) {
        // The host constructor asserts fd >= 0. A closed peer delivers CONNECTION_INVALID on activation.
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0) {
            close(sv[1]);
            fd = sv[0];
        }
    }

    xpc_remote_connection_t connection = fd >= 0 ? host.create_with_fd(fd, queue, version_flags, flags) : NULL;
    if (connection) {
        xpc_object_t version = xpc_int64_create(rsd.service_version ? rsd.service_version(service) : 0);
        objc_setAssociatedObject((id)connection, &service_version_key, (id)version, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        xpc_release(version);
        objc_setAssociatedObject((id)connection, &remote_device_key, device, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_release(device);
    return connection;
}

SWIPTERM_EXPORT int64_t xpc_remote_connection_get_remote_service_version(xpc_remote_connection_t connection) {
    xpc_object_t version = (xpc_object_t)objc_getAssociatedObject((id)connection, &service_version_key);
    if (version) {
        return xpc_int64_get_value(version);
    }
    load_apis();
    return host.service_version ? host.service_version(connection) : 0;
}

SWIPTERM_EXPORT remote_device_t xpc_remote_connection_copy_remote_device(xpc_remote_connection_t connection) {
    remote_device_t device = objc_getAssociatedObject((id)connection, &remote_device_key);
    if (device) {
        return objc_retain(device);
    }
    load_apis();
    return host.copy_device ? host.copy_device(connection) : NULL;
}
