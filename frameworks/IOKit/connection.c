// The connection to the USB devices of the container, which starts with the first question about them.
#include "IOKit/iokit.h"

#include <Block.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/uio.h>
#include <unistd.h>

typedef struct pending {
    struct pending *next;
    uint64_t id;
    reply_handler handler;
} pending;

pthread_mutex_t registry_lock = PTHREAD_MUTEX_INITIALIZER;

// Guards the descriptor and the order of what is written to it.
static pthread_mutex_t write_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int connection = -1;

static bool running;
static bool ready;
static uint64_t next_id;
static pending *requests;
static usb_device *devices;

// MARK: - Devices

void device_retain(usb_device *device) {
    __atomic_add_fetch(&device->references, 1, __ATOMIC_RELAXED);
}

void device_release(usb_device *device) {
    if (__atomic_sub_fetch(&device->references, 1, __ATOMIC_ACQ_REL) == 0) {
        free(device->configurations);
        free(device->strings);
        free(device->serials);
        free(device);
    }
}

const IOUSBConfigurationDescriptor *device_configuration(const usb_device *device, unsigned index) {
    const uint8_t *position = device->configurations, *end = position + device->info.configurations_size;
    while ((size_t)(end - position) >= sizeof(IOUSBConfigurationDescriptor)) {
        const IOUSBConfigurationDescriptor *configuration = (const void *)position;
        if (configuration->wTotalLength < sizeof(*configuration) || configuration->wTotalLength > end - position) {
            break;
        }
        if (index-- == 0) {
            return configuration;
        }
        position += configuration->wTotalLength;
    }
    return nullptr;
}

const IOUSBConfigurationDescriptor *find_configuration(const usb_device *device, uint8_t value) {
    const IOUSBConfigurationDescriptor *configuration;
    for (unsigned index = 0; (configuration = device_configuration(device, index)) != nullptr; ++index) {
        if (configuration->bConfigurationValue == value) {
            return configuration;
        }
    }
    return nullptr;
}

const IOUSBDescriptorHeader *descriptor_next(const IOUSBConfigurationDescriptor *configuration,
                                             const void *descriptor) {
    const uint8_t *end = (const uint8_t *)configuration + configuration->wTotalLength;
    const uint8_t *next = (const uint8_t *)descriptor + ((const IOUSBDescriptorHeader *)descriptor)->bLength;
    if (next == descriptor || end - next < (ptrdiff_t)sizeof(IOUSBDescriptorHeader) || end - next < next[0]) {
        return nullptr;
    }
    return (const IOUSBDescriptorHeader *)next;
}

const IOUSBInterfaceDescriptor *find_interface(const IOUSBConfigurationDescriptor *configuration, uint8_t number,
                                               uint8_t alternate) {
    const IOUSBDescriptorHeader *descriptor = (const void *)configuration;
    while (descriptor != nullptr && (descriptor = descriptor_next(configuration, descriptor)) != nullptr) {
        const IOUSBInterfaceDescriptor *interface = (const void *)descriptor;
        if (descriptor->bDescriptorType == kUSBInterfaceDesc && descriptor->bLength >= sizeof(*interface) &&
            interface->bInterfaceNumber == number && interface->bAlternateSetting == alternate) {
            return interface;
        }
    }
    return nullptr;
}

CFStringRef device_copy_string(const usb_device *device, uint8_t index) {
    const char *position = (const char *)device->strings, *end = position + device->info.strings_size;
    while (index != 0 && position < end) {
        const char *text = position + 1;
        if ((uint8_t)position[0] == index) {
            return CFStringCreateWithCString(nullptr, text, kCFStringEncodingUTF8);
        }
        position = text + strlen(text) + 1;
    }
    return nullptr;
}

static usb_device **find_device(uint32_t id) {
    usb_device **link = &devices;
    while (*link != nullptr && (*link)->info.device != id) {
        link = &(*link)->next;
    }
    return link;
}

static void *copy_bytes(const void *bytes, size_t size) {
    return memcpy(malloc(size > 0 ? size : 1), bytes, size);
}

