#import <Foundation/Foundation.h>
#import <xpc/xpc.h>

#include <errno.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <uuid/uuid.h>

#import "device_client.h"

// Apple's RemoteServiceDiscovery enum constants and fallback RemoteXPC protocol version flags.
enum {
    REMOTE_DEVICE_TYPE_COREDEVICE_DEVICE = 10,
    REMOTE_DEVICE_TYPE_COREDEVICE_HOST = 13,
    REMOTE_DEVICE_STATE_ATTACHED = 1,
    REMOTE_DEVICE_STATE_CONNECTED = 2,
    REMOTE_DEVICE_STATE_DISCONNECTED = 3,
};

static const uint64_t DEFAULT_REMOTE_XPC_VERSION_FLAGS = 0x0100000000000006ULL;

static const char *const DEVICE_TYPE_NAMES[] = {
    nullptr,
    "loopback",
    "eos",
    "bridge",
    "host",
    "bridge-external",
    "host-external",
    "bonjour-peer",
    "ncm-device",
    "ncm-host",
    "coredevice-device",
    "display-device",
    "display-host",
    "coredevice-host",
    "network-peer",
    "compute-controller",
    "compute-node",
    "virtualmachine",
    "virtualmachine-host",
};

static const size_t DEVICE_TYPE_COUNT = sizeof(DEVICE_TYPE_NAMES) / sizeof(DEVICE_TYPE_NAMES[0]) - 1;

@class Swipterm_remote_device;
@class Swipterm_remote_service;
@class Swipterm_remote_device_browser;

typedef void (^rsd_device_callback_t)(Swipterm_remote_device *device);
typedef void (^rsd_browse_callback_t)(Swipterm_remote_device *device, bool canceled);

@interface Swipterm_remote_device : NSObject {
@public
    os_unfair_lock _lock;
    NSString *_udid;
    NSString *_displayName;
    const char *_name;
    NSMutableArray<NSData *> *_nameStorage;
    uuid_t _uuid;
    uint32_t _type;
    uint32_t _state;
    uint64_t _stateSeq;
    uint64_t _messagingProtocolVersion;
    xpc_object_t _properties;
    NSDictionary<NSString *, NSDictionary *> *_services;
    dispatch_queue_t _connectedQueue;
    dispatch_block_t _connectedCallback;
    dispatch_queue_t _disconnectedQueue;
    dispatch_block_t _disconnectedCallback;
}
- (instancetype)initWithRecord:(NSDictionary *)record;
- (void)applyRecord:(NSDictionary *)record;
- (void)markDisconnected;
@end

@interface Swipterm_remote_service : NSObject {
@public
    Swipterm_remote_device *_device;
    char *_name;
    xpc_object_t _properties;
    atomic_uint _connectTimeout;
    atomic_int _keepalive;
    atomic_uint _keepaliveTime;
    atomic_uint _keepcount;
    atomic_uint _keepinterval;
}
- (instancetype)initWithDevice:(Swipterm_remote_device *)device name:(const char *)name info:(NSDictionary *)info;
@end

@interface Swipterm_remote_device_browser : NSObject {
@public
    os_unfair_lock _lock;
    xpc_object_t _matching;
    BOOL _requireConnected;
    dispatch_queue_t _queue;
    rsd_browse_callback_t _callback;
    Swipterm_remote_device_browser *_selfRetain;
    int _fd;
    BOOL _canceled;
}
- (void)deliver:(Swipterm_remote_device *)device;
- (void)cancel;
@end

static os_unfair_lock g_registry_lock = OS_UNFAIR_LOCK_INIT;
static NSMapTable<NSString *, Swipterm_remote_device *> *g_devices_by_name;
static BOOL g_monitor_running;

static void ensure_monitor_locked(void);

static bool type_matches(uint64_t type, uint32_t actual) {
    return type == 0 || type == 0xffff || type == actual;
}

static uint32_t record_state(NSDictionary *record) {
    uint32_t state = [record[@"rsd_state"] unsignedIntValue];
    if (state >= REMOTE_DEVICE_STATE_ATTACHED && state <= REMOTE_DEVICE_STATE_DISCONNECTED) {
        return state;
    }
    return [record[@"connection_state"] isEqual:@"connected"] ? REMOTE_DEVICE_STATE_CONNECTED
                                                              : REMOTE_DEVICE_STATE_DISCONNECTED;
}

static NSArray<Swipterm_remote_device *> *registry_snapshot(void) {
    os_unfair_lock_lock(&g_registry_lock);
    NSArray<Swipterm_remote_device *> *snapshot = g_devices_by_name.objectEnumerator.allObjects ?: @[];
    os_unfair_lock_unlock(&g_registry_lock);
    return snapshot;
}

static void disconnect_superseded_sessions(NSString *udid, NSString *activeRSDName, uint64_t seq) {
    if (!udid) {
        return;
    }
    for (Swipterm_remote_device *candidate in registry_snapshot()) {
        BOOL supersede = NO;
        os_unfair_lock_lock(&candidate->_lock);
        if ([candidate->_udid isEqualToString:udid]) {
            BOOL differentName = !activeRSDName || !candidate->_name ||
                                 strcmp(candidate->_name, activeRSDName.UTF8String) != 0;
            BOOL newerSeq = seq == 0 || candidate->_stateSeq == 0 || seq >= candidate->_stateSeq;
            supersede = differentName && newerSeq;
        }
        os_unfair_lock_unlock(&candidate->_lock);
        if (supersede) {
            [candidate markDisconnected];
        }
    }
}

