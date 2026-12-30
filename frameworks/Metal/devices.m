#import <Foundation/Foundation.h>
#import "swipterm.h"
#include <dlfcn.h>

void metal_device_storage(Class cls);
void metal_device_libraries(Class cls);

static void prepare_device(id device) {
    if (!device) {
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = object_getClass(device);
        metal_device_storage(cls);
        metal_device_libraries(cls);
    });
}

static id (*create_device)(void) NS_RETURNS_RETAINED;
typedef void (^DeviceHandler)(id device, NSString *notification);

SWIPTERM_EXPORT NSString *const MTLDeviceWasAddedNotification = @"MTLDeviceWasAdded";
SWIPTERM_EXPORT NSString *const MTLDeviceWasRemovedNotification = @"MTLDeviceWasRemoved";
SWIPTERM_EXPORT NSString *const MTLDeviceRemovalRequestedNotification = @"MTLDeviceRemovalRequested";

static NSArray *(*copy_devices)(void)NS_RETURNS_RETAINED;
static NSArray *(*observe_devices)(id __strong *, DeviceHandler)NS_RETURNS_RETAINED;
static void (*remove_observer)(id);
static NSMapTable *observers;

static void load_devices(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *metal = dlopen("@host/System/Library/Frameworks/Metal.framework/Versions/A/Metal", RTLD_LAZY);
        if (metal) {
            create_device = dlsym(metal, "MTLCreateSystemDefaultDevice");
            copy_devices = dlsym(metal, "MTLCopyAllDevices");
            observe_devices = dlsym(metal, "MTLCopyAllDevicesWithObserver");
            remove_observer = dlsym(metal, "MTLRemoveDeviceObserver");
        }
        // The built-in Apple GPU cannot be hot-plugged. Metal retains each
        // registration and its block independently until the client removes it.
        if (!observe_devices || !remove_observer) {
            observers = [NSMapTable strongToStrongObjectsMapTable];
        }
    });
}

SWIPTERM_EXPORT id MTLCreateSystemDefaultDevice(void) NS_RETURNS_RETAINED {
    load_devices();
    id device = create_device();
    prepare_device(device);
    return device;
}

// Gives another device in place of one that macOS does not prefer. The host has only one.
SWIPTERM_EXPORT id _MTLOverrideCurrentPreferredDevice(id device NS_RELEASES_ARGUMENT) NS_RETURNS_RETAINED {
    return device;
}

static NSArray *prepare_devices(NSArray *devices) {
    for (id device in devices) {
        prepare_device(device);
    }
    return devices;
}

SWIPTERM_EXPORT NSArray *MTLCopyAllDevices(void) NS_RETURNS_RETAINED {
    load_devices();
    if (copy_devices) {
        return prepare_devices(copy_devices());
    }
    id device = MTLCreateSystemDefaultDevice();
    return device ? @[ device ] : @[];
}

SWIPTERM_EXPORT NSArray *MTLCopyAllDevicesWithObserver(id __strong *observer,
                                                       DeviceHandler handler) NS_RETURNS_RETAINED {
    load_devices();
    if (!observers) {
        return prepare_devices(observe_devices(observer, handler));
    }
    id token = [NSObject new];
    @synchronized(observers) {
        [observers setObject:[handler copy] forKey:token];
    }
    *observer = token;
    return MTLCopyAllDevices();
}

SWIPTERM_EXPORT void MTLRemoveDeviceObserver(id observer) {
    load_devices();
    if (!observers) {
        remove_observer(observer);
        return;
    }
    @synchronized(observers) {
        [observers removeObjectForKey:observer];
    }
}