static void device_attached(const uint8_t *data) {
    usb_device_info info;
    memcpy(&info, data, sizeof(info));
    const uint8_t *configurations = data + sizeof(info), *strings = configurations + info.configurations_size;
    usb_serial_info *serials = copy_bytes(strings + info.strings_size, info.serial_count * sizeof(usb_serial_info));

    pthread_mutex_lock(&registry_lock);
    usb_device **link = find_device(info.device), *device = *link;
    if (device == nullptr) {
        device = calloc(1, sizeof(*device));
        device->references = 1;
        device->configurations = copy_bytes(configurations, info.configurations_size);
        device->strings = copy_bytes(strings, info.strings_size);
        *link = device;
    } else {
        // Programs keep pointers to the descriptors, which stay the same.
        free(device->serials);
    }
    device->info = info;
    device->serials = serials;
    memset(device->alternates, 0, sizeof(device->alternates));
    registry_update(device);
    pthread_mutex_unlock(&registry_lock);
}

static void device_detached(usb_device **link) {
    usb_device *device = *link;
    if (device == nullptr) {
        return;
    }
    *link = device->next;
    device->detached = true;
    registry_update(device);
    device_release(device);
}

// MARK: - Messages

static bool read_bytes(int fd, void *data, size_t size) {
    uint8_t *bytes = data;
    while (size > 0) {
        ssize_t count = read(fd, bytes, size);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count <= 0) {
            return false;
        }
        bytes += count;
        size -= (size_t)count;
    }
    return true;
}

static void write_parts(struct iovec *parts, int count) {
    pthread_mutex_lock(&write_lock);
    // The reader notices when the connection ends, and answers for it.
    while (count > 0 && connection >= 0) {
        if (parts->iov_len == 0) {
            ++parts;
            --count;
            continue;
        }
        ssize_t written = write(connection, parts->iov_base, parts->iov_len);
        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written <= 0) {
            break;
        }
        parts->iov_base = (uint8_t *)parts->iov_base + written;
        parts->iov_len -= (size_t)written;
    }
    pthread_mutex_unlock(&write_lock);
}

static void reply_received(uint64_t id, const uint8_t *data, uint32_t size) {
    pthread_mutex_lock(&registry_lock);
    pending **link = &requests;
    while (*link != nullptr && (*link)->id != id) {
        link = &(*link)->next;
    }
    pending *request = *link;
    if (request != nullptr) {
        *link = request->next;
    }
    pthread_mutex_unlock(&registry_lock);
    if (request != nullptr) {
        request->handler(data, size);
        Block_release(request->handler);
        free(request);
    }
}

static void *read_messages(void *context) {
    int fd = (int)(intptr_t)context;
    pthread_setname_np("IOKit.usb");
    usb_message message;
    while (read_bytes(fd, &message, sizeof(message))) {
        uint8_t *data = malloc(message.size > 0 ? message.size : 1);
        if (!read_bytes(fd, data, message.size)) {
            free(data);
            break;
        }
        switch (message.kind) {
        case USB_ATTACHED:
            device_attached(data);
            break;
        case USB_DETACHED:
            pthread_mutex_lock(&registry_lock);
            device_detached(find_device((uint32_t)message.id));
            pthread_mutex_unlock(&registry_lock);
            break;
        case USB_WATCH:
            pthread_mutex_lock(&registry_lock);
            ready = true;
            pthread_cond_broadcast(&changed);
            pthread_mutex_unlock(&registry_lock);
            break;
        default:
            reply_received(message.id, data, message.size);
        }
        free(data);
    }

    pthread_mutex_lock(&write_lock);
    close(fd);
    connection = -1;
    pthread_mutex_unlock(&write_lock);
    pthread_mutex_lock(&registry_lock);
    running = false;
    pending *lost = requests;
    requests = nullptr;
    while (devices != nullptr) {
        device_detached(&devices);
    }
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&registry_lock);
    while (lost != nullptr) {
        pending *request = lost;
        lost = request->next;
        request->handler(nullptr, 0);
        Block_release(request->handler);
        free(request);
    }
    return nullptr;
}

// The child has neither the reader nor the ports of the parent, and must not use its connection.
static void reset_child(void) {
    if (connection >= 0) {
        close(connection);
    }
    registry_lock = (pthread_mutex_t)PTHREAD_MUTEX_INITIALIZER;
    write_lock = (pthread_mutex_t)PTHREAD_MUTEX_INITIALIZER;
    changed = (pthread_cond_t)PTHREAD_COND_INITIALIZER;
    connection = -1;
    running = ready = false;
    requests = nullptr;
    devices = nullptr;
    registry_reset();
}

static void handle_fork(void) {
    pthread_atfork(nullptr, nullptr, reset_child);
}

