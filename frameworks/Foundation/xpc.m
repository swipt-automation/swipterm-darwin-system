#import "foundation.h"
#include <unistd.h>

@interface NSXPCConnection (SwiptermTransport)
- (instancetype)_initWithCustomTransport:(id)transport;
- (instancetype)initWithServiceName:(NSString *)name options:(NSUInteger)options;
- (xpc_connection_t)_xpcConnection;
- (void)_killConnection:(int)signal;
- (void)_setUUID:(NSUUID *)uuid;
- (void)_setTargetUserIdentifier:(uid_t)uid;
@end

@interface NSXPCListener (SwiptermTransport)
- (instancetype)initWithServiceName:(NSString *)name;
- (xpc_connection_t)_xpcConnection;
@end

extern void xpc_connection_get_audit_token(xpc_connection_t, audit_token_t *);
extern void xpc_connection_kill(xpc_connection_t, int signal);
extern void xpc_connection_set_instance(xpc_connection_t, const uuid_t);
extern void xpc_connection_set_target_uid(xpc_connection_t, uid_t);

// Foundation's _initWithCustomTransport: accepts the same messages and errors as libxpc.
@interface SwiptermXPCTransport : NSObject
- (instancetype)initWithConnection:(xpc_connection_t)connection;
@end

@implementation SwiptermXPCTransport {
    xpc_connection_t _connection;
    xpc_handler_t _errorHandler;
}

- (instancetype)initWithConnection:(xpc_connection_t)connection {
    if ((self = [super init])) {
        _connection = connection;
    }
    return self;
}

// iOS 15 passes one event handler. Newer Foundation versions pass two separate blocks.
- (void)setEventHandler:(xpc_handler_t)handler {
    xpc_connection_set_event_handler(_connection, handler);
}

- (void)setErrorHandler:(xpc_handler_t)handler {
    _errorHandler = [handler copy];
}

- (void)setMessageHandler:(void (^)(xpc_object_t, xpc_object_t))handler {
    xpc_handler_t error = _errorHandler;
    _errorHandler = nil;
    xpc_connection_set_event_handler(_connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            error(event);
        } else {
            handler(event, xpc_dictionary_create_reply(event));
        }
    });
}

- (void)setTargetQueue:(dispatch_queue_t)queue {
    xpc_connection_set_target_queue(_connection, queue);
}

- (void)activate {
    xpc_connection_activate(_connection);
}

- (void)resume {
    xpc_connection_resume(_connection);
}

- (void)suspend {
    xpc_connection_suspend(_connection);
}

- (void)cancel {
    xpc_connection_cancel(_connection);
}

- (void)sendMessage:(xpc_object_t)message {
    xpc_connection_send_message(_connection, message);
}

- (void)sendNotification:(xpc_object_t)message {
    xpc_connection_send_message(_connection, message);
}

- (void)sendBarrierBlock:(dispatch_block_t)block {
    xpc_connection_send_barrier(_connection, block);
}

- (void)sendMessageWithReply:(xpc_object_t)message onQueue:(dispatch_queue_t)queue replyHandler:(xpc_handler_t)handler {
    xpc_connection_send_message_with_reply(_connection, message, queue, handler);
}

- (xpc_object_t)sendMessageWithReplySync:(xpc_object_t)message {
    return xpc_connection_send_message_with_reply_sync(_connection, message);
}

- (pid_t)processIdentifier {
    return xpc_connection_get_pid(_connection);
}

- (uid_t)effectiveUserIdentifier {
    return xpc_connection_get_euid(_connection);
}

- (gid_t)effectiveGroupIdentifier {
    return xpc_connection_get_egid(_connection);
}

- (au_asid_t)auditSessionIdentifier {
    return xpc_connection_get_asid(_connection);
}

- (audit_token_t)auditToken {
    audit_token_t token;
    xpc_connection_get_audit_token(_connection, &token);
    return token;
}

@end

// A tail call to init may have the return address of a different image.
// Record which side allocated the receiver, including inherited +alloc.
static char guestConnection, transportConnection;
static IMP originalAllocWithZone;

static void *allocate_connection(Class cls, SEL selector, NSZone *zone) {
    void *receiver = ((void *(*)(Class, SEL, NSZone *))originalAllocWithZone)(cls, selector, zone);
    objc_setAssociatedObject((__bridge id)receiver, &guestConnection, cls, OBJC_ASSOCIATION_ASSIGN);
    return receiver;
}

static void *allocate_default(Class cls, SEL selector) {
    return allocate_connection(cls, @selector(allocWithZone:), nil);
}