static Swipterm_remote_device *registry_upsert(NSDictionary *record) {
    NSString *udid = device_string_or_nil(record, @"udid");
    NSString *rsdName = device_string_or_nil(record, @"rsd_name");
    if (!udid && !rsdName) {
        return nil;
    }
    NSString *key = rsdName ?: udid;
    uint64_t seq = [record[@"state_seq"] isKindOfClass:NSNumber.class] ? [record[@"state_seq"] unsignedLongLongValue] : 0;
    disconnect_superseded_sessions(udid, rsdName, seq);

    os_unfair_lock_lock(&g_registry_lock);
    if (!g_devices_by_name) {
        g_devices_by_name = [NSMapTable strongToWeakObjectsMapTable];
    }
    Swipterm_remote_device *device = [g_devices_by_name objectForKey:key];
    BOOL replace = NO;
    if (device) {
        uint32_t newState = record_state(record);
        uuid_t incomingUUID;
        bool hasIncomingUUID = device_parse_uuid(device_string_or_nil(record, @"rsd_uuid"), incomingUUID);
        os_unfair_lock_lock(&device->_lock);
        if ((device->_state == REMOTE_DEVICE_STATE_DISCONNECTED && newState != REMOTE_DEVICE_STATE_DISCONNECTED) ||
            (hasIncomingUUID && !uuid_is_null(device->_uuid) && uuid_compare(device->_uuid, incomingUUID) != 0)) {
            replace = YES;
        }
        os_unfair_lock_unlock(&device->_lock);
    }
    if (!device || replace) {
        Swipterm_remote_device *stale = replace ? device : nil;
        device = [[Swipterm_remote_device alloc] initWithRecord:record];
        [g_devices_by_name setObject:device forKey:key];
        os_unfair_lock_unlock(&g_registry_lock);
        [stale markDisconnected];
        return device;
    }
    os_unfair_lock_unlock(&g_registry_lock);
    [device applyRecord:record];
    return device;
}

static void registry_update_existing(NSDictionary *record) {
    NSString *udid = device_string_or_nil(record, @"udid");
    NSString *rsdName = device_string_or_nil(record, @"rsd_name");
    if (!udid && !rsdName) {
        return;
    }
    uint64_t seq = [record[@"state_seq"] isKindOfClass:NSNumber.class] ? [record[@"state_seq"] unsignedLongLongValue] : 0;
    disconnect_superseded_sessions(udid, rsdName, seq);

    NSString *key = rsdName ?: udid;
    os_unfair_lock_lock(&g_registry_lock);
    Swipterm_remote_device *existing = [g_devices_by_name objectForKey:key];
    os_unfair_lock_unlock(&g_registry_lock);
    [existing applyRecord:record];
}

static void registry_disconnect(NSString *udid, NSString *rsdName) {
    for (Swipterm_remote_device *candidate in registry_snapshot()) {
        BOOL match = NO;
        os_unfair_lock_lock(&candidate->_lock);
        if (rsdName && candidate->_name && strcmp(candidate->_name, rsdName.UTF8String) == 0) {
            match = YES;
        } else if (udid && [candidate->_udid isEqualToString:udid]) {
            match = YES;
        }
        os_unfair_lock_unlock(&candidate->_lock);
        if (match) {
            [candidate markDisconnected];
        }
    }
}

static void ensure_monitor_locked(void) {
    if (g_monitor_running) {
        return;
    }
    g_monitor_running = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            NSArray<Swipterm_remote_device *> *knownBeforeWatch;
            @autoreleasepool {
                os_unfair_lock_lock(&g_registry_lock);
                knownBeforeWatch = g_devices_by_name.objectEnumerator.allObjects;
                if (!knownBeforeWatch.count) {
                    g_monitor_running = NO;
                    os_unfair_lock_unlock(&g_registry_lock);
                    return;
                }
                os_unfair_lock_unlock(&g_registry_lock);
            }

            int fd = device_open();
            if (fd < 0) {
                if (errno == ENOSYS) {
                    os_unfair_lock_lock(&g_registry_lock);
                    g_monitor_running = NO;
                    os_unfair_lock_unlock(&g_registry_lock);
                    return;
                }
                usleep(500000);
                continue;
            }
            if (!device_send_json(fd, @{@"op" : @"watch_devices", @"current_only" : @NO})) {
                close(fd);
                usleep(500000);
                continue;
            }
            NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
            BOOL initialListed = NO;
            for (;;) {
                @autoreleasepool {
                    NSDictionary *msg = device_recv_json(fd, nullptr);
                    if (!msg) {
                        break;
                    }
                    NSString *event = device_string_or_nil(msg, @"event");
                    if ([event isEqualToString:@"device_found"] || [event isEqualToString:@"device_updated"]) {
                        NSDictionary *record = msg[@"device"];
                        if ([record isKindOfClass:NSDictionary.class]) {
                            if (!initialListed) {
                                NSString *rsdName = device_string_or_nil(record, @"rsd_name");
                                if (rsdName) {
                                    [seenNames addObject:rsdName];
                                }
                            }
                            registry_update_existing(record);
                        }
                    } else if ([event isEqualToString:@"all_listed"]) {
                        if (!initialListed) {
                            initialListed = YES;
                            for (Swipterm_remote_device *device in knownBeforeWatch) {
                                os_unfair_lock_lock(&device->_lock);
                                NSString *name = device->_name ? @(device->_name) : nil;
                                os_unfair_lock_unlock(&device->_lock);
                                if (name && ![seenNames containsObject:name]) {
                                    [device markDisconnected];
                                }
                            }
                            knownBeforeWatch = nil;
                            [seenNames removeAllObjects];
                        }
                    } else if ([event isEqualToString:@"device_removed"]) {
                        registry_disconnect(device_string_or_nil(msg, @"udid"), device_string_or_nil(msg, @"rsd_name"));
                    }
                }
            }
            close(fd);
            usleep(250000);
        }
    });
}

