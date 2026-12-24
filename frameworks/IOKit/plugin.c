// What the functions of IOUSBLib for devices and interfaces share.
#include "IOKit/plugin.h"

#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Interfaces

static usb_object *object_of_plugin(void *self) {
    return (usb_object *)((uint8_t *)self - offsetof(usb_object, plugin));
}

static bool is_id(REFIID id, CFUUIDRef uuid) {
    CFUUIDBytes bytes = CFUUIDGetUUIDBytes(uuid);
    return memcmp(&id, &bytes, sizeof(bytes)) == 0;
}

// Each version of the functions starts with those of the version before.
static bool is_functions_id(node_kind kind, REFIID id) {
    if (kind == NODE_DEVICE) {
        return is_id(id, kIOUSBDeviceInterfaceID100) || is_id(id, kIOUSBDeviceInterfaceID182) ||
               is_id(id, kIOUSBDeviceInterfaceID187) || is_id(id, kIOUSBDeviceInterfaceID197) ||
               is_id(id, kIOUSBDeviceInterfaceID245) || is_id(id, kIOUSBDeviceInterfaceID300) ||
               is_id(id, kIOUSBDeviceInterfaceID320) || is_id(id, kIOUSBDeviceInterfaceID400) ||
               is_id(id, kIOUSBDeviceInterfaceID500) || is_id(id, kIOUSBDeviceInterfaceID650) ||
               is_id(id, kIOUSBDeviceInterfaceID942);
    }
    return is_id(id, kIOUSBInterfaceInterfaceID100) || is_id(id, kIOUSBInterfaceInterfaceID182) ||
           is_id(id, kIOUSBInterfaceInterfaceID183) || is_id(id, kIOUSBInterfaceInterfaceID190) ||
           is_id(id, kIOUSBInterfaceInterfaceID192) || is_id(id, kIOUSBInterfaceInterfaceID197) ||
           is_id(id, kIOUSBInterfaceInterfaceID220) || is_id(id, kIOUSBInterfaceInterfaceID245) ||
           is_id(id, kIOUSBInterfaceInterfaceID300) || is_id(id, kIOUSBInterfaceInterfaceID398) ||
           is_id(id, kIOUSBInterfaceInterfaceID400) || is_id(id, kIOUSBInterfaceInterfaceID500) ||
           is_id(id, kIOUSBInterfaceInterfaceID550) || is_id(id, kIOUSBInterfaceInterfaceID650) ||
           is_id(id, kIOUSBInterfaceInterfaceID700) || is_id(id, kIOUSBInterfaceInterfaceID800) ||
           is_id(id, kIOUSBInterfaceInterfaceID942);
}

static HRESULT query(usb_object *object, REFIID id, LPVOID *result) {
    if (is_id(id, IUnknownUUID) || is_id(id, kIOCFPlugInInterfaceID)) {
        *result = &object->plugin;
    } else if (is_functions_id(object->node->kind, id)) {
        *result = &object->functions;
    } else {
        *result = nullptr;
        return E_NOINTERFACE;
    }
    ++object->references;
    return S_OK;
}

static void end_use(usb_object *object) {
    if (--object->uses == 0) {
        if (object->wake_port != MACH_PORT_NULL) {
            wake_port_release(object->wake_port);
        }
        node_release(object->node);
        free(object);
    }
}

static ULONG release(usb_object *object) {
    ULONG references = --object->references;
    if (references == 0) {
        object_close(&object->functions);
        if (object->notifications != nullptr) {
            IONotificationPortDestroy(object->notifications);
        }
        end_use(object);
    }
    return references;
}

static HRESULT plugin_query(void *self, REFIID id, LPVOID *result) {
    return query(object_of_plugin(self), id, result);
}

static ULONG plugin_add_reference(void *self) {
    return ++object_of_plugin(self)->references;
}

static ULONG plugin_release(void *self) {
    return release(object_of_plugin(self));
}

