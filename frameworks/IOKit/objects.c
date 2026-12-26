// What programs hold of the nodes. An IOKit object is a send right, which the host's functions count, compare and send,
// so each object here is a semaphore: a kernel object of its own that answers no request of IOKit but with an error.
#include "IOKit/nodes.h"

#include <mach/mach.h>
#include <stdlib.h>
#include <string.h>

typedef enum : uint8_t {
    OBJECT_NODE,
    OBJECT_ITERATOR,
    // An iterator over what a program waits for.
    OBJECT_NOTIFICATION,
    OBJECT_INTEREST,
    OBJECT_POWER,
} object_kind;

typedef struct object {
    struct object *next;
    mach_port_t port;
    object_kind kind;
    // Of OBJECT_NODE and OBJECT_INTEREST.
    node *node;
    // Of the iterators.
    node_list list;
    size_t position;
    // An iterator of the host that continues this one.
    io_iterator_t rest;
    // Of those that send messages.
    CFDictionaryRef matching;
    mach_port_t wake_port;
    uint32_t type;
    uint64_t reference[kOSAsyncRef64Count];
    // Whether the program has seen that the iterator has no more nodes.
    bool armed;
} object;

static object *objects;

static object *find_object(mach_port_t port) {
    object *found = objects;
    while (found != nullptr && found->port != port) {
        found = found->next;
    }
    return found;
}

static void free_list(node_list *list) {
    for (size_t index = 0; index < list->count; ++index) {
        node_release(list->nodes[index]);
    }
    free(list->nodes);
    *list = (node_list){};
}

// Destroys the objects to which the program has no reference any more. IOKit drops references without IOObjectRelease.
static void collect_objects(void) {
    for (object **link = &objects; *link != nullptr;) {
        object *item = *link;
        mach_port_urefs_t references = 0;
        mach_port_get_refs(mach_task_self(), item->port, MACH_PORT_RIGHT_SEND, &references);
        if (references > 1) {
            link = &item->next;
            continue;
        }
        *link = item->next;
        semaphore_destroy(mach_task_self(), item->port);
        if (item->node != nullptr) {
            node_release(item->node);
        }
        free_list(&item->list);
        if (item->rest != IO_OBJECT_NULL) {
            HOST(IOObjectRelease)(item->rest);
        }
        if (item->matching != nullptr) {
            CFRelease(item->matching);
        }
        if (item->wake_port != MACH_PORT_NULL) {
            wake_port_release(item->wake_port);
        }
        free(item);
    }
}

static mach_port_t add_reference(object *object) {
    mach_port_mod_refs(mach_task_self(), object->port, MACH_PORT_RIGHT_SEND, 1);
    return object->port;
}