static xpc_object_t build_properties(NSDictionary *record) XPC_RETURNS_RETAINED;
static xpc_object_t build_properties(NSDictionary *record) {
    xpc_object_t props = device_bplist_b64_to_xpc(device_string_or_nil(record, @"properties_bplist_b64"));
    if (!props || xpc_get_type(props) != XPC_TYPE_DICTIONARY) {
        props = xpc_dictionary_create(NULL, NULL, 0);
    }
    if (xpc_dictionary_get_uint64(props, "RemoteXPCVersionFlags") == 0) {
        xpc_dictionary_set_uint64(props, "RemoteXPCVersionFlags", DEFAULT_REMOTE_XPC_VERSION_FLAGS);
    }
    NSString *udid = device_string_or_nil(record, @"udid");
    if (udid && !xpc_dictionary_get_value(props, "UniqueDeviceID")) {
        xpc_dictionary_set_string(props, "UniqueDeviceID", udid.UTF8String);
    }
    NSString *model = device_string_or_nil(record, @"model");
    if (model && !xpc_dictionary_get_value(props, "ProductType")) {
        xpc_dictionary_set_string(props, "ProductType", model.UTF8String);
    }
    id ecid = record[@"ecid"];
    if ([ecid isKindOfClass:NSNumber.class] && [ecid unsignedLongLongValue] > 0 &&
        !xpc_dictionary_get_value(props, "UniqueChipID")) {
        xpc_dictionary_set_uint64(props, "UniqueChipID", [ecid unsignedLongLongValue]);
    }
    return props;
}

@implementation Swipterm_remote_device

- (instancetype)initWithRecord:(NSDictionary *)record {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _type = REMOTE_DEVICE_TYPE_COREDEVICE_DEVICE;
        _state = REMOTE_DEVICE_STATE_ATTACHED;
        _nameStorage = [NSMutableArray array];
        _properties = xpc_dictionary_create(NULL, NULL, 0);
        [self applyRecord:record];
    }
    return self;
}

- (void)transitionLockedToState:(uint32_t)state {
    uint32_t oldState = _state;
    _state = state;
    if (state != REMOTE_DEVICE_STATE_CONNECTED) {
        _services = nil;
    }
    if (_connectedCallback && state != REMOTE_DEVICE_STATE_ATTACHED) {
        dispatch_async(_connectedQueue, _connectedCallback);
        _connectedCallback = nil;
        _connectedQueue = nil;
    }
    if (_disconnectedCallback && (state == REMOTE_DEVICE_STATE_DISCONNECTED ||
                                  (oldState == REMOTE_DEVICE_STATE_CONNECTED && state != oldState))) {
        dispatch_async(_disconnectedQueue, _disconnectedCallback);
        _disconnectedCallback = nil;
        _disconnectedQueue = nil;
    }
}

- (void)applyRecord:(NSDictionary *)record {
    NSString *udid = device_string_or_nil(record, @"udid");
    NSString *rsdName = device_string_or_nil(record, @"rsd_name") ?: udid;
    uuid_t parsedUUID;
    bool hasUUID = device_parse_uuid(device_string_or_nil(record, @"rsd_uuid"), parsedUUID);
    uint32_t newState = record_state(record);
    uint64_t newSeq = [record[@"state_seq"] isKindOfClass:NSNumber.class] ? [record[@"state_seq"] unsignedLongLongValue] : 0;
    xpc_object_t newProps = build_properties(record);
    NSDictionary *services = [record[@"services"] isKindOfClass:NSDictionary.class] ? record[@"services"] : nil;

    os_unfair_lock_lock(&_lock);
    if (_state == REMOTE_DEVICE_STATE_DISCONNECTED || (newSeq > 0 && _stateSeq > 0 && newSeq < _stateSeq)) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    if (newSeq > _stateSeq) {
        _stateSeq = newSeq;
    }
    if (udid) {
        _udid = [udid copy];
    }
    _displayName = device_string_or_nil(record, @"name");
    _messagingProtocolVersion = [record[@"device_messaging_protocol_version"] unsignedLongLongValue];
    if (rsdName && (!_name || strcmp(_name, rsdName.UTF8String) != 0)) {
        const char *utf8 = rsdName.UTF8String;
        NSData *copy = [NSData dataWithBytes:utf8 length:strlen(utf8) + 1];
        [_nameStorage addObject:copy];
        _name = (const char *)copy.bytes;
    }
    if (hasUUID) {
        uuid_copy(_uuid, parsedUUID);
    }
    _properties = newProps;
    if (services) {
        _services = [services copy];
    }
    [self transitionLockedToState:newState];
    os_unfair_lock_unlock(&_lock);
}

- (void)markDisconnected {
    os_unfair_lock_lock(&_lock);
    [self transitionLockedToState:REMOTE_DEVICE_STATE_DISCONNECTED];
    os_unfair_lock_unlock(&_lock);
}

@end

@implementation Swipterm_remote_service

- (instancetype)initWithDevice:(Swipterm_remote_device *)device name:(const char *)name info:(NSDictionary *)info {
    self = [super init];
    if (self) {
        _device = device;
        _name = strdup(name);
        _keepalive = -1;
        _properties = device_bplist_b64_to_xpc(info[@"properties_bplist"]);
        if (_properties) {
            // ServiceVersion is signed even when the plist stores a positive integer.
            xpc_object_t version = xpc_dictionary_get_value(_properties, "ServiceVersion");
            if (version && xpc_get_type(version) == XPC_TYPE_UINT64) {
                xpc_dictionary_set_int64(_properties, "ServiceVersion", (int64_t)xpc_uint64_get_value(version));
            }
        } else {
            _properties = xpc_dictionary_create(NULL, NULL, 0);
            if (info[@"version"]) {
                xpc_dictionary_set_int64(_properties, "ServiceVersion", [info[@"version"] longLongValue]);
            }
            if ([info[@"features"] isKindOfClass:NSArray.class]) {
                xpc_dictionary_set_value(_properties, "Features", device_plist_to_xpc(info[@"features"]));
            }
            if (info[@"uses_remote_xpc"]) {
                xpc_dictionary_set_bool(_properties, "UsesRemoteXPC", [info[@"uses_remote_xpc"] boolValue]);
            }
            if (info[@"encrypt_socket_data"]) {
                xpc_dictionary_set_bool(_properties, "EncryptSocketData", [info[@"encrypt_socket_data"] boolValue]);
            }
        }
    }
    return self;
}

