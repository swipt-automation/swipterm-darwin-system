// The functions of IOUSBLib for a device.
#include "IOKit/plugin.h"

static const IOUSBDeviceDescriptor *descriptor_of(void *self) {
    return (const IOUSBDeviceDescriptor *)object_of(self)->node->device->info.descriptor;
}

static const usb_device_info *info_of(void *self) {
    return &object_of(self)->node->device->info;
}

// MARK: - Description

#define DESCRIPTOR_GETTER(name, field)                                                                                 \
    static IOReturn name(void *self, UInt8 *value) {                                                                   \
        *value = descriptor_of(self)->field;                                                                           \
        return kIOReturnSuccess;                                                                                       \
    }

DESCRIPTOR_GETTER(device_class, bDeviceClass)
DESCRIPTOR_GETTER(device_subclass, bDeviceSubClass)
DESCRIPTOR_GETTER(device_protocol, bDeviceProtocol)
DESCRIPTOR_GETTER(configuration_count, bNumConfigurations)
DESCRIPTOR_GETTER(manufacturer_string, iManufacturer)
DESCRIPTOR_GETTER(product_string, iProduct)
DESCRIPTOR_GETTER(serial_number_string, iSerialNumber)

static IOReturn device_address(void *self, USBDeviceAddress *address) {
    *address = info_of(self)->address;
    return kIOReturnSuccess;
}

static IOReturn device_speed(void *self, UInt8 *speed) {
    *speed = info_of(self)->speed;
    return kIOReturnSuccess;
}

static IOReturn bus_power(void *, UInt32 *power) {
    // In units of 2 mA.
    *power = 250;
    return kIOReturnSuccess;
}

static IOReturn device_information(void *, UInt32 *information) {
    *information = kUSBInformationDeviceIsConnectedMask | kUSBInformationDeviceIsEnabledMask;
    return kIOReturnSuccess;
}

static IOReturn configuration_descriptor(void *self, UInt8 index, IOUSBConfigurationDescriptorPtr *descriptor) {
    *descriptor = (IOUSBConfigurationDescriptorPtr)device_configuration(object_of(self)->node->device, index);
    return *descriptor != nullptr ? kIOReturnSuccess : kIOReturnNotFound;
}

static IOReturn current_configuration(void *self, UInt8 *value) {
    *value = info_of(self)->configuration;
    return kIOReturnSuccess;
}

static IOReturn create_interface_iterator(void *self, IOUSBFindInterfaceRequest *request, io_iterator_t *iterator) {
    *iterator = interface_iterator(object_of(self)->node->device, request);
    return kIOReturnSuccess;
}

// MARK: - Control

static IOReturn change_device(void *self, usb_message_kind kind, const void *request, size_t size) {
    return object_of(self)->open ? connection_request(kind, request, size) : kIOReturnNotOpen;
}

static IOReturn set_configuration(void *self, UInt8 value) {
    const usb_configure request = {info_of(self)->device, value};
    return change_device(self, USB_SET_CONFIGURATION, &request, sizeof(request));
}

static IOReturn set_configuration_v2(void *self, UInt8 value, bool, bool) {
    return set_configuration(self, value);
}

static IOReturn reset_device(void *self) {
    const usb_reset request = {info_of(self)->device, false};
    return change_device(self, USB_RESET, &request, sizeof(request));
}

static IOReturn reenumerate(void *self, UInt32) {
    const usb_reset request = {info_of(self)->device, true};
    return change_device(self, USB_RESET, &request, sizeof(request));
}

// The host keeps devices awake and has no way to suspend them.
static IOReturn suspend_device(void *self, Boolean suspend) {
    if (!object_of(self)->open) {
        return kIOReturnNotOpen;
    }
    return suspend ? kIOReturnUnsupported : kIOReturnSuccess;
}

static IOReturn abort_default_pipe(void *self) {
    return object_abort(object_of(self), 0);
}

static IOReturn device_request_with_timeout(void *self, IOUSBDevRequestTO *request) {
    const control_request control = {(const IOUSBDevRequest *)request, request->noDataTimeout,
                                     request->completionTimeout};
    const transfer transfer = control_transfer(object_of(self), &control);
    return transfer_run(&transfer, &request->wLenDone);
}

