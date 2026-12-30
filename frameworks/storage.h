#pragma once
#import <Foundation/Foundation.h>
#import <xpc/xpc.h>
#import "swipterm.h"

static inline xpc_connection_t storage_connect(dispatch_queue_t queue, void (^progress)(uint64_t)) {
    xpc_connection_t connection = xpc_connection_create_mach_service("io.swipt.storaged", queue, 0);
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
        if (progress && xpc_get_type(event) == XPC_TYPE_DICTIONARY) {
            progress(xpc_dictionary_get_uint64(event, "progress"));
        }
    });
    xpc_connection_activate(connection);
    return connection;
}

static inline id storage_send(xpc_connection_t connection, dispatch_queue_t queue, NSDictionary *request,
                              NSError **error) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:request
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:error];
    if (!data) {
        return nil;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_data(message, "request", data.bytes, data.length);
    __block id value;
    __block int status = EIO;
    xpc_connection_send_message_with_reply(connection, message, queue, ^(xpc_object_t reply) {
        if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
            status = (int)xpc_dictionary_get_int64(reply, "status");
            size_t size = 0;
            const void *bytes = xpc_dictionary_get_data(reply, "result", &size);
            if (bytes) {
                value = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:bytes length:size]
                                                                  options:0
                                                                   format:NULL
                                                                    error:NULL];
            }
        }
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (status && error) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:status userInfo:nil];
    }
    if ([value isKindOfClass:NSDictionary.class] && [value[@"errorDomain"] isKindOfClass:NSString.class]) {
        if (error) {
            *error = [NSError errorWithDomain:value[@"errorDomain"]
                                         code:[value[@"errorCode"] integerValue]
                                     userInfo:@{NSLocalizedDescriptionKey : value[@"errorDescription"]}];
        }
        return value[@"result"];
    }
    return value;
}

static inline id storage_request(NSDictionary *request, void (^progress)(uint64_t), NSError **error) {
    dispatch_queue_t queue = dispatch_queue_create("io.swipt.storaged", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t connection = storage_connect(queue, progress);
    id result = storage_send(connection, queue, request, error);
    xpc_connection_cancel(connection);
    return result;
}

// The attached image with the BSD name `device` and the mount point `mount`, where given.
static inline NSDictionary *storage_image(NSString *device, NSString *mount, NSError **error) {
    NSArray *images = storage_request(@{@"operation" : @"images"}, nil, error);
    for (NSDictionary *image in images) {
        if (device && ![[NSString stringWithFormat:@"disk%@", image[@"device"]] isEqual:device]) {
            continue;
        }
        if (mount && ![image[@"mount"] isEqual:mount]) {
            continue;
        }
        return image;
    }
    if (images && error) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENODEV userInfo:nil];
    }
    return nil;
}
