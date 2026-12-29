// The nodes of the USB devices in the registry: a device, its interfaces and their serial ports.
#include "IOKit/nodes.h"

#include <IOKit/serial/IOSerialKeys.h>
#include <stdlib.h>
#include <string.h>

// The registry of the host counts its entries up from 1 << 32.
static const uint64_t ENTRY_IDS = 0x5357ULL << 48;

static node *nodes;

node *first_node(void) {
    return nodes;
}

void node_retain(node *node) {
    __atomic_add_fetch(&node->references, 1, __ATOMIC_RELAXED);
}

void node_release(node *node) {
    if (__atomic_sub_fetch(&node->references, 1, __ATOMIC_ACQ_REL) == 0) {
        device_release(node->device);
        free(node);
    }
}

// MARK: - Changes

static node *node_create(usb_device *device, node_kind kind, uint8_t interface) {
    node *created = calloc(1, sizeof(*created));
    created->references = 1;
    created->kind = kind;
    created->device = device;
    created->interface = interface;
    created->configuration = kind == NODE_DEVICE ? 0 : device->info.configuration;
    created->id = ENTRY_IDS | (uint64_t)device->info.device << 16 | (uint64_t)created->configuration << 8;
    device_retain(device);
    return created;
}

static node *wanted_nodes(usb_device *device) {
    if (device->detached) {
        return nullptr;
    }
    node *first = node_create(device, NODE_DEVICE, USB_WHOLE_DEVICE), **link = &first->next;
    const IOUSBConfigurationDescriptor *configuration = find_configuration(device, device->info.configuration);
    const IOUSBDescriptorHeader *descriptor = (const void *)configuration;
    while (descriptor != nullptr && (descriptor = descriptor_next(configuration, descriptor)) != nullptr) {
        const IOUSBInterfaceDescriptor *interface = (const void *)descriptor;
        if (descriptor->bDescriptorType == kUSBInterfaceDesc && descriptor->bLength >= sizeof(*interface) &&
            interface->bAlternateSetting == 0) {
            *link = node_create(device, NODE_INTERFACE, interface->bInterfaceNumber);
            (*link)->id |= 1 + (interface->bInterfaceNumber & 0x3F);
            link = &(*link)->next;
        }
    }
    for (uint8_t index = 0; index < device->info.serial_count; ++index) {
        *link = node_create(device, NODE_SERIAL, device->serials[index].interface);
        (*link)->serial = device->serials[index];
        (*link)->id |= 0x80 | index;
        link = &(*link)->next;
    }
    return first;
}

static node **find_node(node **list, uint64_t id) {
    while (*list != nullptr && (*list)->id != id) {
        list = &(*list)->next;
    }
    return list;
}

void registry_update(usb_device *device) {
    node *wanted = wanted_nodes(device), *removed = nullptr;
    for (node **link = &nodes; *link != nullptr;) {
        node *existing = *link;
        if (existing->device == device && *find_node(&wanted, existing->id) == nullptr) {
            *link = existing->next;
            // In the reverse order, those below others come first.
            existing->next = removed;
            removed = existing;
        } else {
            link = &existing->next;
        }
    }
    while (removed != nullptr) {
        node *existing = removed;
        removed = existing->next;
        node_removed(existing);
        node_release(existing);
    }
    while (wanted != nullptr) {
        node *added = wanted;
        wanted = added->next;
        added->next = nullptr;
        node **end = find_node(&nodes, added->id);
        if (*end != nullptr) {
            node_release(added);
            continue;
        }
        *end = added;
        node_added(added);
    }
}

void nodes_reset(void) {
    nodes = nullptr;
}

// MARK: - Relations

// The parent of a node, which every node but a device has.
static bool is_parent(const node *parent, const node *child) {
    if (parent->device != child->device) {
        return false;
    }
    return child->kind == NODE_INTERFACE
               ? parent->kind == NODE_DEVICE
               : child->kind == NODE_SERIAL && parent->kind == NODE_INTERFACE && parent->interface == child->interface;
}