static IOReturn device_request(void *self, IOUSBDevRequest *request) {
    const control_request control = {request, kUSBDefaultControlNoDataTimeoutMS, kUSBDefaultControlCompletionTimeoutMS};
    const transfer transfer = control_transfer(object_of(self), &control);
    return transfer_run(&transfer, &request->wLenDone);
}

static IOReturn device_request_async_with_timeout(void *self, IOUSBDevRequestTO *request, IOAsyncCallback1 callback,
                                                  void *context) {
    const control_request control = {(const IOUSBDevRequest *)request, request->noDataTimeout,
                                     request->completionTimeout};
    const transfer transfer = control_transfer(object_of(self), &control);
    return object_transfer(object_of(self), &transfer, callback, context);
}

static IOReturn device_request_async(void *self, IOUSBDevRequest *request, IOAsyncCallback1 callback, void *context) {
    const control_request control = {request, kUSBDefaultControlNoDataTimeoutMS, kUSBDefaultControlCompletionTimeoutMS};
    const transfer transfer = control_transfer(object_of(self), &control);
    return object_transfer(object_of(self), &transfer, callback, context);
}

// MARK: - Power and bandwidth

static IOReturn request_extra_power(void *, UInt32, UInt32, UInt32 *available) {
    *available = 0;
    return kIOReturnUnsupported;
}

static IOReturn return_extra_power(void *, UInt32, UInt32) {
    return kIOReturnUnsupported;
}

static IOReturn extra_power(void *, UInt32, UInt32 *allocated) {
    *allocated = 0;
    return kIOReturnSuccess;
}

static IOReturn available_bandwidth(void *, UInt32 *) {
    return kIOReturnUnsupported;
}

const IOUSBDeviceInterface942 device_functions = {
    .QueryInterface = object_query,
    .AddRef = object_add_reference,
    .Release = object_release,
    .CreateDeviceAsyncEventSource = object_create_source,
    .GetDeviceAsyncEventSource = object_source,
    .CreateDeviceAsyncPort = object_create_port,
    .GetDeviceAsyncPort = object_port,
    .USBDeviceOpen = object_open,
    .USBDeviceClose = object_close,
    .GetDeviceClass = device_class,
    .GetDeviceSubClass = device_subclass,
    .GetDeviceProtocol = device_protocol,
    .GetDeviceVendor = device_vendor,
    .GetDeviceProduct = device_product,
    .GetDeviceReleaseNumber = device_release_number,
    .GetDeviceAddress = device_address,
    .GetDeviceBusPowerAvailable = bus_power,
    .GetDeviceSpeed = device_speed,
    .GetNumberOfConfigurations = configuration_count,
    .GetLocationID = device_location,
    .GetConfigurationDescriptorPtr = configuration_descriptor,
    .GetConfiguration = current_configuration,
    .SetConfiguration = set_configuration,
    .GetBusFrameNumber = bus_frame,
    .ResetDevice = reset_device,
    .DeviceRequest = device_request,
    .DeviceRequestAsync = device_request_async,
    .CreateInterfaceIterator = create_interface_iterator,
    .USBDeviceOpenSeize = object_open,
    .DeviceRequestTO = device_request_with_timeout,
    .DeviceRequestAsyncTO = device_request_async_with_timeout,
    .USBDeviceSuspend = suspend_device,
    .USBDeviceAbortPipeZero = abort_default_pipe,
    .USBGetManufacturerStringIndex = manufacturer_string,
    .USBGetProductStringIndex = product_string,
    .USBGetSerialNumberStringIndex = serial_number_string,
    .USBDeviceReEnumerate = reenumerate,
    .GetBusMicroFrameNumber = bus_microframe,
    .GetIOUSBLibVersion = library_version,
    .GetBusFrameNumberWithTime = bus_frame,
    .GetUSBDeviceInformation = device_information,
    .RequestExtraPower = request_extra_power,
    .ReturnExtraPower = return_extra_power,
    .GetExtraPowerAllocated = extra_power,
    .GetBandwidthAvailableForDevice = available_bandwidth,
    .SetConfigurationV2 = set_configuration_v2,
    .RegisterForNotification = unsupported_notification,
    .UnregisterNotification = unsupported_token,
    .AcknowledgeNotification = unsupported_token,
    .GetDeviceAsyncNotificationPort = object_notification_port,
};