HRESULT object_query(void *self, REFIID id, LPVOID *result) {
    return query(object_of(self), id, result);
}

ULONG object_add_reference(void *self) {
    return ++object_of(self)->references;
}

ULONG object_release(void *self) {
    return release(object_of(self));
}

static IOReturn plugin_probe(void *, CFDictionaryRef, io_service_t, SInt32 *) {
    return kIOReturnSuccess;
}

static IOReturn plugin_start(void *, CFDictionaryRef, io_service_t) {
    return kIOReturnSuccess;
}

static IOReturn plugin_stop(void *) {
    return kIOReturnSuccess;
}

static const IOCFPlugInInterface plugin_functions = {
    .QueryInterface = plugin_query,
    .AddRef = plugin_add_reference,
    .Release = plugin_release,
    .version = 1,
    .Probe = plugin_probe,
    .Start = plugin_start,
    .Stop = plugin_stop,
};

IOReturn plugin_create(node *node, CFUUIDRef type, CFUUIDRef interface, IOCFPlugInInterface ***plugin) {
    static _Atomic uint32_t owners;
    CFUUIDRef own_type = node->kind == NODE_DEVICE ? kIOUSBDeviceUserClientTypeID : kIOUSBInterfaceUserClientTypeID;
    if (node->kind == NODE_SERIAL || !CFEqual(type, own_type) || !CFEqual(interface, kIOCFPlugInInterfaceID)) {
        return kIOReturnUnsupported;
    }
    usb_object *object = calloc(1, sizeof(*object));
    object->plugin = &plugin_functions;
    if (node->kind == NODE_DEVICE) {
        object->functions.device = &device_functions;
    } else {
        object->functions.interface = &interface_functions;
    }
    object->references = object->uses = 1;
    object->node = node;
    object->owner = ++owners;
    node_retain(node);
    *plugin = (IOCFPlugInInterface **)&object->plugin;
    return kIOReturnSuccess;
}

// MARK: - Completions

IONotificationPortRef object_notification_port(void *self) {
    usb_object *object = object_of(self);
    if (object->notifications == nullptr) {
        object->notifications = IONotificationPortCreate(kIOMainPortDefault);
        object->wake_port = wake_port_retain(IONotificationPortGetMachPort(object->notifications));
    }
    return object->notifications;
}

IOReturn object_create_port(void *self, mach_port_t *port) {
    object_notification_port(self);
    if (port != nullptr) {
        *port = object_port(self);
    }
    return kIOReturnSuccess;
}

mach_port_t object_port(void *self) {
    return object_of(self)->wake_port;
}

IOReturn object_create_source(void *self, CFRunLoopSourceRef *source) {
    object_notification_port(self);
    if (source != nullptr) {
        *source = (CFRunLoopSourceRef)CFRetain(object_source(self));
    }
    return kIOReturnSuccess;
}

CFRunLoopSourceRef object_source(void *self) {
    const usb_object *object = object_of(self);
    return object->notifications != nullptr ? IONotificationPortGetRunLoopSource(object->notifications) : nullptr;
}

void object_complete(usb_object *object, IOAsyncCallback1 callback, void *context, IOReturn status,
                     uintptr_t argument) {
    struct {
        IOReturn status;
        uintptr_t argument;
    } __attribute__((packed)) content = {status, argument};

    const wake_message message = {
        .type = kIOAsyncCompletionNotificationType,
        .reference =
            {[kIOAsyncCalloutFuncIndex] = (uintptr_t)callback, [kIOAsyncCalloutRefconIndex] = (uintptr_t)context},
        .content = &content,
        .content_size = sizeof(content),
    };
    wake_send(object->wake_port, &message, true);
    end_use(object);
}

IOReturn object_transfer(usb_object *object, const transfer *request, IOAsyncCallback1 callback, void *context) {
    if (object->notifications == nullptr) {
        return kIOUSBNoAsyncPortErr;
    }
    ++object->uses;
    transfer_start(request, ^(IOReturn status, uint32_t length, const usb_packet *, uint32_t) {
        object_complete(object, callback, context, status, length);
    });
    return kIOReturnSuccess;
}

