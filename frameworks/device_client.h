#pragma once

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <xpc/xpc.h>

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include "swipterm.h"

enum { DEVICE_FRAME_LIMIT = 16u << 20 };

static inline int device_open(void) {
    if (swipterm_device_connect == nullptr) {
        errno = ENOSYS;
        return -1;
    }
    int fd = swipterm_device_connect();
    if (fd >= 0) {
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    }
    return fd;
}

static inline bool device_send_json(int fd, NSDictionary *message) {
    NSData *payload = [NSJSONSerialization dataWithJSONObject:message options:0 error:nil];
    if (!payload || payload.length == 0 || payload.length > DEVICE_FRAME_LIMIT) {
        return false;
    }
    uint32_t length = htonl((uint32_t)payload.length);
    struct iovec iov[2] = {
        {.iov_base = &length, .iov_len = sizeof(length)},
        {.iov_base = (void *)payload.bytes, .iov_len = payload.length},
    };
    int count = 2;
    struct iovec *cursor = iov;
    while (count > 0) {
        ssize_t n = writev(fd, cursor, count);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        size_t sent = (size_t)n;
        while (count > 0 && sent >= cursor->iov_len) {
            sent -= cursor->iov_len;
            cursor++;
            count--;
        }
        if (count > 0 && sent > 0) {
            cursor->iov_base = (uint8_t *)cursor->iov_base + sent;
            cursor->iov_len -= sent;
        }
    }
    return true;
}

static inline bool device_read_exact(int fd, uint8_t *buffer, size_t length, int *received_fd) {
    size_t offset = 0;
    while (offset < length) {
        if (received_fd && *received_fd < 0) {
            struct iovec iov = {.iov_base = buffer + offset, .iov_len = length - offset};
            union {
                char bytes[CMSG_SPACE(sizeof(int))];
                struct cmsghdr align;
            } control;
            memset(&control, 0, sizeof(control));
            struct msghdr msg = {
                .msg_iov = &iov,
                .msg_iovlen = 1,
                .msg_control = control.bytes,
                .msg_controllen = sizeof(control.bytes),
            };
            ssize_t n = recvmsg(fd, &msg, 0);
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return false;
            }
            if (n == 0) {
                return false;
            }
            for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg); cmsg; cmsg = CMSG_NXTHDR(&msg, cmsg)) {
                if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
                    size_t fd_count = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                    for (size_t i = 0; i < fd_count; i++) {
                        int adopted = -1;
                        memcpy(&adopted, CMSG_DATA(cmsg) + i * sizeof(int), sizeof(int));
                        if (adopted < 0) {
                            continue;
                        }
                        if (*received_fd < 0) {
                            // XNU requires a syscall touching an SCM_RIGHTS socket to adopt it into the receiving PID.
                            struct pollfd pfd = {.fd = adopted, .events = POLLIN};
                            (void)poll(&pfd, 1, 0);
                            *received_fd = adopted;
                        } else {
                            close(adopted);
                        }
                    }
                }
            }
            offset += (size_t)n;
        } else {
            ssize_t n = read(fd, buffer + offset, length - offset);
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return false;
            }
            if (n == 0) {
                return false;
            }
            offset += (size_t)n;
        }
    }
    return true;
}

static inline NSDictionary *device_recv_json(int fd, int *received_fd) {
    if (received_fd) {
        *received_fd = -1;
    }
    uint32_t raw_length = 0;
    if (!device_read_exact(fd, (uint8_t *)&raw_length, sizeof(raw_length), received_fd)) {
        if (received_fd && *received_fd >= 0) {
            close(*received_fd);
            *received_fd = -1;
        }
        return nil;
    }
    uint32_t length = ntohl(raw_length);
    if (length == 0 || length > DEVICE_FRAME_LIMIT) {
        if (received_fd && *received_fd >= 0) {
            close(*received_fd);
            *received_fd = -1;
        }
        return nil;
    }
    NSMutableData *body = [NSMutableData dataWithLength:length];
    if (!device_read_exact(fd, (uint8_t *)body.mutableBytes, length, received_fd)) {
        if (received_fd && *received_fd >= 0) {
            close(*received_fd);
            *received_fd = -1;
        }
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (received_fd && *received_fd >= 0) {
            close(*received_fd);
            *received_fd = -1;
        }
        return nil;
    }
    return parsed;
}