bool node_in_plane(const node *node, const char *plane) {
    return strcmp(plane, kIOServicePlane) == 0 || (strcmp(plane, kIOUSBPlane) == 0 && node->kind == NODE_DEVICE);
}

node *node_parent(const node *child, const char *plane) {
    for (node *parent = nodes; parent != nullptr; parent = parent->next) {
        if (is_parent(parent, child) && node_in_plane(parent, plane)) {
            return parent;
        }
    }
    return nullptr;
}

void append_node(node_list *list, node *node) {
    list->nodes = realloc(list->nodes, (list->count + 1) * sizeof(*list->nodes));
    list->nodes[list->count++] = node;
    node_retain(node);
}

void append_relatives(node_list *list, const node *of, const char *plane, IOOptionBits options) {
    for (node *item = nodes; item != nullptr; item = item->next) {
        bool related = (options & kIORegistryIterateParents) != 0 ? is_parent(item, of) : is_parent(of, item);
        if (related && node_in_plane(item, plane)) {
            append_node(list, item);
            if ((options & kIORegistryIterateRecursively) != 0) {
                append_relatives(list, item, plane, options);
            }
        }
    }
}

const IOUSBInterfaceDescriptor *node_interface(const node *node) {
    const usb_device *device = node->device;
    const IOUSBConfigurationDescriptor *configuration = find_configuration(device, node->configuration);
    const IOUSBInterfaceDescriptor *interface = nullptr;
    if (node->interface < sizeof(device->alternates)) {
        interface = find_interface(configuration, node->interface, device->alternates[node->interface]);
    }
    return interface != nullptr ? interface : find_interface(configuration, node->interface, 0);
}

// MARK: - Classes and names

static const char *const classes[][4] = {
    [NODE_DEVICE] = {kIOUSBHostDeviceClassName, kIOUSBDeviceClassName, "IOUSBNub"},
    [NODE_INTERFACE] = {kIOUSBHostInterfaceClassName, kIOUSBInterfaceClassName, "IOUSBNub"},
    [NODE_SERIAL] = {kIOSerialBSDServiceValue},
};

static bool is_class(node_kind kind, const char *name) {
    for (size_t index = 0; index < 4 && classes[kind][index] != nullptr; ++index) {
        if (strcmp(classes[kind][index], name) == 0) {
            return true;
        }
    }
    return false;
}

const char *node_class(const node *node) {
    return classes[node->kind][0];
}

bool node_conforms(const node *node, const char *name) {
    return is_class(node->kind, name) || strcmp(name, kIOServiceClass) == 0 || strcmp(name, "IORegistryEntry") == 0 ||
           strcmp(name, "OSObject") == 0;
}

void node_name(const node *node, io_name_t name) {
    const usb_device *device = node->device;
    uint8_t index = 0;
    if (node->kind == NODE_DEVICE) {
        index = ((const IOUSBDeviceDescriptor *)device->info.descriptor)->iProduct;
    } else if (node->kind == NODE_INTERFACE) {
        index = node_interface(node)->iInterface;
    }
    CFStringRef string = device_copy_string(device, index);
    if (string == nullptr || !CFStringGetCString(string, name, sizeof(io_name_t), kCFStringEncodingUTF8)) {
        strlcpy(name, node_class(node), sizeof(io_name_t));
    }
    if (string != nullptr) {
        CFRelease(string);
    }
}

bool node_location(const node *node, io_name_t location) {
    if (node->kind == NODE_SERIAL) {
        return false;
    }
    snprintf(location, sizeof(io_name_t), "%x",
             node->kind == NODE_DEVICE ? node->device->info.location : node->interface);
    return true;
}

static void append_path(const node *item, const char *plane, char *path, size_t size) {
    const node *parent = node_parent(item, plane);
    if (parent != nullptr) {
        append_path(parent, plane, path, size);
    }
    io_name_t name, location;
    node_name(item, name);
    strlcat(path, "/", size);
    strlcat(path, name, size);
    if (node_location(item, location)) {
        strlcat(path, "@", size);
        strlcat(path, location, size);
    }
}