- (void)dealloc {
    free(_name);
}

@end

@implementation Swipterm_remote_device_browser

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _fd = -1;
    }
    return self;
}

- (void)deliver:(Swipterm_remote_device *)device {
    os_unfair_lock_lock(&_lock);
    rsd_browse_callback_t callback = _callback;
    if (callback) {
        dispatch_async(_queue, ^{ callback(device, false); });
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)cancel {
    os_unfair_lock_lock(&_lock);
    if (_canceled) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _canceled = YES;
    if (_fd >= 0) {
        shutdown(_fd, SHUT_RDWR);
    }
    rsd_browse_callback_t callback = _callback;
    _callback = nil;
    if (callback) {
        dispatch_async(_queue, ^{ callback(nil, true); });
    }
    os_unfair_lock_unlock(&_lock);
    _selfRetain = nil;
}

- (void)dealloc {
    if (_fd >= 0) {
        close(_fd);
    }
}

@end

static bool device_matches(Swipterm_remote_device *device, xpc_object_t matching) {
    if (!matching || xpc_get_type(matching) != XPC_TYPE_DICTIONARY) {
        return true;
    }
    __block bool matched = true;
    os_unfair_lock_lock(&device->_lock);
    xpc_object_t props = device->_properties;
    NSDictionary *services = device->_services;
    const char *name = device->_name;
    NSString *displayName = device->_displayName;
    struct {
        uuid_t bytes;
    } devUUID;
    uuid_copy(devUUID.bytes, device->_uuid);
    uint32_t devType = device->_type;
    os_unfair_lock_unlock(&device->_lock);

    xpc_dictionary_apply(matching, ^bool(const char *key, xpc_object_t expected) {
        if (strcmp(key, "DeviceType") == 0) {
            if (xpc_get_type(expected) == XPC_TYPE_UINT64) {
                matched = type_matches(xpc_uint64_get_value(expected), devType);
            } else if (xpc_get_type(expected) == XPC_TYPE_INT64) {
                matched = type_matches((uint64_t)xpc_int64_get_value(expected), devType);
            } else if (xpc_get_type(expected) == XPC_TYPE_STRING) {
                const char *desc = (devType >= 1 && devType <= DEVICE_TYPE_COUNT) ? DEVICE_TYPE_NAMES[devType] : "";
                matched = (strcmp(xpc_string_get_string_ptr(expected), desc) == 0);
            }
            return matched;
        }
        if (strcmp(key, "DeviceName") == 0 || strcmp(key, "Name") == 0) {
            if (xpc_get_type(expected) != XPC_TYPE_STRING) {
                matched = false;
                return false;
            }
            const char *query = xpc_string_get_string_ptr(expected);
            matched = (name && strcasestr(name, query)) || (displayName && strcasestr(displayName.UTF8String, query));
            static const char *const keys[] = {"HWModel", "ProductType", "UniqueDeviceID", "SerialNumber"};
            for (size_t i = 0; !matched && i < sizeof(keys) / sizeof(keys[0]); i++) {
                const char *value = xpc_dictionary_get_string(props, keys[i]);
                matched = value && strcasestr(value, query);
            }
            return matched;
        }
        if (strcmp(key, "UUID") == 0 || strcmp(key, "DeviceUUID") == 0) {
            if (xpc_get_type(expected) == XPC_TYPE_UUID) {
                matched = (uuid_compare(devUUID.bytes, xpc_uuid_get_bytes(expected)) == 0);
            } else if (xpc_get_type(expected) == XPC_TYPE_STRING) {
                uuid_t want;
                matched = (uuid_parse(xpc_string_get_string_ptr(expected), want) == 0 &&
                           uuid_compare(devUUID.bytes, want) == 0);
            } else {
                matched = false;
            }
            return matched;
        }
        if ((strcmp(key, "AvailableService") == 0 || strcmp(key, "ServiceName") == 0) &&
            xpc_get_type(expected) == XPC_TYPE_STRING) {
            matched = services[@(xpc_string_get_string_ptr(expected))] != nil;
            return matched;
        }
        xpc_object_t actual = props ? xpc_dictionary_get_value(props, key) : nil;
        matched = actual && xpc_equal(actual, expected);
        return matched;
    });
    return matched;
}

static Swipterm_remote_device_browser *start_browser(uint32_t type, xpc_object_t matching, BOOL requireConnected,
                                               dispatch_queue_t queue, rsd_browse_callback_t callback) NS_RETURNS_RETAINED;
static Swipterm_remote_device_browser *start_browser(uint32_t type, xpc_object_t matching, BOOL requireConnected,
                                               dispatch_queue_t queue, rsd_browse_callback_t callback) {
    Swipterm_remote_device_browser *browser = [Swipterm_remote_device_browser new];
    browser->_matching = matching ? xpc_copy(matching) : nil;
    browser->_requireConnected = requireConnected;
    browser->_queue =
        dispatch_queue_create_with_target("com.apple.RemoteServiceDiscovery.browser", DISPATCH_QUEUE_SERIAL, queue);
    browser->_callback = [callback copy];
    browser->_selfRetain = browser;

    if (!type_matches(type, REMOTE_DEVICE_TYPE_COREDEVICE_DEVICE)) {
        return browser;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableSet<NSString *> *delivered = [NSMutableSet set];
        int fd = device_open();
        if (fd < 0) {
            [browser cancel];
            return;
        }
        os_unfair_lock_lock(&browser->_lock);
        if (browser->_canceled) {
            os_unfair_lock_unlock(&browser->_lock);
            close(fd);
            return;
        }
        browser->_fd = fd;
        os_unfair_lock_unlock(&browser->_lock);

        if (device_send_json(fd, @{@"op" : @"watch_devices", @"current_only" : @NO})) {
            for (;;) {
                @autoreleasepool {
                    NSDictionary *msg = device_recv_json(fd, nullptr);
                    if (!msg) {
                        break;
                    }
                    NSString *event = device_string_or_nil(msg, @"event");
                    if ([event isEqualToString:@"device_found"] || [event isEqualToString:@"device_updated"]) {
                        NSDictionary *record = msg[@"device"];
                        if (![record isKindOfClass:NSDictionary.class]) {
                            continue;
                        }
                        NSString *rsdName = device_string_or_nil(record, @"rsd_name");
                        if (!rsdName) {
                            continue;
                        }
                        Swipterm_remote_device *dev = registry_upsert(record);
                        if (!dev) {
                            continue;
                        }
                        os_unfair_lock_lock(&dev->_lock);
                        uint32_t st = dev->_state;
                        os_unfair_lock_unlock(&dev->_lock);
                        if (st == REMOTE_DEVICE_STATE_DISCONNECTED) {
                            [delivered removeObject:rsdName];
                            continue;
                        }
                        if (browser->_requireConnected && st != REMOTE_DEVICE_STATE_CONNECTED) {
                            [delivered removeObject:rsdName];
                            continue;
                        }
                        if (browser->_matching && !device_matches(dev, browser->_matching)) {
                            continue;
                        }
                        if (![delivered containsObject:rsdName]) {
                            [delivered addObject:rsdName];
                            [browser deliver:dev];
                        }
                    } else if ([event isEqualToString:@"device_removed"]) {
                        NSString *rsdName = device_string_or_nil(msg, @"rsd_name");
                        registry_disconnect(device_string_or_nil(msg, @"udid"), rsdName);
                        if (rsdName) {
                            [delivered removeObject:rsdName];
                        }
                    }
                }
            }
        }
        os_unfair_lock_lock(&browser->_lock);
        browser->_fd = -1;
        os_unfair_lock_unlock(&browser->_lock);
        close(fd);
        [browser cancel];
    });

    return browser;
}

