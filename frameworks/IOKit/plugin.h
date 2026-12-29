#pragma once

#include "IOKit/iokit.h"

// What programs hold as an IOCFPlugInInterface and as the functions of IOUSBLib for a device or an interface.
typedef struct {
    const IOCFPlugInInterface *plugin;

    union {
        const IOUSBDeviceInterface942 *device;
        const IOUSBInterfaceInterface942 *interface;
    } functions;

    // Those of the program, and those of the program as a whole and of the running transfers.
    _Atomic uint32_t references;
    _Atomic uint32_t uses;
    node *node;
    // Tells the host apart the objects of a process that open the same interface.
    uint32_t owner;
    bool open;
    IONotificationPortRef notifications;
    mach_port_t wake_port;
} usb_object;

extern const IOUSBDeviceInterface942 device_functions;
extern const IOUSBInterfaceInterface942 interface_functions;

static inline usb_object *object_of(void *functions) {
    return (usb_object *)((uint8_t *)functions - offsetof(usb_object, functions));
}

HRESULT object_query(void *self, REFIID id, LPVOID *result);
ULONG object_add_reference(void *self);
ULONG object_release(void *self);

IOReturn object_create_source(void *self, CFRunLoopSourceRef *source);
CFRunLoopSourceRef object_source(void *self);
IOReturn object_create_port(void *self, mach_port_t *port);
mach_port_t object_port(void *self);
IONotificationPortRef object_notification_port(void *self);

IOReturn object_open(void *self);
IOReturn object_close(void *self);
IOReturn object_abort(const usb_object *object, uint8_t endpoint);

// Calls `callback` in the program with the result of a transfer.
void object_complete(usb_object *object, IOAsyncCallback1 callback, void *context, IOReturn status, uintptr_t argument);
// Starts a transfer, whose completion calls object_complete.
IOReturn object_transfer(usb_object *object, const transfer *request, IOAsyncCallback1 callback, void *context);

typedef struct {
    const IOUSBDevRequest *request;
    uint32_t data_timeout;
    uint32_t completion_timeout;
} control_request;

transfer control_transfer(const usb_object *object, const control_request *request);

IOReturn device_vendor(void *self, UInt16 *vendor);
IOReturn device_product(void *self, UInt16 *product);
IOReturn device_release_number(void *self, UInt16 *number);
IOReturn device_location(void *self, UInt32 *location);
IOReturn bus_frame(void *self, UInt64 *frame, AbsoluteTime *time);
IOReturn bus_microframe(void *self, UInt64 *frame, AbsoluteTime *time);
IOReturn library_version(void *self, NumVersion *library, NumVersion *family);
IOReturn unsupported_notification(void *self, UInt64 mask, IOAsyncCallback2 callback, void *context, UInt64 *token);
IOReturn unsupported_token(void *self, UInt64 token);