// The object has one reference of its own. The caller adds that of the program.
static object *create_object(object_kind kind) {
    collect_objects();
    object *created = calloc(1, sizeof(*created));
    created->kind = kind;
    if (semaphore_create(mach_task_self(), &created->port, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS) {
        abort();
    }
    created->next = objects;
    objects = created;
    return created;
}

static io_object_t node_object(node *node) {
    object *item = objects;
    while (item != nullptr && (item->kind != OBJECT_NODE || item->node != node)) {
        item = item->next;
    }
    if (item == nullptr) {
        item = create_object(OBJECT_NODE);
        item->node = node;
        node_retain(node);
    }
    return add_reference(item);
}

static io_iterator_t list_iterator(node_list list) {
    object *iterator = create_object(OBJECT_ITERATOR);
    iterator->list = list;
    return add_reference(iterator);
}

node *copy_node(io_object_t port) {
    if (objects == nullptr) {
        return nullptr;
    }
    pthread_mutex_lock(&registry_lock);
    const object *object = find_object(port);
    node *node = object != nullptr && object->kind == OBJECT_NODE ? object->node : nullptr;
    if (node != nullptr) {
        node_retain(node);
    }
    pthread_mutex_unlock(&registry_lock);
    return node;
}

bool interface_matches(const IOUSBInterfaceDescriptor *interface, const IOUSBFindInterfaceRequest *request) {
    const UInt16 pairs[][2] = {
        {request->bInterfaceClass, interface->bInterfaceClass},
        {request->bInterfaceSubClass, interface->bInterfaceSubClass},
        {request->bInterfaceProtocol, interface->bInterfaceProtocol},
        {request->bAlternateSetting, interface->bAlternateSetting},
    };
    for (size_t index = 0; index < sizeof(pairs) / sizeof(*pairs); ++index) {
        if (pairs[index][0] != kIOUSBFindInterfaceDontCare && pairs[index][0] != pairs[index][1]) {
            return false;
        }
    }
    return true;
}

io_iterator_t interface_iterator(const usb_device *device, const IOUSBFindInterfaceRequest *request) {
    pthread_mutex_lock(&registry_lock);
    node_list list = {};
    for (node *node = first_node(); node != nullptr; node = node->next) {
        if (node->device == device && node->kind == NODE_INTERFACE &&
            interface_matches(node_interface(node), request)) {
            append_node(&list, node);
        }
    }
    io_iterator_t iterator = list_iterator(list);
    pthread_mutex_unlock(&registry_lock);
    return iterator;
}

io_service_t device_service(const usb_device *device) {
    pthread_mutex_lock(&registry_lock);
    node *node = first_node();
    while (node != nullptr && (node->device != device || node->kind != NODE_DEVICE)) {
        node = node->next;
    }
    io_service_t service = node != nullptr ? node_object(node) : IO_OBJECT_NULL;
    pthread_mutex_unlock(&registry_lock);
    return service;
}

void registry_reset(void) {
    objects = nullptr;
    nodes_reset();
}

// MARK: - Notifications

static void notify(node *node, bool added) {
    collect_objects();
    for (object *item = objects; item != nullptr; item = item->next) {
        bool terminates = item->type == kIOServiceTerminatedNotificationType;
        if (item->kind == OBJECT_INTEREST && item->node == node && !added) {
            const struct IOServiceInterestContent64 content = {.messageType = (natural_t)kIOMessageServiceIsTerminated};
            wake_message message = {
                .type = kIOServiceMessageNotificationType,
                .notifier = item->port,
                .content = &content,
                .content_size = sizeof(content),
            };
            memcpy(message.reference, item->reference, sizeof(message.reference));
            wake_send(item->wake_port, &message, false);
        } else if (item->kind == OBJECT_NOTIFICATION && terminates != added && node_matches(node, item->matching)) {
            append_node(&item->list, node);
            if (item->armed) {
                item->armed = false;
                wake_message message = {.type = item->type, .notifier = item->port};
                memcpy(message.reference, item->reference, sizeof(message.reference));
                wake_send(item->wake_port, &message, false);
            }
        }
    }
}

void node_added(node *node) {
    notify(node, true);
}

void node_removed(node *node) {
    notify(node, false);
}

static kern_return_t add_notification(const io_name_t type, CFDictionaryRef matching, mach_port_t wake_port,
                                      const uint64_t *reference, size_t reference_count, io_iterator_t *iterator) {
    static const struct {
        const char *name;
        uint32_t type;
    } types[] = {
        {kIOPublishNotification, kIOServicePublishNotificationType},
        {kIOFirstPublishNotification, kIOServicePublishNotificationType},
        {kIOMatchedNotification, kIOServiceMatchedNotificationType},
        {kIOFirstMatchNotification, kIOServiceMatchedNotificationType},
        {kIOTerminatedNotification, kIOServiceTerminatedNotificationType},
    };

    size_t index = 0;
    while (index < sizeof(types) / sizeof(*types) && strcmp(types[index].name, type) != 0) {
        ++index;
    }
    if (index == sizeof(types) / sizeof(*types)) {
        CFRelease(matching);
        return kIOReturnUnsupported;
    }
    pthread_mutex_lock(&registry_lock);
    connection_start();
    object *notification = create_object(OBJECT_NOTIFICATION);
    notification->matching = matching;
    notification->wake_port = wake_port_retain(wake_port);
    notification->type = types[index].type;
    memcpy(notification->reference, reference, reference_count * sizeof(*reference));
    for (node *node = first_node(); node != nullptr; node = node->next) {
        if (notification->type != kIOServiceTerminatedNotificationType && node_matches(node, matching)) {
            append_node(&notification->list, node);
        }
    }
    *iterator = add_reference(notification);
    pthread_mutex_unlock(&registry_lock);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOServiceAddNotification(mach_port_t main_port, const io_name_t type, CFDictionaryRef matching,
                                              mach_port_t wake_port, uintptr_t reference, io_iterator_t *iterator) {
    if (matching == nullptr || !matching_concerns_nodes(matching)) {
        return HOST(IOServiceAddNotification)(main_port, type, matching, wake_port, reference, iterator);
    }
    return add_notification(type, matching, wake_port, &(uint64_t){reference}, 1, iterator);
}

EXPORT kern_return_t IOServiceAddMatchingNotification(IONotificationPortRef port, const io_name_t type,
                                                      CFDictionaryRef matching, IOServiceMatchingCallback callback,
                                                      void *context, io_iterator_t *iterator) {
    if (matching == nullptr || !matching_concerns_nodes(matching)) {
        return HOST(IOServiceAddMatchingNotification)(port, type, matching, callback, context, iterator);
    }
    const uint64_t reference[kIOMatchingCalloutCount] = {
        [kIOMatchingCalloutFuncIndex] = (uintptr_t)callback,
        [kIOMatchingCalloutRefconIndex] = (uintptr_t)context,
    };
    return add_notification(type, matching, IONotificationPortGetMachPort(port), reference, kIOMatchingCalloutCount,
                            iterator);
}

EXPORT kern_return_t IOServiceAddInterestNotification(IONotificationPortRef port, io_service_t service,
                                                      const io_name_t type, IOServiceInterestCallback callback,
                                                      void *context, io_object_t *notification) {
    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOServiceAddInterestNotification)(port, service, type, callback, context, notification);
    }
    pthread_mutex_lock(&registry_lock);
    object *interest = create_object(OBJECT_INTEREST);
    interest->node = node;
    interest->wake_port = wake_port_retain(IONotificationPortGetMachPort(port));
    interest->reference[kIOInterestCalloutFuncIndex] = (uintptr_t)callback;
    interest->reference[kIOInterestCalloutRefconIndex] = (uintptr_t)context;
    interest->reference[kIOInterestCalloutServiceIndex] = service;
    *notification = add_reference(interest);
    pthread_mutex_unlock(&registry_lock);
    return KERN_SUCCESS;
}

