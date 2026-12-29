// Notifications to this process in the form that the kernel gives them, because the host's IOKit receives them from the
// port, or passes the port to the program that does.
#include "IOKit/iokit.h"

#include <mach/mach.h>
#include <string.h>

mach_port_t wake_port_retain(mach_port_t port) {
    mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    // The queue holds five messages by default. The kernel does not wait for room in it.
    mach_port_limits_t limits = {.mpl_qlimit = MACH_PORT_QLIMIT_LARGE};
    mach_port_set_attributes(mach_task_self(), port, MACH_PORT_LIMITS_INFO, (mach_port_info_t)&limits,
                             MACH_PORT_LIMITS_INFO_COUNT);
    return port;
}

void wake_port_release(mach_port_t port) {
    mach_port_deallocate(mach_task_self(), port);
}

void wake_send(mach_port_t port, const wake_message *message, bool wait) {
    enum { HEADERS = sizeof(mach_msg_header_t) + sizeof(struct OSNotificationHeader64), CONTENT = 16 };

    alignas(mach_msg_header_t) uint8_t buffer[HEADERS + CONTENT] = {};
    mach_msg_header_t *header = (mach_msg_header_t *)buffer;
    struct OSNotificationHeader64 *notification = (struct OSNotificationHeader64 *)(header + 1);
    bool notifies = message->notifier != MACH_PORT_NULL;
    *header = (mach_msg_header_t){
        .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, notifies ? MACH_MSG_TYPE_COPY_SEND : 0),
        .msgh_size = HEADERS + message->content_size,
        .msgh_remote_port = port,
        .msgh_local_port = message->notifier,
        .msgh_id = kOSNotificationMessageID,
    };
    notification->size = message->content_size;
    notification->type = message->type;
    memcpy(notification->reference, message->reference, sizeof(message->reference));
    if (message->content_size > 0) {
        memcpy(notification->content, message->content, message->content_size);
    }
    mach_msg(header, MACH_SEND_MSG | (wait ? 0 : MACH_SEND_TIMEOUT), header->msgh_size, 0, MACH_PORT_NULL, 0,
             MACH_PORT_NULL);
}
