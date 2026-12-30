// The functions of IOUSBLib for an interface of a device.
#include "IOKit/plugin.h"

#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>

static usb_device *device_of(void *self) {
    return object_of(self)->node->device;
}

static const IOUSBConfigurationDescriptor *configuration_of(void *self) {
    return find_configuration(device_of(self), object_of(self)->node->configuration);
}

static const IOUSBInterfaceDescriptor *descriptor_of(void *self) {
    return node_interface(object_of(self)->node);
}

// MARK: - Description

#define DESCRIPTOR_GETTER(name, field)                                                                                 \
    static IOReturn name(void *self, UInt8 *value) {                                                                   \
        *value = descriptor_of(self)->field;                                                                           \
        return kIOReturnSuccess;                                                                                       \
    }

DESCRIPTOR_GETTER(interface_class, bInterfaceClass)
DESCRIPTOR_GETTER(interface_subclass, bInterfaceSubClass)
DESCRIPTOR_GETTER(interface_protocol, bInterfaceProtocol)
DESCRIPTOR_GETTER(interface_number, bInterfaceNumber)
DESCRIPTOR_GETTER(alternate_setting, bAlternateSetting)
DESCRIPTOR_GETTER(endpoint_count, bNumEndpoints)
DESCRIPTOR_GETTER(string_index, iInterface)

static IOReturn configuration_value(void *self, UInt8 *value) {
    *value = object_of(self)->node->configuration;
    return kIOReturnSuccess;
}

static IOReturn device(void *self, io_service_t *service) {
    *service = device_service(device_of(self));
    return *service != IO_OBJECT_NULL ? kIOReturnSuccess : kIOReturnNoDevice;
}

static IOUSBDescriptorHeader *next_associated_descriptor(void *self, const void *current, UInt8 type) {
    const IOUSBDescriptorHeader *descriptor = current != nullptr ? current : (const void *)descriptor_of(self);
    while ((descriptor = descriptor_next(configuration_of(self), descriptor)) != nullptr &&
           descriptor->bDescriptorType != kUSBInterfaceDesc) {
        if (type == kUSBAnyDesc || descriptor->bDescriptorType == type) {
            return (IOUSBDescriptorHeader *)descriptor;
        }
    }
    return nullptr;
}

static IOUSBDescriptorHeader *next_alternate_interface(void *self, const void *current,
                                                       IOUSBFindInterfaceRequest *request) {
    const IOUSBConfigurationDescriptor *configuration = configuration_of(self);
    const IOUSBDescriptorHeader *descriptor = current != nullptr ? current : (const void *)configuration;
    while ((descriptor = descriptor_next(configuration, descriptor)) != nullptr) {
        const IOUSBInterfaceDescriptor *interface = (const void *)descriptor;
        if (descriptor->bDescriptorType == kUSBInterfaceDesc &&
            interface->bInterfaceNumber == object_of(self)->node->interface && interface_matches(interface, request)) {
            return (IOUSBDescriptorHeader *)descriptor;
        }
    }
    return nullptr;
}

// MARK: - Endpoints

typedef struct {
    const IOUSBEndpointDescriptor *descriptor;
    const IOUSBSuperSpeedEndpointCompanionDescriptor *companion;
} endpoint;

static endpoint next_endpoint(const IOUSBConfigurationDescriptor *configuration, const void *after) {
    const IOUSBDescriptorHeader *descriptor = after;
    while ((descriptor = descriptor_next(configuration, descriptor)) != nullptr &&
           descriptor->bDescriptorType != kUSBInterfaceDesc) {
        if (descriptor->bDescriptorType == kUSBEndpointDesc) {
            const IOUSBDescriptorHeader *companion = descriptor_next(configuration, descriptor);
            bool has_companion = companion != nullptr && companion->bDescriptorType == kUSBSuperSpeedEndpointCompanion;
            return (endpoint){(const void *)descriptor, has_companion ? (const void *)companion : nullptr};
        }
    }
    return (endpoint){};
}