// MARK: - Power

// iOS does not let apps connect to the root of the power domains. The kernel waits for the answers of all who listen
// for sleep, and answering takes that connection, so programs are registered but hear nothing.
EXPORT io_connect_t IORegisterForSystemPower(void *context, IONotificationPortRef *port,
                                             IOServiceInterestCallback callback, io_object_t *notifier) {
    io_connect_t connection = HOST(IORegisterForSystemPower)(context, port, callback, notifier);
    if (connection != IO_OBJECT_NULL) {
        return connection;
    }
    *port = IONotificationPortCreate(MACH_PORT_NULL);
    if (*port == nullptr) {
        return IO_OBJECT_NULL;
    }
    pthread_mutex_lock(&registry_lock);
    *notifier = add_reference(create_object(OBJECT_POWER));
    connection = add_reference(create_object(OBJECT_POWER));
    pthread_mutex_unlock(&registry_lock);
    return connection;
}

// MARK: - Objects

EXPORT kern_return_t IOObjectRelease(io_object_t port) {
    kern_return_t result = HOST(IOObjectRelease)(port);
    if (objects != nullptr) {
        pthread_mutex_lock(&registry_lock);
        if (find_object(port) != nullptr) {
            collect_objects();
        }
        pthread_mutex_unlock(&registry_lock);
    }
    return result;
}

// Without `options`, as the functions without them, these tell the class that a driver gives itself in a property.
kern_return_t _IOObjectGetClass(io_object_t object, uint64_t options, io_name_t name);
CFStringRef _IOObjectCopyClass(io_object_t object, uint64_t options);
boolean_t _IOObjectConformsTo(io_object_t object, const io_name_t name, uint64_t options);
kern_return_t IOServiceGetBusyStateAndTime(io_service_t service, uint64_t *state, uint32_t *busy_state,
                                           uint64_t *busy_time);