// MARK: - Exclusive access

static IOReturn claim(const usb_object *object, usb_message_kind kind) {
    const usb_claim request = {object->node->device->info.device, object->owner, object->node->interface};
    return connection_request(kind, &request, sizeof(request));
}

IOReturn object_open(void *self) {
    usb_object *object = object_of(self);
    if (object->open) {
        return kIOReturnSuccess;
    }
    IOReturn status = claim(object, USB_OPEN);
    object->open = status == kIOReturnSuccess;
    return status;
}

IOReturn object_abort(const usb_object *object, uint8_t endpoint) {
    const usb_pipe request = {object->node->device->info.device, endpoint};
    return connection_request(USB_ABORT, &request, sizeof(request));
}

IOReturn object_close(void *self) {
    usb_object *object = object_of(self);
    if (!object->open) {
        return kIOReturnNotOpen;
    }
    object->open = false;
    return claim(object, USB_CLOSE);
}

// MARK: - Requests

transfer control_transfer(const usb_object *object, const control_request *control) {
    const IOUSBDevRequest *request = control->request;
    transfer transfer = {
        .device = object->node->device->info.device,
        .buffer = request->pData,
        .length = request->wLength,
        .timeout = control->completion_timeout != 0 ? control->completion_timeout : control->data_timeout,
    };

    const struct {
        uint8_t type;
        uint8_t request;
        uint16_t value;
        uint16_t index;
        uint16_t length;
    } setup = {request->bmRequestType, request->bRequest, request->wValue, request->wIndex, request->wLength};

    static_assert(sizeof(setup) == sizeof(transfer.setup));
    memcpy(transfer.setup, &setup, sizeof(setup));
    return transfer;
}

static const IOUSBDeviceDescriptor *device_descriptor(void *self) {
    return (const IOUSBDeviceDescriptor *)object_of(self)->node->device->info.descriptor;
}

IOReturn device_vendor(void *self, UInt16 *vendor) {
    *vendor = device_descriptor(self)->idVendor;
    return kIOReturnSuccess;
}

IOReturn device_product(void *self, UInt16 *product) {
    *product = device_descriptor(self)->idProduct;
    return kIOReturnSuccess;
}

IOReturn device_release_number(void *self, UInt16 *number) {
    *number = device_descriptor(self)->bcdDevice;
    return kIOReturnSuccess;
}

IOReturn device_location(void *self, UInt32 *location) {
    *location = object_of(self)->node->device->info.location;
    return kIOReturnSuccess;
}

// The bus is out of reach, and transfers start as soon as they can. Its time passes like that of any other.
static uint64_t bus_time(AbsoluteTime *time) {
    uint64_t now = mach_absolute_time();
    memcpy(time, &now, sizeof(now));
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return now * timebase.numer / timebase.denom;
}

IOReturn bus_frame(void *, UInt64 *frame, AbsoluteTime *time) {
    *frame = bus_time(time) / NSEC_PER_MSEC;
    return kIOReturnSuccess;
}

IOReturn bus_microframe(void *, UInt64 *frame, AbsoluteTime *time) {
    *frame = bus_time(time) / (NSEC_PER_MSEC / 8);
    return kIOReturnSuccess;
}

IOReturn library_version(void *, NumVersion *library, NumVersion *family) {
    const NumVersion version = {.majorRev = 9, .minorAndBugRev = 0x42, .stage = finalStage};
    if (library != nullptr) {
        *library = version;
    }
    if (family != nullptr) {
        *family = version;
    }
    return kIOReturnSuccess;
}

IOReturn unsupported_notification(void *, UInt64, IOAsyncCallback2, void *, UInt64 *) {
    return kIOReturnUnsupported;
}

IOReturn unsupported_token(void *, UInt64) {
    return kIOReturnUnsupported;
}