static endpoint find_endpoint(void *self, uint8_t alternate, uint8_t address) {
    const IOUSBConfigurationDescriptor *configuration = configuration_of(self);
    const IOUSBInterfaceDescriptor *interface =
        find_interface(configuration, object_of(self)->node->interface, alternate);
    endpoint found = {(const void *)interface, nullptr};
    while (found.descriptor != nullptr) {
        found = next_endpoint(configuration, found.descriptor);
        if (found.descriptor != nullptr && found.descriptor->bEndpointAddress == address) {
            break;
        }
    }
    return found;
}

static endpoint find_pipe(void *self, uint8_t pipe) {
    endpoint found = {(const void *)descriptor_of(self), nullptr};
    while (pipe-- > 0 && found.descriptor != nullptr) {
        found = next_endpoint(configuration_of(self), found.descriptor);
    }
    return found;
}

static IOUSBEndpointProperties endpoint_properties(void *self, const endpoint *endpoint) {
    const IOUSBEndpointDescriptor *descriptor = endpoint->descriptor;
    const IOUSBSuperSpeedEndpointCompanionDescriptor *companion = endpoint->companion;
    uint8_t type = descriptor->bmAttributes & 3;
    bool periodic = type == kUSBIsoc || type == kUSBInterrupt;
    IOUSBEndpointProperties properties = {
        .bVersion = kUSBEndpointPropertiesVersion3,
        .bDirection = descriptor->bEndpointAddress >> 7,
        .bEndpointNumber = descriptor->bEndpointAddress & 0xF,
        .bTransferType = type,
        .bSyncType = type == kUSBIsoc ? descriptor->bmAttributes >> 2 & 3 : 0,
        .bUsageType = periodic ? descriptor->bmAttributes >> 4 & 3 : 0,
        .bInterval = descriptor->bInterval,
        .wMaxPacketSize = descriptor->wMaxPacketSize & 0x7FF,
    };
    alternate_setting(self, &properties.bAlternateSetting);
    if (companion != nullptr) {
        properties.bMaxBurst = companion->bMaxBurst;
        properties.bMaxStreams = type == kUSBBulk ? companion->bmAttributes & 0x1F : 0;
        properties.bMult = type == kUSBIsoc ? companion->bmAttributes & 3 : 0;
        properties.wBytesPerInterval = companion->wBytesPerInterval;
    } else {
        // High speed endpoints may have up to two more transactions for each interval.
        properties.bMult = periodic ? descriptor->wMaxPacketSize >> 11 & 3 : 0;
        properties.wBytesPerInterval = properties.wMaxPacketSize * (properties.bMult + 1);
    }
    return properties;
}

static IOReturn pipe_properties_v3(void *self, UInt8 pipe, IOUSBEndpointProperties *properties) {
    if (!object_of(self)->open) {
        return kIOReturnNotOpen;
    }
    if (pipe == 0) {
        *properties = (IOUSBEndpointProperties){
            .bVersion = kUSBEndpointPropertiesVersion3,
            .bDirection = kUSBAnyDirn,
            .bTransferType = kUSBControl,
            .wMaxPacketSize = ((const IOUSBDeviceDescriptor *)device_of(self)->info.descriptor)->bMaxPacketSize0,
        };
        return kIOReturnSuccess;
    }
    endpoint endpoint = find_pipe(self, pipe);
    if (endpoint.descriptor == nullptr) {
        return kIOUSBUnknownPipeErr;
    }
    *properties = endpoint_properties(self, &endpoint);
    return kIOReturnSuccess;
}

static uint16_t largest_packet(const IOUSBEndpointProperties *properties) {
    return properties->wMaxPacketSize * (properties->bMult + 1);
}

static IOReturn pipe_properties_v2(void *self, UInt8 pipe, UInt8 *direction, UInt8 *number, UInt8 *type,
                                   UInt16 *packet_size, UInt8 *interval, UInt8 *burst, UInt8 *mult,
                                   UInt16 *bytes_per_interval) {
    IOUSBEndpointProperties properties;
    IOReturn status = pipe_properties_v3(self, pipe, &properties);
    if (status == kIOReturnSuccess) {
        *direction = properties.bDirection;
        *number = properties.bEndpointNumber;
        *type = properties.bTransferType;
        *packet_size = largest_packet(&properties);
        *interval = properties.bInterval;
        *burst = properties.bMaxBurst;
        *mult = properties.bMult;
        *bytes_per_interval = properties.wBytesPerInterval;
    }
    return status;
}