static void route_initializer(SEL selector) {
    Method method = class_getInstanceMethod(NSXPCConnection.class, selector);
    typedef void *(*initializer)(void *, SEL, NSString *, NSUInteger);
    initializer original = (initializer)method_getImplementation(method);
    bool mach = selector == @selector(initWithMachServiceName:options:);
    IMP replacement = imp_implementationWithBlock(^void *(void *receiver, NSString *name, NSUInteger options) {
        if (!objc_getAssociatedObject((__bridge id)receiver, &guestConnection)) {
            return original(receiver, selector, name, options);
        }
        NSXPCConnection *client = (__bridge_transfer NSXPCConnection *)receiver;
        uint64_t flags = options & NSXPCConnectionPrivileged ? XPC_CONNECTION_MACH_SERVICE_PRIVILEGED : 0;
        xpc_connection_t connection = mach ? xpc_connection_create_mach_service(name.UTF8String, nil, flags)
                                           : xpc_connection_create(name.UTF8String, nil);
        client = [client _initWithCustomTransport:[[SwiptermXPCTransport alloc] initWithConnection:connection]];
        objc_setAssociatedObject(client, &transportConnection, connection, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        object_setIvarWithStrongDefault(client, class_getInstanceVariable(NSXPCConnection.class, "_serviceName"),
                                        [name copy]);
        return (__bridge_retained void *)client;
    });
    method_setImplementation(method, replacement);
}

// Foundation raises an exception for these on a connection with a custom transport.
static void route_connection_settings(void) {
    Class cls = NSXPCConnection.class;
    hook(cls, @selector(_xpcConnection), false, ^id(IMP original) {
        return ^xpc_connection_t(NSXPCConnection *self) {
            return objc_getAssociatedObject(self, &transportConnection)
                       ?: ((xpc_connection_t (*)(id, SEL))original)(self, @selector(_xpcConnection));
        };
    });
    hook(cls, @selector(_killConnection:), false, ^id(IMP original) {
        return ^(NSXPCConnection *self, int signal) { xpc_connection_kill(self._xpcConnection, signal); };
    });
    hook(cls, @selector(_setUUID:), false, ^id(IMP original) {
        return ^(NSXPCConnection *self, NSUUID *uuid) {
            uuid_t bytes;
            [uuid getUUIDBytes:bytes];
            xpc_connection_set_instance(self._xpcConnection, bytes);
        };
    });
    hook(cls, @selector(_setTargetUserIdentifier:), false, ^id(IMP original) {
        return ^(NSXPCConnection *self, uid_t uid) { xpc_connection_set_target_uid(self._xpcConnection, uid); };
    });
}

static NSXPCListener *service;
static char listenerName, registration;

static NSXPCListener *service_listener(Class cls, SEL selector) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ service = [NSXPCListener anonymousListener]; });
    return service;
}

static NSXPCListener *mach_listener(NSXPCListener *self __attribute__((ns_consumed)), SEL selector,
                                    NSString *name) NS_RETURNS_RETAINED {
    self = [self initWithServiceName:@""];
    objc_setAssociatedObject(self, &listenerName, name, OBJC_ASSOCIATION_COPY_NONATOMIC);
    return self;
}

static void publish(NSXPCListener *listener) {
    NSString *mach = objc_getAssociatedObject(listener, &listenerName);
    if (listener != service && !mach) {
        return;
    }
    if (objc_getAssociatedObject(listener, &registration)) {
        return;
    }
    const char *name = mach ? mach.UTF8String : getenv("XPC_SERVICE_NAME");
    xpc_connection_t broker = name ? swipterm_xpc_register_listener(name, listener._xpcConnection) : nil;
    if (!broker) {
        [listener invalidate];
        if (listener == service) {
            exit(EXIT_FAILURE);
        }
        return;
    }
    objc_setAssociatedObject(listener, &registration, broker, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (listener == service) {
        NSDictionary *xpc = NSBundle.mainBundle.infoDictionary[@"XPCService"];
        NSString *runLoopType = [xpc isKindOfClass:NSDictionary.class] ? xpc[@"RunLoopType"] : nil;
        if ([runLoopType isKindOfClass:NSString.class] &&
            ([runLoopType isEqualToString:@"NSRunLoop"] || [runLoopType isEqualToString:@"CFRunLoop"])) {
            NSRunLoop *runLoop = [NSRunLoop currentRunLoop];
            // CoreFoundation.tbd redirects NSMachPort to Foundation below macOS 13, self-cycling this wrapper's link.
            NSPort *port = [objc_getClass("NSMachPort") new];
            [runLoop addPort:port forMode:NSDefaultRunLoopMode];
            [runLoop run];
            exit(EXIT_SUCCESS);
        }
        dispatch_main();
    }
}

__attribute__((constructor)) static void xpc_init(void) {
    Class meta = object_getClass(NSXPCConnection.class);
    originalAllocWithZone = swipterm_objc_route(meta, @selector(allocWithZone:), (IMP)allocate_connection);
    swipterm_objc_route(meta, @selector(alloc), (IMP)allocate_default);
    route_initializer(@selector(initWithServiceName:options:));
    route_initializer(@selector(initWithMachServiceName:options:));
    route_connection_settings();

    Class listener = NSXPCListener.class;
    swipterm_objc_route(object_getClass(listener), @selector(serviceListener), (IMP)service_listener);
    swipterm_objc_route(listener, @selector(initWithMachServiceName:), (IMP)mach_listener);
    for (NSString *name in @[ @"resume", @"activate", @"invalidate" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(listener, selector, false, ^id(IMP original) {
            return ^(NSXPCListener *self) {
                ((void (*)(id, SEL))original)(self, selector);
                if (selector == @selector(invalidate)) {
                    objc_setAssociatedObject(self, &registration, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else {
                    publish(self);
                }
            };
        });
    }
}
