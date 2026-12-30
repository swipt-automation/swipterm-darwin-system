#import "storaged.h"
#import <xpc/xpc.h>
#include <errno.h>
#include <stdatomic.h>
#include <sys/mount.h>
#include <sys/stat.h>

bool valid_string(id value) {
    return [value isKindOfClass:NSString.class] && [value length] &&
           strlen([value UTF8String]) == [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}

bool valid_name(id value) {
    return valid_string(value) && ![value containsString:@"/"] && ![value isEqual:@"."] && ![value isEqual:@".."];
}

int check_space(NSString *path, uint64_t required, uint64_t *shortfall, NSError **error) {
    struct statfs fs;
    if (statfs(path.fileSystemRepresentation, &fs)) {
        return errno;
    }
    uint64_t available = fs.f_bavail * fs.f_bsize;
    if (shortfall) {
        *shortfall = required > available ? required - available : 0;
    }
    if (required <= available) {
        return 0;
    }
    if (error) {
        NSString *message = [NSString stringWithFormat:@"Insufficient space. Required %llu bytes, "
                                                        "available %llu bytes.",
                                                       required, available];
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain
                                     code:ENOSPC
                                 userInfo:@{NSLocalizedDescriptionKey : message}];
    }
    return ENOSPC;
}

int check_readable(NSString *file, uid_t uid, struct stat *info) {
    if (stat(file.fileSystemRepresentation, info)) {
        return errno;
    }
    if (!S_ISREG(info->st_mode)) {
        return EINVAL;
    }
    return !uid || info->st_mode & (uid == info->st_uid ? S_IRUSR : S_IROTH) ? 0 : EACCES;
}

bool remove_if_present(NSString *path, NSError **error) {
    struct stat st;
    if (!lstat(path.fileSystemRepresentation, &st)) {
        return [NSFileManager.defaultManager removeItemAtPath:path error:error];
    }
    if (errno == ENOENT) {
        return true;
    }
    if (error) {
        failure(error, errno);
    }
    return false;
}

static id perform(NSDictionary *request, uid_t uid, StorageClient *client, bool (^progress)(uint64_t), NSError **error) {
    NSString *operation = [request isKindOfClass:NSDictionary.class] ? request[@"operation"] : nil;
    if (![operation isKindOfClass:NSString.class]) {
        return failure(error, EINVAL);
    }
    if ([operation hasPrefix:@"asset."]) {
        return asset_request(request, uid, progress, error);
    }
    return [operation hasPrefix:@"component."] ? component_request(request, uid, error)
                                               : image_request(request, uid, client, error);
}

static void respond(xpc_connection_t peer, StorageClient *client, xpc_object_t message, bool (^progress)(uint64_t)) {
    size_t length = 0;
    const void *bytes = xpc_dictionary_get_data(message, "request", &length);
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    if (!bytes || !reply) {
        return;
    }
    if (!client.pid) {
        client.pid = xpc_connection_get_pid(peer);
    }
    NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO];
    NSDictionary *request = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    NSError *error = nil;
    id result = perform(request, xpc_connection_get_euid(peer), client, progress, &error);
    if (result && error) {
        result = @{
            @"result" : result,
            @"errorDomain" : error.domain,
            @"errorCode" : @(error.code),
            @"errorDescription" : error.localizedDescription
        };
    }
    NSData *response = result ? [NSPropertyListSerialization dataWithPropertyList:result
                                                                           format:NSPropertyListBinaryFormat_v1_0
                                                                          options:0
                                                                            error:&error]
                              : nil;
    if (response) {
        xpc_dictionary_set_data(reply, "result", response.bytes, response.length);
    } else {
        xpc_dictionary_set_int64(reply, "status", [error.domain isEqual:NSPOSIXErrorDomain] ? error.code : EIO);
    }
    if (error) {
        NSLog(@"%@: %@", request, error);
    }
    xpc_connection_send_message(peer, reply);
}

static void accept_peer(xpc_connection_t peer) {
    __block atomic_bool closed = false;
    StorageClient *client = [StorageClient new];
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
        if (event == XPC_ERROR_CONNECTION_INVALID) {
            closed = true;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ images_close(client); });
        }
        if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) {
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            respond(peer, client, event, ^bool(uint64_t bytes) {
                xpc_object_t update = xpc_dictionary_create(NULL, NULL, 0);
                xpc_dictionary_set_uint64(update, "progress", bytes);
                xpc_connection_send_message(peer, update);
                return !closed;
            });
        });
    });
    xpc_connection_activate(peer);
}

static xpc_connection_t listener;

int main(void) {
    @autoreleasepool {
        NSError *error = nil;
        if (!images_start(&error)) {
            NSLog(@"images: %@", error);
        }
        if (!assets_start(&error)) {
            NSLog(@"assets: %@", error);
            error = nil;
        }
        if (!components_start(&error)) {
            NSLog(@"components: %@", error);
        }
        listener = xpc_connection_create_mach_service("io.swipt.storaged", NULL, XPC_CONNECTION_MACH_SERVICE_LISTENER);
        xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_CONNECTION) {
                accept_peer(event);
            }
        });
        xpc_connection_activate(listener);
    }
    dispatch_main();
}