static IOReturn pipe_properties(void *self, UInt8 pipe, UInt8 *direction, UInt8 *number, UInt8 *type,
                                UInt16 *packet_size, UInt8 *interval) {
    UInt8 burst, mult;
    UInt16 bytes_per_interval;
    return pipe_properties_v2(self, pipe, direction, number, type, packet_size, interval, &burst, &mult,
                              &bytes_per_interval);
}

static IOReturn endpoint_properties_v3(void *self, IOUSBEndpointProperties *properties) {
    uint8_t alternate = properties->bAlternateSetting;
    endpoint endpoint = find_endpoint(self, alternate, properties->bDirection << 7 | properties->bEndpointNumber);
    if (endpoint.descriptor == nullptr) {
        return kIOUSBEndpointNotFound;
    }
    *properties = endpoint_properties(self, &endpoint);
    properties->bAlternateSetting = alternate;
    return kIOReturnSuccess;
}

static IOReturn endpoint_properties_v1(void *self, UInt8 alternate, UInt8 number, UInt8 direction, UInt8 *type,
                                       UInt16 *packet_size, UInt8 *interval) {
    IOUSBEndpointProperties properties = {
        .bAlternateSetting = alternate, .bDirection = direction, .bEndpointNumber = number};
    IOReturn status = endpoint_properties_v3(self, &properties);
    if (status == kIOReturnSuccess) {
        *type = properties.bTransferType;
        *packet_size = largest_packet(&properties);
        *interval = properties.bInterval;
    }
    return status;
}

// MARK: - Pipes

static IOReturn find_open_pipe(void *self, UInt8 pipe, uint8_t *address) {
    if (!object_of(self)->open) {
        return kIOReturnNotOpen;
    }
    endpoint endpoint = find_pipe(self, pipe);
    if (endpoint.descriptor == nullptr) {
        return kIOUSBUnknownPipeErr;
    }
    *address = pipe == 0 ? 0 : endpoint.descriptor->bEndpointAddress;
    return kIOReturnSuccess;
}

static IOReturn pipe_status(void *self, UInt8 pipe) {
    uint8_t address;
    return find_open_pipe(self, pipe, &address);
}

static IOReturn abort_pipe(void *self, UInt8 pipe) {
    uint8_t address;
    IOReturn status = find_open_pipe(self, pipe, &address);
    return status == kIOReturnSuccess ? object_abort(object_of(self), address) : status;
}

static IOReturn clear_stall(void *self, UInt8 pipe) {
    usb_pipe request = {.device = device_of(self)->info.device};
    IOReturn status = find_open_pipe(self, pipe, &request.endpoint);
    return status == kIOReturnSuccess ? connection_request(USB_CLEAR_STALL, &request, sizeof(request)) : status;
}

static IOReturn set_alternate(void *self, UInt8 alternate) {
    const node *node = object_of(self)->node;
    if (!object_of(self)->open) {
        return kIOReturnNotOpen;
    }
    if (find_interface(configuration_of(self), node->interface, alternate) == nullptr) {
        return kIOUSBInterfaceNotFound;
    }
    const usb_alternate request = {node->device->info.device, node->interface, alternate};
    IOReturn status = connection_request(USB_SET_ALTERNATE, &request, sizeof(request));
    if (status == kIOReturnSuccess && node->interface < sizeof(node->device->alternates)) {
        node->device->alternates[node->interface] = alternate;
    }
    return status;
}

// The host gives a pipe what its descriptor asks for.
static IOReturn set_pipe_policy(void *self, UInt8 pipe, UInt16 packet_size, UInt8 interval) {
    IOUSBEndpointProperties properties;
    IOReturn status = pipe_properties_v3(self, pipe, &properties);
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (packet_size > largest_packet(&properties) * (properties.bMaxBurst + 1)) {
        return kIOReturnBadArgument;
    }
    bool unchanged = packet_size >= largest_packet(&properties) &&
                     (properties.bTransferType != kUSBInterrupt || interval == properties.bInterval);
    return unchanged ? kIOReturnSuccess : kIOReturnUnsupported;
}