bool node_path(const node *node, const char *plane, char *path, size_t size) {
    if (!node_in_plane(node, plane)) {
        return false;
    }
    strlcpy(path, plane, size);
    strlcat(path, ":", size);
    append_path(node, plane, path, size);
    return true;
}

// MARK: - Properties

static void set_number(CFMutableDictionaryRef properties, CFStringRef key, int64_t value) {
    CFNumberRef number = CFNumberCreate(nullptr, kCFNumberSInt64Type, &value);
    CFDictionarySetValue(properties, key, number);
    CFRelease(number);
}

static void set_string(CFMutableDictionaryRef properties, CFStringRef key, CFStringRef value) {
    if (value != nullptr) {
        CFDictionarySetValue(properties, key, value);
    }
}

static void set_text(CFMutableDictionaryRef properties, CFStringRef key, const char *format, const char *first,
                     const char *second) {
    CFStringRef template = CFStringCreateWithCString(nullptr, format, kCFStringEncodingUTF8);
    CFStringRef value = CFStringCreateWithFormat(nullptr, nullptr, template, first, second);
    CFDictionarySetValue(properties, key, value);
    CFRelease(value);
    CFRelease(template);
}

static void set_usb_properties(CFMutableDictionaryRef properties, const usb_device *device) {
    // The values of IOUSBHostConnectionSpeed for those of kUSBDeviceSpeed*.
    static const uint8_t speeds[] = {2, 1, 3, 4, 5, 6};
    const IOUSBDeviceDescriptor *descriptor = (const void *)device->info.descriptor;
    set_number(properties, CFSTR(kUSBVendorID), descriptor->idVendor);
    set_number(properties, CFSTR(kUSBProductID), descriptor->idProduct);
    set_number(properties, CFSTR(kUSBDeviceReleaseNumber), descriptor->bcdDevice);
    set_number(properties, CFSTR(kUSBDevicePropertyLocationID), device->info.location);
    if (device->info.speed < sizeof(speeds)) {
        set_number(properties, CFSTR(kUSBHostMatchingPropertySpeed), speeds[device->info.speed]);
    }

    const struct {
        uint8_t index;
        CFStringRef keys[2];
    } strings[] = {
        {descriptor->iManufacturer, {CFSTR("USB Vendor Name"), CFSTR(kUSBHostDevicePropertyVendorString)}},
        {descriptor->iProduct, {CFSTR("USB Product Name"), CFSTR(kUSBHostDevicePropertyProductString)}},
        {descriptor->iSerialNumber, {CFSTR("USB Serial Number"), CFSTR(kUSBHostDevicePropertySerialNumberString)}},
    };

    for (size_t index = 0; index < sizeof(strings) / sizeof(*strings); ++index) {
        CFStringRef string = device_copy_string(device, strings[index].index);
        set_string(properties, strings[index].keys[0], string);
        set_string(properties, strings[index].keys[1], string);
        if (string != nullptr) {
            CFRelease(string);
        }
    }
}