EXPORT kern_return_t _IOObjectGetClass(io_object_t object, uint64_t options, io_name_t name) {
    node *node = copy_node(object);
    if (node == nullptr) {
        return HOST(_IOObjectGetClass)(object, options, name);
    }
    strlcpy(name, node_class(node), sizeof(io_name_t));
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOObjectGetClass(io_object_t object, io_name_t name) {
    return _IOObjectGetClass(object, 0, name);
}

EXPORT CFStringRef _IOObjectCopyClass(io_object_t object, uint64_t options) {
    node *node = copy_node(object);
    if (node == nullptr) {
        return HOST(_IOObjectCopyClass)(object, options);
    }
    CFStringRef name = CFStringCreateWithCString(nullptr, node_class(node), kCFStringEncodingUTF8);
    node_release(node);
    return name;
}

EXPORT CFStringRef IOObjectCopyClass(io_object_t object) {
    return _IOObjectCopyClass(object, 0);
}

EXPORT boolean_t _IOObjectConformsTo(io_object_t object, const io_name_t name, uint64_t options) {
    node *node = copy_node(object);
    if (node == nullptr) {
        return HOST(_IOObjectConformsTo)(object, name, options);
    }
    bool conforms = node_conforms(node, name);
    node_release(node);
    return conforms;
}

EXPORT boolean_t IOObjectConformsTo(io_object_t object, const io_name_t name) {
    return _IOObjectConformsTo(object, name, 0);
}

// MARK: - Iterators

// Calls `body` for an iterator of nodes with the lock held.
static bool with_iterator(io_iterator_t port, void (^body)(object *iterator)) {
    if (objects == nullptr) {
        return false;
    }
    pthread_mutex_lock(&registry_lock);
    object *iterator = find_object(port);
    bool found = iterator != nullptr && (iterator->kind == OBJECT_ITERATOR || iterator->kind == OBJECT_NOTIFICATION);
    if (found) {
        body(iterator);
    }
    pthread_mutex_unlock(&registry_lock);
    return found;
}

// Passes over the USB devices of the host, which the container does not have.
static io_object_t next_of_host(io_iterator_t iterator) {
    io_object_t next;
    io_name_t name;
    while ((next = HOST(IOIteratorNext)(iterator)) != IO_OBJECT_NULL &&
           HOST(_IOObjectGetClass)(next, 0, name) == KERN_SUCCESS && class_concerns_nodes(name)) {
        HOST(IOObjectRelease)(next);
    }
    return next;
}

EXPORT io_object_t IOIteratorNext(io_iterator_t port) {
    __block io_object_t next = IO_OBJECT_NULL;
    __block io_iterator_t rest = port;
    with_iterator(port, ^(object *iterator) {
        rest = iterator->rest;
        if (iterator->position < iterator->list.count) {
            next = node_object(iterator->list.nodes[iterator->position++]);
        } else if (iterator->kind == OBJECT_NOTIFICATION) {
            free_list(&iterator->list);
            iterator->position = 0;
            iterator->armed = true;
        }
    });
    return next != IO_OBJECT_NULL || rest == IO_OBJECT_NULL ? next : next_of_host(rest);
}

EXPORT void IOIteratorReset(io_iterator_t port) {
    __block io_iterator_t rest = port;
    with_iterator(port, ^(object *iterator) {
        rest = iterator->rest;
        iterator->position = 0;
    });
    if (rest != IO_OBJECT_NULL) {
        HOST(IOIteratorReset)(rest);
    }
}

EXPORT boolean_t IOIteratorIsValid(io_iterator_t port) {
    return with_iterator(port, ^(object *){}) || HOST(IOIteratorIsValid)(port);
}

// MARK: - Services

EXPORT kern_return_t IOServiceGetMatchingServices(mach_port_t main_port, CFDictionaryRef matching,
                                                  io_iterator_t *iterator) {
    if (matching == nullptr || !matching_concerns_nodes(matching)) {
        return HOST(IOServiceGetMatchingServices)(main_port, matching, iterator);
    }
    pthread_mutex_lock(&registry_lock);
    connection_start();
    node_list list = {};
    for (node *node = first_node(); node != nullptr; node = node->next) {
        if (node_matches(node, matching)) {
            append_node(&list, node);
        }
    }
    *iterator = list_iterator(list);
    pthread_mutex_unlock(&registry_lock);
    CFRelease(matching);
    return KERN_SUCCESS;
}

EXPORT io_service_t IOServiceGetMatchingService(mach_port_t main_port, CFDictionaryRef matching) {
    if (matching == nullptr || !matching_concerns_nodes(matching)) {
        return HOST(IOServiceGetMatchingService)(main_port, matching);
    }
    io_iterator_t iterator;
    IOServiceGetMatchingServices(main_port, matching, &iterator);
    io_service_t service = IOIteratorNext(iterator);
    IOObjectRelease(iterator);
    return service;
}

EXPORT kern_return_t IOServiceMatchPropertyTable(io_service_t service, CFDictionaryRef matching, boolean_t *matches) {
    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOServiceMatchPropertyTable)(service, matching, matches);
    }
    *matches = node_matches(node, matching);
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOServiceGetBusyState(io_service_t service, uint32_t *state) {
    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOServiceGetBusyState)(service, state);
    }
    node_release(node);
    *state = 0;
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOServiceGetBusyStateAndTime(io_service_t service, uint64_t *state, uint32_t *busy_state,
                                                  uint64_t *busy_time) {
    // Of an IOService: registered, matched, published for the first time and matched for the first time.
    enum : uint64_t { SERVICE_READY = 0x1E };

    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOServiceGetBusyStateAndTime)(service, state, busy_state, busy_time);
    }
    node_release(node);
    *state = SERVICE_READY;
    *busy_state = 0;
    *busy_time = 0;
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOServiceWaitQuiet(io_service_t service, mach_timespec_t *timeout) {
    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOServiceWaitQuiet)(service, timeout);
    }
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOServiceAuthorize(io_service_t service, uint32_t options) {
    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOServiceAuthorize)(service, options);
    }
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IOCreatePlugInInterfaceForService(io_service_t service, CFUUIDRef type, CFUUIDRef interface,
                                                       IOCFPlugInInterface ***plugin, SInt32 *score) {
    node *node = copy_node(service);
    if (node == nullptr) {
        return HOST(IOCreatePlugInInterfaceForService)(service, type, interface, plugin, score);
    }
    *score = 0;
    IOReturn result = plugin_create(node, type, interface, plugin);
    node_release(node);
    return result;
}