static IOReturn available_bandwidth(void *, UInt32 *) {
    return kIOReturnUnsupported;
}

static IOReturn frame_duration(void *self, UInt32 *microseconds) {
    *microseconds = device_of(self)->info.speed >= kUSBDeviceSpeedHigh ? kUSBHighSpeedMicrosecondsInFrame
                                                                       : kUSBFullSpeedMicrosecondsInFrame;
    return kIOReturnSuccess;
}

// MARK: - Transfers

typedef struct {
    UInt8 pipe;
    void *buffer;
    UInt32 size;
    UInt32 data_timeout;
    UInt32 completion_timeout;
} pipe_request;

static IOReturn pipe_transfer(void *self, const pipe_request *request, uint8_t direction, transfer *transfer) {
    *transfer = (typeof(*transfer)){
        .device = device_of(self)->info.device,
        .buffer = request->buffer,
        .length = request->size,
        .timeout = request->completion_timeout != 0 ? request->completion_timeout : request->data_timeout,
    };
    IOReturn status = find_open_pipe(self, request->pipe, &transfer->endpoint);
    if (status != kIOReturnSuccess) {
        return status;
    }
    return transfer->endpoint != 0 && transfer->endpoint >> 7 == direction ? kIOReturnSuccess : kIOReturnBadArgument;
}

static IOReturn run_pipe(void *self, const pipe_request *request, uint8_t direction, UInt32 *length) {
    transfer transfer;
    IOReturn status = pipe_transfer(self, request, direction, &transfer);
    return status == kIOReturnSuccess ? transfer_run(&transfer, length) : status;
}

static IOReturn start_pipe(void *self, const pipe_request *request, uint8_t direction, IOAsyncCallback1 callback,
                           void *context) {
    transfer transfer;
    IOReturn status = pipe_transfer(self, request, direction, &transfer);
    return status == kIOReturnSuccess ? object_transfer(object_of(self), &transfer, callback, context) : status;
}

static IOReturn read_pipe_with_timeout(void *self, UInt8 pipe, void *buffer, UInt32 *size, UInt32 data_timeout,
                                       UInt32 completion_timeout) {
    return run_pipe(self, &(pipe_request){pipe, buffer, *size, data_timeout, completion_timeout}, kUSBIn, size);
}

static IOReturn read_pipe(void *self, UInt8 pipe, void *buffer, UInt32 *size) {
    return read_pipe_with_timeout(self, pipe, buffer, size, 0, 0);
}

static IOReturn write_pipe_with_timeout(void *self, UInt8 pipe, void *buffer, UInt32 size, UInt32 data_timeout,
                                        UInt32 completion_timeout) {
    UInt32 written;
    return run_pipe(self, &(pipe_request){pipe, buffer, size, data_timeout, completion_timeout}, kUSBOut, &written);
}

static IOReturn write_pipe(void *self, UInt8 pipe, void *buffer, UInt32 size) {
    return write_pipe_with_timeout(self, pipe, buffer, size, 0, 0);
}

static IOReturn read_pipe_async_with_timeout(void *self, UInt8 pipe, void *buffer, UInt32 size, UInt32 data_timeout,
                                             UInt32 completion_timeout, IOAsyncCallback1 callback, void *context) {
    return start_pipe(self, &(pipe_request){pipe, buffer, size, data_timeout, completion_timeout}, kUSBIn, callback,
                      context);
}

static IOReturn read_pipe_async(void *self, UInt8 pipe, void *buffer, UInt32 size, IOAsyncCallback1 callback,
                                void *context) {
    return read_pipe_async_with_timeout(self, pipe, buffer, size, 0, 0, callback, context);
}