static void set_device_properties(CFMutableDictionaryRef properties, const usb_device *device) {
    const IOUSBDeviceDescriptor *descriptor = (const void *)device->info.descriptor;
    set_number(properties, CFSTR("bcdUSB"), descriptor->bcdUSB);
    set_number(properties, CFSTR(kUSBDeviceClass), descriptor->bDeviceClass);
    set_number(properties, CFSTR(kUSBDeviceSubClass), descriptor->bDeviceSubClass);
    set_number(properties, CFSTR(kUSBDeviceProtocol), descriptor->bDeviceProtocol);
    set_number(properties, CFSTR(kUSBDeviceMaxPacketSize), descriptor->bMaxPacketSize0);
    set_number(properties, CFSTR(kUSBManufacturerStringIndex), descriptor->iManufacturer);
    set_number(properties, CFSTR(kUSBProductStringIndex), descriptor->iProduct);
    set_number(properties, CFSTR(kUSBSerialNumberStringIndex), descriptor->iSerialNumber);
    set_number(properties, CFSTR(kUSBDeviceNumConfigs), descriptor->bNumConfigurations);
    set_number(properties, CFSTR(kUSBHostDevicePropertyCurrentConfiguration), device->info.configuration);
    set_number(properties, CFSTR("sessionID"), (int64_t)device->info.session);
    set_number(properties, CFSTR(kUSBDevicePropertyAddress), device->info.address);
    set_number(properties, CFSTR(kUSBHostDevicePropertyAddress), device->info.address);
    set_number(properties, CFSTR(kUSBDevicePropertySpeed), device->info.speed);
    // Each digit of the location is the port of a hub, and the last one that of the device.
    uint32_t port = device->info.location & 0xFFFFFF;
    while (port != 0 && (port & 0xF) == 0) {
        port >>= 4;
    }
    set_number(properties, CFSTR("PortNum"), port & 0xF);
}

static void set_interface_properties(CFMutableDictionaryRef properties, const node *node) {
    const IOUSBInterfaceDescriptor *interface = node_interface(node);
    set_number(properties, CFSTR(kUSBConfigurationValue), node->configuration);
    set_number(properties, CFSTR(kUSBInterfaceNumber), interface->bInterfaceNumber);
    set_number(properties, CFSTR(kUSBAlternateSetting), interface->bAlternateSetting);
    set_number(properties, CFSTR(kUSBNumEndpoints), interface->bNumEndpoints);
    set_number(properties, CFSTR(kUSBInterfaceClass), interface->bInterfaceClass);
    set_number(properties, CFSTR(kUSBInterfaceSubClass), interface->bInterfaceSubClass);
    set_number(properties, CFSTR(kUSBInterfaceProtocol), interface->bInterfaceProtocol);
    set_number(properties, CFSTR(kUSBInterfaceStringIndex), interface->iInterface);
    CFStringRef name = device_copy_string(node->device, interface->iInterface);
    if (name != nullptr) {
        CFDictionarySetValue(properties, CFSTR("USB Interface Name"), name);
        CFDictionarySetValue(properties, CFSTR(kUSBHostInterfacePropertyString), name);
        CFRelease(name);
    }
}

static void set_serial_properties(CFMutableDictionaryRef properties, const usb_serial_info *serial) {
    set_text(properties, CFSTR(kIOTTYBaseNameKey), "%s", serial->base, nullptr);
    set_text(properties, CFSTR(kIOTTYSuffixKey), "%s", serial->suffix, nullptr);
    set_text(properties, CFSTR(kIOTTYDeviceKey), "%s%s", serial->base, serial->suffix);
    set_text(properties, CFSTR(kIOCalloutDeviceKey), "/dev/cu.%s%s", serial->base, serial->suffix);
    set_text(properties, CFSTR(kIODialinDeviceKey), "/dev/tty.%s%s", serial->base, serial->suffix);
    CFDictionarySetValue(properties, CFSTR(kIOSerialBSDTypeKey), CFSTR(kIOSerialBSDAllTypes));
}