// MARK: - Registry entries

EXPORT kern_return_t IORegistryEntryGetName(io_registry_entry_t entry, io_name_t name) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetName)(entry, name);
    }
    node_name(node, name);
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IORegistryEntryGetNameInPlane(io_registry_entry_t entry, const io_name_t plane, io_name_t name) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetNameInPlane)(entry, plane, name);
    }
    node_name(node, name);
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IORegistryEntryGetLocationInPlane(io_registry_entry_t entry, const io_name_t plane,
                                                       io_name_t location) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetLocationInPlane)(entry, plane, location);
    }
    bool located = node_location(node, location);
    node_release(node);
    return located ? KERN_SUCCESS : kIOReturnNotFound;
}

static bool copy_path(node *node, const char *plane, io_string_t path) {
    pthread_mutex_lock(&registry_lock);
    bool found = node_path(node, plane, path, sizeof(io_string_t));
    pthread_mutex_unlock(&registry_lock);
    node_release(node);
    return found;
}

EXPORT kern_return_t IORegistryEntryGetPath(io_registry_entry_t entry, const io_name_t plane, io_string_t path) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetPath)(entry, plane, path);
    }
    return copy_path(node, plane, path) ? KERN_SUCCESS : kIOReturnBadArgument;
}

EXPORT CFStringRef IORegistryEntryCopyPath(io_registry_entry_t entry, const io_name_t plane) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryCopyPath)(entry, plane);
    }
    io_string_t path;
    return copy_path(node, plane, path) ? CFStringCreateWithCString(nullptr, path, kCFStringEncodingUTF8) : nullptr;
}