static IOReturn write_pipe_async_with_timeout(void *self, UInt8 pipe, void *buffer, UInt32 size, UInt32 data_timeout,
                                              UInt32 completion_timeout, IOAsyncCallback1 callback, void *context) {
    return start_pipe(self, &(pipe_request){pipe, buffer, size, data_timeout, completion_timeout}, kUSBOut, callback,
                      context);
}

static IOReturn write_pipe_async(void *self, UInt8 pipe, void *buffer, UInt32 size, IOAsyncCallback1 callback,
                                 void *context) {
    return write_pipe_async_with_timeout(self, pipe, buffer, size, 0, 0, callback, context);
}

// Requests to a control endpoint. That of the device serves all interfaces, which need not be open for it.
static IOReturn control_pipe(void *self, UInt8 pipe, const control_request *request, transfer *transfer) {
    *transfer = control_transfer(object_of(self), request);
    return pipe == 0 ? kIOReturnSuccess : find_open_pipe(self, pipe, &transfer->endpoint);
}

static IOReturn control_with_timeout(void *self, UInt8 pipe, IOUSBDevRequestTO *request) {
    const control_request control = {(const IOUSBDevRequest *)request, request->noDataTimeout,
                                     request->completionTimeout};
    transfer transfer;
    IOReturn status = control_pipe(self, pipe, &control, &transfer);
    return status == kIOReturnSuccess ? transfer_run(&transfer, &request->wLenDone) : status;
}

static IOReturn control(void *self, UInt8 pipe, IOUSBDevRequest *request) {
    const control_request control = {request, kUSBDefaultControlNoDataTimeoutMS, kUSBDefaultControlCompletionTimeoutMS};
    transfer transfer;
    IOReturn status = control_pipe(self, pipe, &control, &transfer);
    return status == kIOReturnSuccess ? transfer_run(&transfer, &request->wLenDone) : status;
}

static IOReturn control_async_with_timeout(void *self, UInt8 pipe, IOUSBDevRequestTO *request,
                                           IOAsyncCallback1 callback, void *context) {
    const control_request control = {(const IOUSBDevRequest *)request, request->noDataTimeout,
                                     request->completionTimeout};
    transfer transfer;
    IOReturn status = control_pipe(self, pipe, &control, &transfer);
    return status == kIOReturnSuccess ? object_transfer(object_of(self), &transfer, callback, context) : status;
}

static IOReturn control_async(void *self, UInt8 pipe, IOUSBDevRequest *request, IOAsyncCallback1 callback,
                              void *context) {
    const control_request control = {request, kUSBDefaultControlNoDataTimeoutMS, kUSBDefaultControlCompletionTimeoutMS};
    transfer transfer;
    IOReturn status = control_pipe(self, pipe, &control, &transfer);
    return status == kIOReturnSuccess ? object_transfer(object_of(self), &transfer, callback, context) : status;
}

// MARK: - Isochronous transfers

typedef struct {
    UInt8 pipe;
    void *buffer;
    UInt32 count;
    // IOUSBLowLatencyIsocFrame starts with the fields of IOUSBIsocFrame.
    void *frames;
    size_t stride;
} frames_request;

static IOUSBIsocFrame *frame_at(void *frames, size_t stride, uint32_t index) {
    return (IOUSBIsocFrame *)((uint8_t *)frames + index * stride);
}