static inline NSDictionary *device_rpc_on_fd(int fd, NSDictionary *request, int *received_fd) {
    if (received_fd) {
        *received_fd = -1;
    }
    if (fd < 0) {
        return nil;
    }
    NSDictionary *reply = device_send_json(fd, request) ? device_recv_json(fd, received_fd) : nil;
    if (received_fd && *received_fd >= 0 && ![reply[@"ok"] boolValue]) {
        close(*received_fd);
        *received_fd = -1;
    }
    return reply;
}

static inline NSDictionary *device_rpc(NSDictionary *request, int *received_fd) {
    if (received_fd) {
        *received_fd = -1;
    }
    int fd = device_open();
    if (fd < 0) {
        return nil;
    }
    NSDictionary *reply = device_rpc_on_fd(fd, request, received_fd);
    close(fd);
    return reply;
}

static inline xpc_object_t device_plist_to_xpc(id object) XPC_RETURNS_RETAINED;
static inline xpc_object_t device_plist_to_xpc(id object) {
    if (!object || object == NSNull.null) {
        return nil;
    }
    if (CFGetTypeID((__bridge CFTypeRef)object) == CFBooleanGetTypeID()) {
        return xpc_bool_create([(NSNumber *)object boolValue]);
    }
    if ([object isKindOfClass:NSNumber.class]) {
        NSNumber *number = object;
        if (CFNumberIsFloatType((__bridge CFNumberRef)number)) {
            return xpc_double_create(number.doubleValue);
        }
        // CoreDevice reads integer RSD properties exclusively via xpc_uint64_get_value.
        if ([number compare:@0] == NSOrderedAscending) {
            return xpc_int64_create(number.longLongValue);
        }
        return xpc_uint64_create(number.unsignedLongLongValue);
    }
    if ([object isKindOfClass:NSString.class]) {
        return xpc_string_create([(NSString *)object UTF8String]);
    }
    if ([object isKindOfClass:NSData.class]) {
        NSData *data = object;
        return xpc_data_create(data.bytes, data.length);
    }
    if ([object isKindOfClass:NSDate.class]) {
        NSTimeInterval seconds = [(NSDate *)object timeIntervalSince1970];
        return xpc_date_create((int64_t)(seconds * (double)NSEC_PER_SEC));
    }
    if ([object isKindOfClass:NSArray.class]) {
        xpc_object_t array = xpc_array_create(NULL, 0);
        for (id item in (NSArray *)object) {
            xpc_object_t value = device_plist_to_xpc(item);
            if (value) {
                xpc_array_append_value(array, value);
            }
        }
        return array;
    }
    if ([object isKindOfClass:NSDictionary.class]) {
        xpc_object_t dict = xpc_dictionary_create(NULL, NULL, 0);
        for (id key in (NSDictionary *)object) {
            if (![key isKindOfClass:NSString.class]) {
                continue;
            }
            xpc_object_t value = device_plist_to_xpc(((NSDictionary *)object)[key]);
            if (value) {
                xpc_dictionary_set_value(dict, [(NSString *)key UTF8String], value);
            }
        }
        return dict;
    }
    return nil;
}

static inline xpc_object_t device_bplist_b64_to_xpc(NSString *base64) XPC_RETURNS_RETAINED;
static inline xpc_object_t device_bplist_b64_to_xpc(NSString *base64) {
    if (![base64 isKindOfClass:NSString.class] || base64.length == 0) {
        return nil;
    }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (!data) {
        return nil;
    }
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil];
    return [plist isKindOfClass:NSDictionary.class] ? device_plist_to_xpc(plist) : nil;
}

static inline bool device_parse_uuid(NSString *string, uuid_t out) {
    if (![string isKindOfClass:NSString.class] || string.length == 0) {
        uuid_clear(out);
        return false;
    }
    if (uuid_parse(string.UTF8String, out) == 0) {
        return true;
    }
    uuid_clear(out);
    return false;
}

static inline NSString *device_string_or_nil(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    return [value isKindOfClass:NSString.class] && [(NSString *)value length] > 0 ? value : nil;
}