// MARK: - Discovery & Lifecycle

SWIPTERM_EXPORT bool remote_device_type_is_trusted(uint32_t type) {
    return type >= 1 && type <= DEVICE_TYPE_COUNT && (((0x2500fU >> (type - 1)) & 1U) != 0);
}

static NSArray<NSDictionary *> *list_devices(void) {
    NSDictionary *reply = device_rpc(@{@"op" : @"list_devices"}, nullptr);
    if (![reply[@"ok"] boolValue] || ![reply[@"devices"] isKindOfClass:NSArray.class]) {
        errno = reply && ![reply[@"ok"] boolValue] ? ESRCH : EAGAIN;
        return nil;
    }
    return reply[@"devices"];
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device *remote_device_copy_device_matching(xpc_object_t matching) {
    NSArray<NSDictionary *> *devices = list_devices();
    if (!devices) {
        return nil;
    }
    for (NSDictionary *record in devices) {
        if (![record isKindOfClass:NSDictionary.class] || !device_string_or_nil(record, @"rsd_name") ||
            record_state(record) == REMOTE_DEVICE_STATE_DISCONNECTED) {
            continue;
        }
        Swipterm_remote_device *device = registry_upsert(record);
        if (device && device_matches(device, matching)) {
            return device;
        }
    }
    errno = ESRCH;
    return nil;
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device *remote_device_copy_device_with_name(const char *name) {
    if (!name || !name[0]) {
        errno = ESRCH;
        return nil;
    }
    xpc_object_t matching = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(matching, "DeviceName", name);
    return remote_device_copy_device_matching(matching);
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device *remote_device_copy_device_with_uuid(const uuid_t uuid) {
    if (!uuid) {
        errno = ESRCH;
        return nil;
    }
    xpc_object_t matching = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uuid(matching, "DeviceUUID", uuid);
    return remote_device_copy_device_matching(matching);
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device *
remote_device_copy_device_with_uuid_and_trust_level(const uuid_t uuid, uint32_t trustLevel) {
    Swipterm_remote_device *device = remote_device_copy_device_with_uuid(uuid);
    if (device && remote_device_type_is_trusted(device->_type) != (trustLevel != 0)) {
        errno = ESRCH;
        return nil;
    }
    return device;
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device *remote_device_copy_unique_of_type(uint32_t type) {
    if (!type_matches(type, REMOTE_DEVICE_TYPE_COREDEVICE_DEVICE)) {
        errno = ESRCH;
        return nil;
    }
    NSArray<NSDictionary *> *devices = list_devices();
    if (!devices) {
        return nil;
    }
    NSDictionary *match = nil;
    for (NSDictionary *record in devices) {
        if (![record isKindOfClass:NSDictionary.class] || !device_string_or_nil(record, @"rsd_name") ||
            record_state(record) != REMOTE_DEVICE_STATE_CONNECTED) {
            continue;
        }
        if (match) {
            errno = ESRCH;
            return nil;
        }
        match = record;
    }
    if (!match) {
        errno = ESRCH;
        return nil;
    }
    return registry_upsert(match);
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device_browser *
remote_device_start_browsing(uint32_t type, dispatch_queue_t queue, rsd_browse_callback_t callback) {
    return start_browser(type, nil, NO, queue, callback);
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device_browser *
remote_device_start_browsing_matching(xpc_object_t matching_dict, dispatch_queue_t queue,
                                      rsd_browse_callback_t callback) {
    return start_browser(0, matching_dict, YES, queue, callback);
}

SWIPTERM_EXPORT void remote_device_browse_present(uint32_t type, dispatch_queue_t queue,
                                                  rsd_browse_callback_t callback) {
    if (!callback) {
        return;
    }
    dispatch_queue_t target =
        dispatch_queue_create_with_target("com.apple.RemoteServiceDiscovery.browser", DISPATCH_QUEUE_SERIAL, queue);
    rsd_browse_callback_t cb = [callback copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (type_matches(type, REMOTE_DEVICE_TYPE_COREDEVICE_DEVICE)) {
            for (NSDictionary *item in list_devices()) {
                if (![item isKindOfClass:NSDictionary.class] || !device_string_or_nil(item, @"rsd_name")) {
                    continue;
                }
                if (record_state(item) == REMOTE_DEVICE_STATE_DISCONNECTED) {
                    continue;
                }
                Swipterm_remote_device *dev = registry_upsert(item);
                if (dev) {
                    dispatch_async(target, ^{ cb(dev, false); });
                }
            }
        }
        dispatch_async(target, ^{ cb(nil, true); });
    });
}

SWIPTERM_EXPORT void remote_device_browser_cancel(Swipterm_remote_device_browser *browser) {
    [browser cancel];
}

static void set_device_callback(Swipterm_remote_device *device, dispatch_queue_t queue, rsd_device_callback_t callback,
                                bool connected) {
    if (!device) {
        return;
    }
    dispatch_queue_t target = queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    dispatch_block_t handler = nil;
    if (callback) {
        handler = ^{ callback(device); };
    }
    os_unfair_lock_lock(&device->_lock);
    BOOL ready = device->_state == REMOTE_DEVICE_STATE_DISCONNECTED ||
                 (connected && device->_state == REMOTE_DEVICE_STATE_CONNECTED);
    if (ready && handler) {
        dispatch_async(target, handler);
        handler = nil;
    }
    if (connected) {
        device->_connectedQueue = handler ? target : nil;
        device->_connectedCallback = handler;
    } else {
        device->_disconnectedQueue = handler ? target : nil;
        device->_disconnectedCallback = handler;
    }
    os_unfair_lock_unlock(&device->_lock);

    if (handler) {
        os_unfair_lock_lock(&g_registry_lock);
        ensure_monitor_locked();
        os_unfair_lock_unlock(&g_registry_lock);
    }
}

SWIPTERM_EXPORT void remote_device_set_connected_callback(Swipterm_remote_device *device, dispatch_queue_t queue,
                                                          rsd_device_callback_t callback) {
    set_device_callback(device, queue, callback, true);
}

SWIPTERM_EXPORT void remote_device_set_disconnected_callback(Swipterm_remote_device *device, dispatch_queue_t queue,
                                                             rsd_device_callback_t callback) {
    set_device_callback(device, queue, callback, false);
}

SWIPTERM_EXPORT void remote_device_heartbeat(Swipterm_remote_device *device, dispatch_queue_t queue,
                                             void (^callback)(bool alive)) {
    if (!callback) {
        return;
    }
    dispatch_queue_t target = queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    void (^cb)(bool) = [callback copy];
    if (!device) {
        dispatch_async(target, ^{ cb(false); });
        return;
    }
    os_unfair_lock_lock(&device->_lock);
    NSString *rsdName = device->_name ? @(device->_name) : @"";
    NSString *udid = device->_udid ?: @"";
    os_unfair_lock_unlock(&device->_lock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *reply = device_rpc(@{@"op" : @"heartbeat", @"rsd_name" : rsdName, @"udid" : udid}, nullptr);
        bool alive = [reply[@"ok"] boolValue] && [reply[@"alive"] boolValue];
        dispatch_async(target, ^{ cb(alive); });
    });
}

// MARK: - Device Identity & Properties

SWIPTERM_EXPORT const char *remote_device_get_name(Swipterm_remote_device *device) {
    if (!device) {
        return nullptr;
    }
    os_unfair_lock_lock(&device->_lock);
    const char *name = device->_name;
    os_unfair_lock_unlock(&device->_lock);
    return name;
}

SWIPTERM_EXPORT uint32_t remote_device_get_state(Swipterm_remote_device *device) {
    if (!device) {
        return REMOTE_DEVICE_STATE_DISCONNECTED;
    }
    os_unfair_lock_lock(&device->_lock);
    uint32_t state = device->_state;
    os_unfair_lock_unlock(&device->_lock);
    return state;
}

SWIPTERM_EXPORT uint32_t remote_device_get_type(Swipterm_remote_device *device) {
    return device ? device->_type : 0;
}

SWIPTERM_EXPORT bool remote_device_get_connectable(Swipterm_remote_device *device) {
    return remote_device_get_state(device) == REMOTE_DEVICE_STATE_CONNECTED;
}

SWIPTERM_EXPORT bool remote_device_xpc_remote_connection_tls_enabled(Swipterm_remote_device *device) {
    // CoreDevice supplies the encrypted tunnel and disables RemoteXPC TLS.
    (void)device;
    return false;
}

SWIPTERM_EXPORT uint64_t remote_device_get_messaging_protocol_version(Swipterm_remote_device *device) {
    if (!device) {
        return 0;
    }
    os_unfair_lock_lock(&device->_lock);
    uint64_t version = device->_messagingProtocolVersion;
    os_unfair_lock_unlock(&device->_lock);
    return version;
}

SWIPTERM_EXPORT const char *remote_device_type_get_description(uint32_t type) {
    return type <= DEVICE_TYPE_COUNT ? DEVICE_TYPE_NAMES[type] : "<unknown>";
}

SWIPTERM_EXPORT uint32_t remote_device_type_parse(const char *str) {
    if (!str) {
        return 0;
    }
    for (uint32_t i = 1; i <= DEVICE_TYPE_COUNT; i++) {
        if (strcmp(str, DEVICE_TYPE_NAMES[i]) == 0) {
            return i;
        }
    }
    return 0;
}

SWIPTERM_EXPORT const char *remote_device_state_get_description(uint32_t state) {
    switch (state) {
    case REMOTE_DEVICE_STATE_ATTACHED:
        return "attached";
    case REMOTE_DEVICE_STATE_CONNECTED:
        return "connected";
    case REMOTE_DEVICE_STATE_DISCONNECTED:
        return "disconnected";
    default:
        return "<unknown>";
    }
}

SWIPTERM_EXPORT void remote_device_copy_uuid(Swipterm_remote_device *device, uuid_t out_uuid) {
    if (!out_uuid) {
        return;
    }
    if (!device) {
        uuid_clear(out_uuid);
        return;
    }
    os_unfair_lock_lock(&device->_lock);
    uuid_copy(out_uuid, device->_uuid);
    os_unfair_lock_unlock(&device->_lock);
}

SWIPTERM_EXPORT XPC_RETURNS_RETAINED xpc_object_t remote_device_copy_properties(Swipterm_remote_device *device) {
    if (!device) {
        return nil;
    }
    os_unfair_lock_lock(&device->_lock);
    xpc_object_t props = device->_properties;
    os_unfair_lock_unlock(&device->_lock);
    return props ? xpc_copy(props) : xpc_dictionary_create(NULL, NULL, 0);
}

SWIPTERM_EXPORT XPC_RETURNS_RETAINED xpc_object_t remote_device_copy_property(Swipterm_remote_device *device,
                                                                              const char *key) {
    if (!device || !key) {
        return nil;
    }
    os_unfair_lock_lock(&device->_lock);
    xpc_object_t props = device->_properties;
    os_unfair_lock_unlock(&device->_lock);
    xpc_object_t value = props ? xpc_dictionary_get_value(props, key) : nil;
    return value ? xpc_copy(value) : nil;
}

static char *copy_string_property(Swipterm_remote_device *device, const char *key) {
    xpc_object_t value = remote_device_copy_property(device, key);
    if (!value || xpc_get_type(value) != XPC_TYPE_STRING) {
        return nullptr;
    }
    return strdup(xpc_string_get_string_ptr(value));
}

SWIPTERM_EXPORT char *remote_device_copy_product_type(Swipterm_remote_device *device) {
    return copy_string_property(device, "ProductType");
}

SWIPTERM_EXPORT char *remote_device_copy_os_version(Swipterm_remote_device *device) {
    return copy_string_property(device, "OSVersion");
}

SWIPTERM_EXPORT char *remote_device_copy_os_build(Swipterm_remote_device *device) {
    return copy_string_property(device, "BuildVersion");
}

SWIPTERM_EXPORT bool remote_device_copy_internal_build(Swipterm_remote_device *device) {
    xpc_object_t value = remote_device_copy_property(device, "AppleInternal");
    return value && xpc_get_type(value) == XPC_TYPE_BOOL && xpc_bool_get_value(value);
}

SWIPTERM_EXPORT uint64_t remote_device_get_xpc_remote_connection_version_flags(Swipterm_remote_device *device) {
    xpc_object_t value = remote_device_copy_property(device, "RemoteXPCVersionFlags");
    if (value && xpc_get_type(value) == XPC_TYPE_UINT64) {
        uint64_t flags = xpc_uint64_get_value(value);
        if ((flags >> 56) != 0 && (flags & 1ULL) == 0) {
            return flags;
        }
    }
    return DEFAULT_REMOTE_XPC_VERSION_FLAGS;
}

SWIPTERM_EXPORT uint64_t remote_device_get_xpc_remote_connection_mode_flags(Swipterm_remote_device *device) {
    uint32_t type = remote_device_get_type(device);
    return (type == REMOTE_DEVICE_TYPE_COREDEVICE_DEVICE || type == REMOTE_DEVICE_TYPE_COREDEVICE_HOST) ? 0x4ULL : 0ULL;
}

// MARK: - Services

SWIPTERM_EXPORT XPC_RETURNS_RETAINED xpc_object_t remote_device_copy_service_names(Swipterm_remote_device *device) {
    xpc_object_t array = xpc_array_create(NULL, 0);
    if (!device) {
        return array;
    }
    os_unfair_lock_lock(&device->_lock);
    NSDictionary *services = device->_services;
    os_unfair_lock_unlock(&device->_lock);
    for (NSString *name in services) {
        xpc_array_append_value(array, xpc_string_create(name.UTF8String));
    }
    return array;
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_service *remote_device_copy_service(Swipterm_remote_device *device,
                                                                                  const char *service_name) {
    if (!device || !service_name || !service_name[0]) {
        errno = EINVAL;
        return nil;
    }
    os_unfair_lock_lock(&device->_lock);
    NSDictionary *info = device->_services[@(service_name)];
    os_unfair_lock_unlock(&device->_lock);
    if (![info isKindOfClass:NSDictionary.class]) {
        errno = ESRCH;
        return nil;
    }
    return [[Swipterm_remote_service alloc] initWithDevice:device name:service_name info:info];
}

SWIPTERM_EXPORT int remote_service_set_connect_timeout(Swipterm_remote_service *service, uint32_t seconds) {
    service->_connectTimeout = seconds;
    return 0;
}

SWIPTERM_EXPORT int remote_service_set_keepalive(Swipterm_remote_service *service, bool enabled) {
    service->_keepalive = enabled;
    return 0;
}

SWIPTERM_EXPORT int remote_service_set_keepalive_time(Swipterm_remote_service *service, uint32_t seconds) {
    service->_keepaliveTime = seconds;
    return 0;
}

SWIPTERM_EXPORT int remote_service_set_keepcount(Swipterm_remote_service *service, uint32_t count) {
    service->_keepcount = count;
    return 0;
}

SWIPTERM_EXPORT int remote_service_set_keepinterval(Swipterm_remote_service *service, uint32_t seconds) {
    service->_keepinterval = seconds;
    return 0;
}

SWIPTERM_EXPORT int remote_service_create_connected_socket(Swipterm_remote_service *service) {
    if (!service || !service->_device || !service->_name) {
        errno = EINVAL;
        return -1;
    }
    Swipterm_remote_device *device = service->_device;
    os_unfair_lock_lock(&device->_lock);
    NSString *rsdName = device->_name ? @(device->_name) : @"";
    NSString *udid = device->_udid ?: @"";
    os_unfair_lock_unlock(&device->_lock);

    int control = device_open();
    if (control < 0) {
        errno = EAGAIN;
        return -1;
    }
    uint32_t timeout = service->_connectTimeout;
    if (timeout) {
        // Closing device.sock cancels the outstanding dial on the host.
        struct timeval limit = {.tv_sec = timeout};
        setsockopt(control, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
    }
    int fd = -1;
    errno = 0;
    NSDictionary *reply = device_rpc_on_fd(
        control,
        @{@"op" : @"connect_service",
          @"rsd_name" : rsdName,
          @"udid" : udid,
          @"service" : @(service->_name)},
        &fd);
    int error = errno;
    close(control);
    if (!reply) {
        errno = timeout && error == EAGAIN ? ETIMEDOUT : EAGAIN;
        return -1;
    }
    if (fd < 0) {
        int err = [reply[@"errno"] intValue];
        errno = err > 0 ? err : ECONNREFUSED;
        return -1;
    }
    int keepalive = service->_keepalive;
    if (keepalive >= 0) {
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keepalive, sizeof(keepalive));
    }

    const struct {
        int option;
        uint32_t value;
    } options[] = {
        {TCP_KEEPALIVE, service->_keepaliveTime},
        {TCP_KEEPCNT, service->_keepcount},
        {TCP_KEEPINTVL, service->_keepinterval},
    };

    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++) {
        if (options[i].value) {
            setsockopt(fd, IPPROTO_TCP, options[i].option, &options[i].value, sizeof(options[i].value));
        }
    }
    return fd;
}

SWIPTERM_EXPORT void remote_service_connect_socket(Swipterm_remote_service *service, dispatch_queue_t queue,
                                                   void (^callback)(int fd, int error)) {
    if (!callback) {
        return;
    }
    dispatch_queue_t target = queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    void (^cb)(int, int) = [callback copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int fd = remote_service_create_connected_socket(service);
        int err = fd >= 0 ? 0 : errno;
        dispatch_async(target, ^{ cb(fd, err); });
    });
}

SWIPTERM_EXPORT XPC_RETURNS_RETAINED xpc_object_t remote_service_copy_properties(Swipterm_remote_service *service) {
    return (service && service->_properties) ? xpc_copy(service->_properties) : nil;
}

SWIPTERM_EXPORT XPC_RETURNS_RETAINED xpc_object_t remote_service_copy_property(Swipterm_remote_service *service,
                                                                               const char *key) {
    if (!service || !service->_properties || !key) {
        return nil;
    }
    xpc_object_t value = xpc_dictionary_get_value(service->_properties, key);
    return value ? xpc_copy(value) : nil;
}

SWIPTERM_EXPORT bool remote_service_supports_feature(Swipterm_remote_service *service, const char *feature) {
    if (!service || !service->_properties || !feature) {
        return false;
    }
    xpc_object_t features = xpc_dictionary_get_value(service->_properties, "Features");
    if (!features || xpc_get_type(features) != XPC_TYPE_ARRAY) {
        return false;
    }
    size_t count = xpc_array_get_count(features);
    for (size_t i = 0; i < count; i++) {
        const char *entry = xpc_array_get_string(features, i);
        if (entry && strcmp(entry, feature) == 0) {
            return true;
        }
    }
    return false;
}

SWIPTERM_EXPORT const char *remote_service_get_name(Swipterm_remote_service *service) {
    return service ? service->_name : nullptr;
}

SWIPTERM_EXPORT NS_RETURNS_RETAINED Swipterm_remote_device *remote_service_copy_device(Swipterm_remote_service *service) {
    return service ? service->_device : nil;
}

SWIPTERM_EXPORT int64_t remote_service_get_version(Swipterm_remote_service *service) {
    return service ? xpc_dictionary_get_int64(service->_properties, "ServiceVersion") : 0;
}

SWIPTERM_EXPORT bool remote_service_should_encrypt_socket_data(Swipterm_remote_service *service) {
    if (!service || !remote_device_xpc_remote_connection_tls_enabled(service->_device) ||
        remote_device_get_messaging_protocol_version(service->_device) <= 4) {
        return false;
    }
    xpc_object_t encrypt = xpc_dictionary_get_value(service->_properties, "EncryptSocketData");
    return (!encrypt || xpc_get_type(encrypt) != XPC_TYPE_BOOL || xpc_bool_get_value(encrypt)) &&
           !xpc_dictionary_get_bool(service->_properties, "UsesRemoteXPC");
}

SWIPTERM_EXPORT uint64_t remote_service_get_xpc_remote_connection_version_flags(Swipterm_remote_service *service) {
    return service ? remote_device_get_xpc_remote_connection_version_flags(service->_device)
                   : DEFAULT_REMOTE_XPC_VERSION_FLAGS;
}

SWIPTERM_EXPORT void remote_service_listen_with_device(const char *service_name, dispatch_queue_t queue,
                                                       void (^handler)(Swipterm_remote_device *device, int fd)) {
    (void)service_name;
    (void)queue;
    (void)handler;
    errno = ENOTSUP;
}
