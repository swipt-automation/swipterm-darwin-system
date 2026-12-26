// The IOKit of the container shows the USB devices that are attached to the container, and their serial ports, which
// the host's kernel does not know. It adds them to the registry of the host and speaks to the devices for programs.
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/OSMessageNotification.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <dlfcn.h>
#include <pthread.h>

#include "IOKit/usb_protocol.h"
#include "swipterm.h"

// The host's implementation of the function `name`.
#define HOST(name)                                                                                                     \
    ({                                                                                                                 \
        static typeof(&name) function;                                                                                 \
        if (function == nullptr) {                                                                                     \
            function = (typeof(&name))dlsym(                                                                           \
                dlopen("@host/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY), #name);         \
        }                                                                                                              \
        function;                                                                                                      \
    })

#define EXPORT SWIPTERM_EXPORT

// Guards the devices, the nodes and the objects.
extern pthread_mutex_t registry_lock;

// MARK: - Devices

typedef struct usb_device {
    struct usb_device *next;
    uint32_t references;
    bool detached;
    // The current alternate settings of the interfaces, as far as this process set them.
    uint8_t alternates[32];
    usb_device_info info;
    uint8_t *configurations;
    uint8_t *strings;
    usb_serial_info *serials;
} usb_device;

void device_retain(usb_device *device);
void device_release(usb_device *device);

const IOUSBConfigurationDescriptor *device_configuration(const usb_device *device, unsigned index);
const IOUSBConfigurationDescriptor *find_configuration(const usb_device *device, uint8_t value);
CFStringRef device_copy_string(const usb_device *device, uint8_t index);

// The descriptor after `descriptor` in a configuration, or null.
const IOUSBDescriptorHeader *descriptor_next(const IOUSBConfigurationDescriptor *configuration, const void *descriptor);
const IOUSBInterfaceDescriptor *find_interface(const IOUSBConfigurationDescriptor *configuration, uint8_t number,
                                               uint8_t alternate);

// MARK: - Connection

// Connects this process to the USB devices of the container unless it is, with the lock held.
void connection_start(void);

typedef void (^reply_handler)(const uint8_t *reply, uint32_t size);

// Calls `handler`, without the lock, with the reply or with null when none will come.
void connection_send(usb_message_kind kind, const void *request, size_t size, const void *data, size_t data_size,
                     reply_handler handler);
IOReturn connection_request(usb_message_kind kind, const void *request, size_t size);

typedef struct {
    uint32_t device;
    uint8_t endpoint;
    uint8_t setup[8];
    void *buffer;
    uint32_t length;
    uint32_t timeout;
    const uint32_t *packets;
    uint32_t packet_count;
} transfer;

typedef void (^transfer_handler)(IOReturn status, uint32_t length, const usb_packet *packets, uint32_t packet_count);

void transfer_start(const transfer *request, transfer_handler handler);
IOReturn transfer_run(const transfer *request, uint32_t *length);

// MARK: - Registry

typedef enum : uint8_t {
    NODE_DEVICE,
    NODE_INTERFACE,
    NODE_SERIAL,
} node_kind;

typedef struct node {
    struct node *next;
    uint32_t references;
    node_kind kind;
    usb_device *device;
    uint8_t configuration;
    uint8_t interface;
    usb_serial_info serial;
    uint64_t id;
} node;

void node_retain(node *node);
void node_release(node *node);

// The descriptor of the current alternate setting of an interface.
const IOUSBInterfaceDescriptor *node_interface(const node *node);

// Updates the nodes after `device` came, changed or left, with the lock held.
void registry_update(usb_device *device);
// Forgets all nodes and objects, in a child process.
void registry_reset(void);

// The node that `object` is, retained, or null for the objects of the host.
node *copy_node(io_object_t object);
bool interface_matches(const IOUSBInterfaceDescriptor *interface, const IOUSBFindInterfaceRequest *request);
io_iterator_t interface_iterator(const usb_device *device, const IOUSBFindInterfaceRequest *request);
io_service_t device_service(const usb_device *device);

// MARK: - Messages

// A send right to the port, which keeps its name valid.
mach_port_t wake_port_retain(mach_port_t port);
void wake_port_release(mach_port_t port);

typedef struct {
    uint32_t type;
    uint64_t reference[kOSAsyncRef64Count];
    io_object_t notifier;
    const void *content;
    uint32_t content_size;
} wake_message;

// Sends what the notification port of the host's IOKit passes on to the callback that the message names.
void wake_send(mach_port_t port, const wake_message *message, bool wait);

// MARK: - Plug-ins

// The plug-in that gives programs the functions of IOUSBLib for a node, which it retains.
IOReturn plugin_create(node *node, CFUUIDRef type, CFUUIDRef interface, IOCFPlugInInterface ***plugin);