static IOReturn start_frames(void *self, const frames_request *request, uint8_t direction, IOAsyncCallback1 callback,
                             void *context) {
    usb_object *object = object_of(self);
    if (object->notifications == nullptr) {
        return kIOUSBNoAsyncPortErr;
    }
    uint32_t count = request->count;
    size_t stride = request->stride;
    void *frames = request->frames;
    uint32_t *lengths = malloc((count + 1) * sizeof(*lengths)), size = 0;
    for (uint32_t index = 0; index < count; ++index) {
        size += lengths[index] = frame_at(frames, stride, index)->frReqCount;
    }
    transfer transfer;
    IOReturn status =
        pipe_transfer(self, &(pipe_request){request->pipe, request->buffer, size, 0, 0}, direction, &transfer);
    if (status != kIOReturnSuccess) {
        free(lengths);
        return status;
    }
    transfer.packets = lengths;
    transfer.packet_count = count;
    ++object->uses;
    transfer_start(&transfer, ^(IOReturn result, uint32_t, const usb_packet *packets, uint32_t packet_count) {
        uint64_t now = mach_absolute_time();
        for (uint32_t index = 0; index < count; ++index) {
            IOUSBIsocFrame *frame = frame_at(frames, stride, index);
            frame->frStatus = index < packet_count ? packets[index].status : result;
            frame->frActCount = index < packet_count ? (UInt16)packets[index].length : 0;
            if (stride == sizeof(IOUSBLowLatencyIsocFrame)) {
                memcpy(&((IOUSBLowLatencyIsocFrame *)frame)->frTimeStamp, &now, sizeof(now));
            }
        }
        object_complete(object, callback, context, result, (uintptr_t)frames);
    });
    free(lengths);
    return kIOReturnSuccess;
}

static IOReturn read_frames(void *self, UInt8 pipe, void *buffer, UInt64, UInt32 count, IOUSBIsocFrame *frames,
                            IOAsyncCallback1 callback, void *context) {
    return start_frames(self, &(frames_request){pipe, buffer, count, frames, sizeof(*frames)}, kUSBIn, callback,
                        context);
}

static IOReturn write_frames(void *self, UInt8 pipe, void *buffer, UInt64, UInt32 count, IOUSBIsocFrame *frames,
                             IOAsyncCallback1 callback, void *context) {
    return start_frames(self, &(frames_request){pipe, buffer, count, frames, sizeof(*frames)}, kUSBOut, callback,
                        context);
}

static IOReturn read_low_latency_frames(void *self, UInt8 pipe, void *buffer, UInt64, UInt32 count, UInt32,
                                        IOUSBLowLatencyIsocFrame *frames, IOAsyncCallback1 callback, void *context) {
    return start_frames(self, &(frames_request){pipe, buffer, count, frames, sizeof(*frames)}, kUSBIn, callback,
                        context);
}

static IOReturn write_low_latency_frames(void *self, UInt8 pipe, void *buffer, UInt64, UInt32 count, UInt32,
                                         IOUSBLowLatencyIsocFrame *frames, IOAsyncCallback1 callback, void *context) {
    return start_frames(self, &(frames_request){pipe, buffer, count, frames, sizeof(*frames)}, kUSBOut, callback,
                        context);
}

static IOReturn create_low_latency_buffer(void *, void **buffer, IOByteCount size, UInt32) {
    *buffer = calloc(1, size);
    return *buffer != nullptr ? kIOReturnSuccess : kIOReturnNoMemory;
}

static IOReturn destroy_low_latency_buffer(void *, void *buffer) {
    free(buffer);
    return kIOReturnSuccess;
}

// MARK: - Streams and power

static IOReturn supported_streams(void *self, UInt8 pipe, UInt32 *count) {
    *count = 0;
    return pipe_status(self, pipe);
}

static IOReturn create_streams(void *, UInt8, UInt32) {
    return kIOReturnUnsupported;
}

static IOReturn read_stream(void *, UInt8, UInt32, void *, UInt32 *, UInt32, UInt32) {
    return kIOReturnUnsupported;
}

static IOReturn write_stream(void *, UInt8, UInt32, void *, UInt32, UInt32, UInt32) {
    return kIOReturnUnsupported;
}

static IOReturn start_stream(void *, UInt8, UInt32, void *, UInt32, UInt32, UInt32, IOAsyncCallback1, void *) {
    return kIOReturnUnsupported;
}

// There are no drivers in the kernel that would match the interface.
static IOReturn register_driver(void *) {
    return kIOReturnSuccess;
}

static IOReturn set_device_idle_policy(void *self, UInt32) {
    return object_of(self)->open ? kIOReturnUnsupported : kIOReturnNotOpen;
}

static IOReturn set_pipe_idle_policy(void *self, UInt8 pipe, UInt32) {
    IOReturn status = pipe_status(self, pipe);
    return status == kIOReturnSuccess ? kIOReturnUnsupported : status;
}