static io_registry_entry_t entry_from_path(const char *path) {
    io_registry_entry_t entry = IO_OBJECT_NULL;
    pthread_mutex_lock(&registry_lock);
    for (node *node = first_node(); node != nullptr && entry == IO_OBJECT_NULL; node = node->next) {
        static const char *const planes[] = {kIOServicePlane, kIOUSBPlane};
        for (size_t index = 0; index < sizeof(planes) / sizeof(*planes); ++index) {
            io_string_t own_path;
            if (node_path(node, planes[index], own_path, sizeof(own_path)) && strcmp(own_path, path) == 0) {
                entry = node_object(node);
                break;
            }
        }
    }
    pthread_mutex_unlock(&registry_lock);
    return entry;
}

EXPORT io_registry_entry_t IORegistryEntryFromPath(mach_port_t main_port, const io_string_t path) {
    io_registry_entry_t entry = entry_from_path(path);
    return entry != IO_OBJECT_NULL ? entry : HOST(IORegistryEntryFromPath)(main_port, path);
}

EXPORT io_registry_entry_t IORegistryEntryCopyFromPath(mach_port_t main_port, CFStringRef path) {
    io_string_t text;
    io_registry_entry_t entry = IO_OBJECT_NULL;
    if (CFStringGetCString(path, text, sizeof(text), kCFStringEncodingUTF8)) {
        entry = entry_from_path(text);
    }
    return entry != IO_OBJECT_NULL ? entry : HOST(IORegistryEntryCopyFromPath)(main_port, path);
}

EXPORT kern_return_t IORegistryEntryGetRegistryEntryID(io_registry_entry_t entry, uint64_t *id) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetRegistryEntryID)(entry, id);
    }
    *id = node->id;
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT boolean_t IORegistryEntryInPlane(io_registry_entry_t entry, const io_name_t plane) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryInPlane)(entry, plane);
    }
    bool in_plane = node_in_plane(node, plane);
    node_release(node);
    return in_plane;
}

// MARK: - Properties

EXPORT kern_return_t IORegistryEntryCreateCFProperties(io_registry_entry_t entry, CFMutableDictionaryRef *properties,
                                                       CFAllocatorRef allocator, IOOptionBits options) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryCreateCFProperties)(entry, properties, allocator, options);
    }
    *properties = node_copy_properties(node, allocator);
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator,
                                                 IOOptionBits options) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryCreateCFProperty)(entry, key, allocator, options);
    }
    CFTypeRef value = node_copy_property(node, key, allocator);
    node_release(node);
    return value;
}

EXPORT CFTypeRef IORegistryEntrySearchCFProperty(io_registry_entry_t entry, const io_name_t plane, CFStringRef key,
                                                 CFAllocatorRef allocator, IOOptionBits options) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntrySearchCFProperty)(entry, plane, key, allocator, options);
    }
    CFTypeRef value = node_copy_property(node, key, allocator);
    if (value == nullptr && (options & kIORegistryIterateRecursively) != 0) {
        node_list list = {};
        pthread_mutex_lock(&registry_lock);
        append_relatives(&list, node, plane, options);
        pthread_mutex_unlock(&registry_lock);
        for (size_t index = 0; index < list.count && value == nullptr; ++index) {
            value = node_copy_property(list.nodes[index], key, allocator);
        }
        free_list(&list);
    }
    node_release(node);
    return value;
}

EXPORT kern_return_t IORegistryEntryGetProperty(io_registry_entry_t entry, const io_name_t name,
                                                io_struct_inband_t buffer, uint32_t *size) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetProperty)(entry, name, buffer, size);
    }
    CFStringRef key = CFStringCreateWithCString(nullptr, name, kCFStringEncodingUTF8);
    CFTypeRef value = node_copy_property(node, key, nullptr);
    CFRelease(key);
    node_release(node);
    if (value == nullptr) {
        return kIOReturnNotFound;
    }
    bool fits;
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        fits = CFStringGetCString(value, buffer, *size, kCFStringEncodingUTF8);
        *size = fits ? (uint32_t)strlen(buffer) + 1 : *size;
    } else {
        int64_t number;
        CFNumberGetValue(value, kCFNumberSInt64Type, &number);
        fits = *size >= sizeof(number);
        if (fits) {
            memcpy(buffer, &number, sizeof(number));
            *size = sizeof(number);
        }
    }
    CFRelease(value);
    return fits ? KERN_SUCCESS : kIOReturnNoSpace;
}