void connection_start(void) {
    if (!running) {
        int fd = swipterm_usb_connect != nullptr ? swipterm_usb_connect() : -1;
        if (fd < 0) {
            return;
        }
        static pthread_once_t once = PTHREAD_ONCE_INIT;
        pthread_once(&once, handle_fork);

        sigset_t all, previous;
        sigfillset(&all);
        pthread_sigmask(SIG_SETMASK, &all, &previous);
        pthread_t reader;
        int error = pthread_create(&reader, nullptr, read_messages, (void *)(intptr_t)fd);
        pthread_sigmask(SIG_SETMASK, &previous, nullptr);
        if (error != 0) {
            close(fd);
            return;
        }
        pthread_detach(reader);
        running = true;
        ready = false;
        pthread_mutex_lock(&write_lock);
        connection = fd;
        pthread_mutex_unlock(&write_lock);
        usb_message message = {.kind = USB_WATCH};
        write_parts(&(struct iovec){&message, sizeof(message)}, 1);
    }
    while (running && !ready) {
        pthread_cond_wait(&changed, &registry_lock);
    }
}

void connection_send(usb_message_kind kind, const void *request, size_t size, const void *data, size_t data_size,
                     reply_handler handler) {
    pthread_mutex_lock(&registry_lock);
    if (!running) {
        pthread_mutex_unlock(&registry_lock);
        handler(nullptr, 0);
        return;
    }
    pending *entry = malloc(sizeof(*entry));
    *entry = (pending){requests, ++next_id, Block_copy(handler)};
    requests = entry;
    usb_message message = {kind, (uint32_t)(size + data_size), entry->id};
    pthread_mutex_unlock(&registry_lock);
    write_parts((struct iovec[]){{&message, sizeof(message)}, {(void *)request, size}, {(void *)data, data_size}}, 3);
}

IOReturn connection_request(usb_message_kind kind, const void *request, size_t size) {
    __block IOReturn status = kIOReturnNoDevice;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    connection_send(kind, request, size, nullptr, 0, ^(const uint8_t *reply, uint32_t reply_size) {
        if (reply != nullptr && reply_size == sizeof(status)) {
            memcpy(&status, reply, sizeof(status));
        }
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
    return status;
}

// MARK: - Transfers

static void transfer_completed(const uint8_t *reply, bool receives, uint8_t *buffer, uint32_t length,
                               const uint32_t *lengths, transfer_handler handler) {
    if (reply == nullptr) {
        handler(kIOReturnNoDevice, 0, nullptr, 0);
        return;
    }
    usb_completion completion;
    memcpy(&completion, reply, sizeof(completion));
    const uint8_t *data = reply + sizeof(completion);
    // The packets come after data of any length.
    size_t packets_size = completion.packet_count * sizeof(usb_packet);
    usb_packet *packets = copy_bytes(data + (receives ? completion.length : 0), packets_size);
    if (receives && completion.packet_count == 0) {
        memcpy(buffer, data, completion.length < length ? completion.length : length);
    } else if (receives) {
        for (uint32_t index = 0; index < completion.packet_count; ++index) {
            uint32_t received = packets[index].length;
            memcpy(buffer, data, received < lengths[index] ? received : lengths[index]);
            data += received;
            buffer += lengths[index];
        }
    }
    handler(completion.status, completion.length, packets, completion.packet_count);
    free(packets);
}

void transfer_start(const transfer *request, transfer_handler handler) {
    bool receives = ((request->endpoint != 0 ? request->endpoint : request->setup[0]) & 0x80) != 0;
    uint8_t *buffer = request->buffer;
    uint32_t length = request->length;
    size_t lengths_size = request->packet_count * sizeof(uint32_t), size = sizeof(usb_submit) + lengths_size;
    usb_submit *submit = calloc(1, size);
    submit->device = request->device;
    submit->endpoint = request->endpoint;
    memcpy(submit->setup, request->setup, sizeof(submit->setup));
    submit->length = length;
    submit->timeout = request->timeout;
    submit->packet_count = request->packet_count;
    if (lengths_size > 0) {
        memcpy(submit + 1, request->packets, lengths_size);
    }
    connection_send(USB_SUBMIT, submit, size, buffer, receives ? 0 : length, ^(const uint8_t *reply, uint32_t) {
        transfer_completed(reply, receives, buffer, length, (const uint32_t *)(submit + 1), handler);
        free(submit);
    });
}

IOReturn transfer_run(const transfer *request, uint32_t *length) {
    __block IOReturn status;
    __block uint32_t done_length;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    transfer_start(request, ^(IOReturn result, uint32_t transferred, const usb_packet *, uint32_t) {
        status = result;
        done_length = transferred;
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
    *length = done_length;
    return status;
}