const IOUSBInterfaceInterface942 interface_functions = {
    .QueryInterface = object_query,
    .AddRef = object_add_reference,
    .Release = object_release,
    .CreateInterfaceAsyncEventSource = object_create_source,
    .GetInterfaceAsyncEventSource = object_source,
    .CreateInterfaceAsyncPort = object_create_port,
    .GetInterfaceAsyncPort = object_port,
    .USBInterfaceOpen = object_open,
    .USBInterfaceClose = object_close,
    .GetInterfaceClass = interface_class,
    .GetInterfaceSubClass = interface_subclass,
    .GetInterfaceProtocol = interface_protocol,
    .GetDeviceVendor = device_vendor,
    .GetDeviceProduct = device_product,
    .GetDeviceReleaseNumber = device_release_number,
    .GetConfigurationValue = configuration_value,
    .GetInterfaceNumber = interface_number,
    .GetAlternateSetting = alternate_setting,
    .GetNumEndpoints = endpoint_count,
    .GetLocationID = device_location,
    .GetDevice = device,
    .SetAlternateInterface = set_alternate,
    .GetBusFrameNumber = bus_frame,
    .ControlRequest = control,
    .ControlRequestAsync = control_async,
    .GetPipeProperties = pipe_properties,
    .GetPipeStatus = pipe_status,
    .AbortPipe = abort_pipe,
    .ResetPipe = clear_stall,
    .ClearPipeStall = clear_stall,
    .ReadPipe = read_pipe,
    .WritePipe = write_pipe,
    .ReadPipeAsync = read_pipe_async,
    .WritePipeAsync = write_pipe_async,
    .ReadIsochPipeAsync = read_frames,
    .WriteIsochPipeAsync = write_frames,
    .ControlRequestTO = control_with_timeout,
    .ControlRequestAsyncTO = control_async_with_timeout,
    .ReadPipeTO = read_pipe_with_timeout,
    .WritePipeTO = write_pipe_with_timeout,
    .ReadPipeAsyncTO = read_pipe_async_with_timeout,
    .WritePipeAsyncTO = write_pipe_async_with_timeout,
    .USBInterfaceGetStringIndex = string_index,
    .USBInterfaceOpenSeize = object_open,
    .ClearPipeStallBothEnds = clear_stall,
    .SetPipePolicy = set_pipe_policy,
    .GetBandwidthAvailable = available_bandwidth,
    .GetEndpointProperties = endpoint_properties_v1,
    .LowLatencyReadIsochPipeAsync = read_low_latency_frames,
    .LowLatencyWriteIsochPipeAsync = write_low_latency_frames,
    .LowLatencyCreateBuffer = create_low_latency_buffer,
    .LowLatencyDestroyBuffer = destroy_low_latency_buffer,
    .GetBusMicroFrameNumber = bus_microframe,
    .GetFrameListTime = frame_duration,
    .GetIOUSBLibVersion = library_version,
    .FindNextAssociatedDescriptor = next_associated_descriptor,
    .FindNextAltInterface = next_alternate_interface,
    .GetBusFrameNumberWithTime = bus_frame,
    .GetPipePropertiesV2 = pipe_properties_v2,
    .GetPipePropertiesV3 = pipe_properties_v3,
    .GetEndpointPropertiesV3 = endpoint_properties_v3,
    .SupportsStreams = supported_streams,
    .CreateStreams = create_streams,
    .GetConfiguredStreams = supported_streams,
    .ReadStreamsPipeTO = read_stream,
    .WriteStreamsPipeTO = write_stream,
    .ReadStreamsPipeAsyncTO = start_stream,
    .WriteStreamsPipeAsyncTO = start_stream,
    .AbortStreamsPipe = create_streams,
    .RegisterForNotification = unsupported_notification,
    .UnregisterNotification = unsupported_token,
    .AcknowledgeNotification = unsupported_token,
    .RegisterDriver = register_driver,
    .SetDeviceIdlePolicy = set_device_idle_policy,
    .SetPipeIdlePolicy = set_pipe_idle_policy,
    .GetInterfaceAsyncNotificationPort = object_notification_port,
};