// MARK: - Relations

static bool is_root(io_registry_entry_t entry) {
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    IOObjectRelease(root);
    return entry == root;
}

// What is below the root: the devices, and in all planes but that of USB also `rest`, an iterator of the host.
static io_iterator_t root_iterator(const char *plane, IOOptionBits options, io_iterator_t rest) {
    pthread_mutex_lock(&registry_lock);
    connection_start();
    node_list list = {};
    for (node *node = first_node(); node != nullptr; node = node->next) {
        if (node_in_plane(node, plane) &&
            (node->kind == NODE_DEVICE || (options & kIORegistryIterateRecursively) != 0)) {
            append_node(&list, node);
        }
    }
    object *iterator = create_object(OBJECT_ITERATOR);
    iterator->list = list;
    iterator->rest = rest;
    io_iterator_t port = add_reference(iterator);
    pthread_mutex_unlock(&registry_lock);
    return port;
}

EXPORT kern_return_t IORegistryCreateIterator(mach_port_t main_port, const io_name_t plane, IOOptionBits options,
                                              io_iterator_t *iterator) {
    io_iterator_t rest = IO_OBJECT_NULL;
    if (strcmp(plane, kIOUSBPlane) != 0) {
        kern_return_t result = HOST(IORegistryCreateIterator)(main_port, plane, options, &rest);
        if (result != KERN_SUCCESS) {
            return result;
        }
    }
    *iterator = root_iterator(plane, options, rest);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IORegistryEntryCreateIterator(io_registry_entry_t entry, const io_name_t plane,
                                                   IOOptionBits options, io_iterator_t *iterator) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return is_root(entry) && (options & kIORegistryIterateParents) == 0
                   ? IORegistryCreateIterator(kIOMainPortDefault, plane, options, iterator)
                   : HOST(IORegistryEntryCreateIterator)(entry, plane, options, iterator);
    }
    node_list list = {};
    pthread_mutex_lock(&registry_lock);
    append_relatives(&list, node, plane, options);
    *iterator = list_iterator(list);
    pthread_mutex_unlock(&registry_lock);
    node_release(node);
    return KERN_SUCCESS;
}

EXPORT kern_return_t IORegistryEntryGetChildIterator(io_registry_entry_t entry, const io_name_t plane,
                                                     io_iterator_t *iterator) {
    return IORegistryEntryCreateIterator(entry, plane, 0, iterator);
}

EXPORT kern_return_t IORegistryEntryGetParentIterator(io_registry_entry_t entry, const io_name_t plane,
                                                      io_iterator_t *iterator) {
    return IORegistryEntryCreateIterator(entry, plane, kIORegistryIterateParents, iterator);
}

static kern_return_t first_relative(node *node, const char *plane, IOOptionBits options, io_registry_entry_t *entry) {
    node_list list = {};
    pthread_mutex_lock(&registry_lock);
    append_relatives(&list, node, plane, options);
    *entry = list.count > 0 ? node_object(list.nodes[0]) : IO_OBJECT_NULL;
    pthread_mutex_unlock(&registry_lock);
    free_list(&list);
    node_release(node);
    return *entry != IO_OBJECT_NULL ? KERN_SUCCESS : kIOReturnNoDevice;
}

EXPORT kern_return_t IORegistryEntryGetChildEntry(io_registry_entry_t entry, const io_name_t plane,
                                                  io_registry_entry_t *child) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetChildEntry)(entry, plane, child);
    }
    return first_relative(node, plane, 0, child);
}

EXPORT kern_return_t IORegistryEntryGetParentEntry(io_registry_entry_t entry, const io_name_t plane,
                                                   io_registry_entry_t *parent) {
    node *node = copy_node(entry);
    if (node == nullptr) {
        return HOST(IORegistryEntryGetParentEntry)(entry, plane, parent);
    }
    return first_relative(node, plane, kIORegistryIterateParents, parent);
}