CFMutableDictionaryRef node_copy_properties(const node *node, CFAllocatorRef allocator) {
    CFMutableDictionaryRef properties =
        CFDictionaryCreateMutable(allocator, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    switch (node->kind) {
    case NODE_DEVICE:
        set_usb_properties(properties, node->device);
        set_device_properties(properties, node->device);
        break;
    case NODE_INTERFACE:
        set_usb_properties(properties, node->device);
        set_interface_properties(properties, node);
        break;
    case NODE_SERIAL:
        set_serial_properties(properties, &node->serial);
        break;
    }
    return properties;
}

CFTypeRef node_copy_property(const node *node, CFStringRef key, CFAllocatorRef allocator) {
    CFMutableDictionaryRef properties = node_copy_properties(node, allocator);
    CFTypeRef value = CFDictionaryGetValue(properties, key);
    if (value != nullptr) {
        CFRetain(value);
    }
    CFRelease(properties);
    return value;
}

// MARK: - Matching

static bool value_text(CFDictionaryRef matching, CFStringRef key, io_name_t text) {
    CFTypeRef value = CFDictionaryGetValue(matching, key);
    return value != nullptr && CFGetTypeID(value) == CFStringGetTypeID() &&
           CFStringGetCString(value, text, sizeof(io_name_t), kCFStringEncodingUTF8);
}

static bool value_entry(CFDictionaryRef matching, uint64_t *id) {
    CFTypeRef value = CFDictionaryGetValue(matching, CFSTR(kIORegistryEntryIDKey));
    return value != nullptr && CFGetTypeID(value) == CFNumberGetTypeID() &&
           CFNumberGetValue(value, kCFNumberSInt64Type, id);
}

bool class_concerns_nodes(const char *name) {
    return is_class(NODE_DEVICE, name) || is_class(NODE_INTERFACE, name) || is_class(NODE_SERIAL, name);
}

bool matching_concerns_nodes(CFDictionaryRef matching) {
    io_name_t name;
    uint64_t id;
    if (value_text(matching, CFSTR(kIOProviderClassKey), name) && class_concerns_nodes(name)) {
        return true;
    }
    return value_entry(matching, &id) && id >> 48 == ENTRY_IDS >> 48;
}

typedef struct {
    CFDictionaryRef properties;
    // Whether properties that the node lacks do not match.
    bool strict;
    bool matches;
} comparison;

static void compare_property(const void *key, const void *wanted, void *context) {
    comparison *comparison = context;
    static const CFStringRef others[] = {CFSTR(kIOProviderClassKey), CFSTR(kIOPropertyMatchKey),
                                         CFSTR(kIORegistryEntryIDKey), CFSTR(kIONameMatchKey)};
    for (size_t index = 0; !comparison->strict && index < sizeof(others) / sizeof(*others); ++index) {
        if (CFEqual(key, others[index])) {
            return;
        }
    }
    CFTypeRef value = CFDictionaryGetValue(comparison->properties, key);
    if (value != nullptr ? !CFEqual(value, wanted) : comparison->strict) {
        comparison->matches = false;
    }
}

static bool matches_properties(CFDictionaryRef properties, CFTypeRef wanted, bool strict) {
    if (CFGetTypeID(wanted) == CFArrayGetTypeID()) {
        for (CFIndex index = 0; index < CFArrayGetCount(wanted); ++index) {
            if (matches_properties(properties, CFArrayGetValueAtIndex(wanted, index), strict)) {
                return true;
            }
        }
        return false;
    }
    if (CFGetTypeID(wanted) != CFDictionaryGetTypeID()) {
        return false;
    }
    comparison comparison = {properties, strict, true};
    CFDictionaryApplyFunction(wanted, compare_property, &comparison);
    return comparison.matches;
}

bool node_matches(const node *node, CFDictionaryRef matching) {
    io_name_t name, own_name;
    uint64_t id;
    if (value_text(matching, CFSTR(kIOProviderClassKey), name) && !node_conforms(node, name)) {
        return false;
    }
    if (value_entry(matching, &id) && id != node->id) {
        return false;
    }
    if (value_text(matching, CFSTR(kIONameMatchKey), name)) {
        node_name(node, own_name);
        if (strcmp(name, own_name) != 0) {
            return false;
        }
    }
    CFDictionaryRef properties = node_copy_properties(node, nullptr);
    CFTypeRef wanted = CFDictionaryGetValue(matching, CFSTR(kIOPropertyMatchKey));
    bool matches = matches_properties(properties, matching, false) &&
                   (wanted == nullptr || matches_properties(properties, wanted, true));
    CFRelease(properties);
    return matches;
}
