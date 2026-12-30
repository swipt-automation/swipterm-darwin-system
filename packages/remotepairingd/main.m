#import <Foundation/Foundation.h>
#import <xpc/xpc.h>

#include <os/lock.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <uuid/uuid.h>

#import "device_client.h"

// Codes and texts of RemotePairing.RemotePairingError (com.apple.dt.RemotePairingError).
enum {
    REMOTE_PAIRING_DEVICE_NOT_FOUND = 1000,
    REMOTE_PAIRING_CONNECTION_FAILED = 1001,
    REMOTE_PAIRING_PAIRING_FAILED = 1002,
    REMOTE_PAIRING_INVALID_OPERATION = 1005,
    REMOTE_PAIRING_RECORD_REMOVAL_FAILED = 1013,
    REMOTE_PAIRING_MAC_ADDRESS_UNAVAILABLE = 1020,
    REMOTE_PAIRING_NOT_CONNECTED_OVER_NETWORK = 1022,
    REMOTE_PAIRING_INVALID_INPUT = 1023,
    REMOTE_PAIRING_WAKE_ON_LAN_FAILED = 1024,
    REMOTE_PAIRING_ASSERTION_RELEASED = 1033,
};

static NSString *remote_pairing_error_text(int64_t code) {
    switch (code) {
    case REMOTE_PAIRING_DEVICE_NOT_FOUND:
        return @"The specified device was not found.";
    case REMOTE_PAIRING_CONNECTION_FAILED:
        return @"The system could not connect to this device.";
    case REMOTE_PAIRING_PAIRING_FAILED:
        return @"The system could not pair with this device.";
    case REMOTE_PAIRING_INVALID_OPERATION:
        return @"The device is not currently in a state to perform the requested operation.";
    case REMOTE_PAIRING_RECORD_REMOVAL_FAILED:
        return @"Failed to remove the pairing record.";
    case REMOTE_PAIRING_MAC_ADDRESS_UNAVAILABLE:
        return @"Failed to read the device's MAC address.";
    case REMOTE_PAIRING_NOT_CONNECTED_OVER_NETWORK:
        return @"A network connection to the device is required.";
    case REMOTE_PAIRING_INVALID_INPUT:
        return @"Invalid input.";
    case REMOTE_PAIRING_WAKE_ON_LAN_FAILED:
        return @"Failed to send wake on LAN message.";
    case REMOTE_PAIRING_ASSERTION_RELEASED:
        return @"Assertion released.";
    default:
        return nil;
    }
}

@interface RPPendingRPCs : NSObject
- (NSDictionary *)performRPC:(NSDictionary *)request;
- (NSDictionary *)performRPC:(NSDictionary *)request keepingFD:(int *)keptFD;
- (void)cancelAll;
@end

@implementation RPPendingRPCs {
    os_unfair_lock _lock;
    BOOL _canceled;
    NSMutableSet<NSNumber *> *_fds;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _fds = [NSMutableSet set];
    }
    return self;
}

- (NSDictionary *)performRPC:(NSDictionary *)request {
    return [self performRPC:request keepingFD:nullptr];
}

- (NSDictionary *)performRPC:(NSDictionary *)request keepingFD:(int *)keptFD {
    if (keptFD) {
        *keptFD = -1;
    }
    int fd = device_open();
    if (fd < 0) {
        return nil;
    }
    NSNumber *boxed = @(fd);
    os_unfair_lock_lock(&_lock);
    if (_canceled) {
        os_unfair_lock_unlock(&_lock);
        close(fd);
        return nil;
    }
    [_fds addObject:boxed];
    os_unfair_lock_unlock(&_lock);

    NSDictionary *reply = device_rpc_on_fd(fd, request, nullptr);

    os_unfair_lock_lock(&_lock);
    [_fds removeObject:boxed];
    os_unfair_lock_unlock(&_lock);
    if (keptFD && [reply[@"ok"] boolValue]) {
        *keptFD = fd;
    } else {
        close(fd);
    }
    return reply;
}

- (void)cancelAll {
    os_unfair_lock_lock(&_lock);
    _canceled = YES;
    for (NSNumber *boxed in _fds) {
        shutdown(boxed.intValue, SHUT_RDWR);
    }
    os_unfair_lock_unlock(&_lock);
}

@end

@interface RPDevicePeer : NSObject
@property(strong) xpc_connection_t connection;
@property(strong) RPPendingRPCs *pendingRPCs;
// Each assertion lives as long as the device.sock connection that acquired it.
@property(strong) NSMutableDictionary<NSString *, NSNumber *> *assertions;
@property NSUInteger pairingCount;
@property BOOL holdsPairingEndpoint;
@property BOOL closed;
@end

@implementation RPDevicePeer
- (instancetype)init {
    self = [super init];
    if (self) {
        _pendingRPCs = [RPPendingRPCs new];
        _assertions = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

@interface RPDeviceEntry : NSObject
@property(copy) NSString *udid;
@property(copy) NSDictionary *record;
@property uint64_t stateSeq;
@property uint64_t monotonicIdentifier;
@property(strong) dispatch_group_t pairingLifetime;
@property(strong) xpc_connection_t listener;
@property(strong) xpc_endpoint_t endpoint;
@property(strong) NSMutableArray<RPDevicePeer *> *peers;
@end

@implementation RPDeviceEntry
- (instancetype)init {
    self = [super init];
    if (self) {
        _pairingLifetime = dispatch_group_create();
        _peers = [NSMutableArray array];
    }
    return self;
}
@end

static dispatch_queue_t g_queue;
static NSMutableDictionary<NSString *, RPDeviceEntry *> *g_devices;
static NSMutableArray<xpc_connection_t> *g_browse_peers;
static NSMutableArray<dispatch_block_t> *g_pending_browses;
static NSMutableArray<RPDevicePeer *> *g_device_peers;
static NSUInteger g_pending_assertions;
// The host may invalidate an assertion before the reply that announces it arrives here.
static NSMutableDictionary<NSString *, xpc_object_t> *g_early_invalidations;
static NSMutableSet<NSString *> *g_listing;
static BOOL g_initial_listed;
static xpc_connection_t g_mach_listener;

// MARK: - Mercury XPC Wire Codec

static xpc_object_t mercury_wrap(const char *type_name, xpc_object_t value) XPC_RETURNS_RETAINED;
static xpc_object_t mercury_wrap(const char *type_name, xpc_object_t value) {
    xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(msg, "mangledTypeName", type_name);
    xpc_dictionary_set_value(msg, "value", value);
    return msg;
}

static xpc_object_t remote_pairing_nserror(int64_t code, NSString *description) XPC_RETURNS_RETAINED;
static xpc_object_t remote_pairing_nserror(int64_t code, NSString *description) {
    xpc_object_t err = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(err, "domain", "com.apple.dt.RemotePairingError");
    xpc_dictionary_set_int64(err, "code", code);
    xpc_object_t userInfo = xpc_dictionary_create(NULL, NULL, 0);
    NSString *text = description ?: remote_pairing_error_text(code);
    if (text) {
        xpc_dictionary_set_string(userInfo, "NSLocalizedDescription", text.UTF8String);
    }
    xpc_dictionary_set_value(err, "userInfo", userInfo);
    return err;
}

static xpc_object_t host_nserror(NSDictionary *message, int64_t fallback) XPC_RETURNS_RETAINED;
static xpc_object_t host_nserror(NSDictionary *message, int64_t fallback) {
    NSNumber *code = message[@"error_code"];
    if (![code isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)code) != CFNumberGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)code)) {
        code = message[@"code"];
    }
    int64_t number = [code isKindOfClass:NSNumber.class] ? code.longLongValue : fallback;
    NSString *description = device_string_or_nil(message, @"message") ?: device_string_or_nil(message, @"error");
    xpc_object_t err = remote_pairing_nserror(number, description);
    NSString *reason = device_string_or_nil(message, @"underlying");
    if (reason) {
        xpc_object_t userInfo = xpc_dictionary_get_value(err, "userInfo");
        if (userInfo) {
            xpc_dictionary_set_string(userInfo, "NSLocalizedFailureReason", reason.UTF8String);
        }
    }
    return err;
}

static void mercury_reply_value(xpc_connection_t peer, xpc_object_t request, xpc_object_t value) {
    xpc_object_t reply = xpc_dictionary_create_reply(request);
    if (!reply) {
        return;
    }
    xpc_dictionary_set_value(reply, "response", value);
    xpc_connection_send_message(peer, reply);
}

static void mercury_reply_empty(xpc_connection_t peer, xpc_object_t request) {
    mercury_reply_value(peer, request, xpc_dictionary_create(NULL, NULL, 0));
}

static void mercury_reply_error(xpc_connection_t peer, xpc_object_t request, xpc_object_t error) {
    xpc_object_t reply = xpc_dictionary_create_reply(request);
    if (!reply) {
        return;
    }
    xpc_dictionary_set_value(reply, "error", error);
    xpc_connection_send_message(peer, reply);
}

static void mercury_reply_unregistered(xpc_connection_t peer, xpc_object_t request) {
    mercury_reply_error(peer, request, mercury_wrap("Mercury.CodableDispatcherError", xpc_int64_create(0)));
}

static xpc_object_t encode_rsd_device_info(NSString *name, NSString *uuidString) XPC_RETURNS_RETAINED;
static xpc_object_t encode_rsd_device_info(NSString *name, NSString *uuidString) {
    uuid_t raw;
    if (!name || !device_parse_uuid(uuidString, raw)) {
        return nil;
    }
    xpc_object_t info = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(info, "name", name.UTF8String);
    xpc_dictionary_set_uuid(info, "uuid", raw);
    return info;
}

static BOOL is_connected(NSDictionary *record) {
    return [device_string_or_nil(record, @"connection_state") isEqualToString:@"connected"];
}

static BOOL is_unavailable(NSDictionary *record) {
    NSString *state = device_string_or_nil(record, @"connection_state");
    return !state || [state isEqualToString:@"unavailable"];
}

// RemotePairing encodes ConnectionState / AuthenticationState using EnumAssociatedValueCodingKeys ("rawCase", "value").
static xpc_object_t encode_connection_state(NSDictionary *record) XPC_RETURNS_RETAINED;
static xpc_object_t encode_connection_state(NSDictionary *record) {
    xpc_object_t state = xpc_dictionary_create(NULL, NULL, 0);
    NSString *conn = device_string_or_nil(record, @"connection_state") ?: @"unavailable";
    bool physical = [record[@"attached_physically"] boolValue];
    if ([conn isEqualToString:@"connected"]) {
        xpc_object_t rsdInfo =
            encode_rsd_device_info(device_string_or_nil(record, @"rsd_name"), device_string_or_nil(record, @"rsd_uuid"));
        if (rsdInfo) {
            xpc_object_t val = xpc_dictionary_create(NULL, NULL, 0);
            xpc_dictionary_set_value(val, "rsdDeviceInfo", rsdInfo);
            xpc_dictionary_set_bool(val, "attachedPhysically", physical);
            xpc_dictionary_set_string(state, "rawCase", "connected");
            xpc_dictionary_set_value(state, "value", val);
            return state;
        }
        conn = @"available";
    }
    if ([conn isEqualToString:@"available"]) {
        xpc_dictionary_set_string(state, "rawCase", "available");
        xpc_dictionary_set_bool(state, "value", physical);
        return state;
    }
    xpc_dictionary_set_string(state, "rawCase", "unavailable");
    return state;
}

static xpc_object_t encode_auth_state(NSDictionary *record) XPC_RETURNS_RETAINED;
static xpc_object_t encode_auth_state(NSDictionary *record) {
    xpc_object_t state = xpc_dictionary_create(NULL, NULL, 0);
    NSString *auth = device_string_or_nil(record, @"auth_state") ?: @"unauthenticated";
    if ([auth isEqualToString:@"authenticated"]) {
        // RemotePairing.AuthenticationType: 0 is a shared Apple account, 1 a pairing record.
        xpc_dictionary_set_string(state, "rawCase", "authenticated");
        xpc_dictionary_set_int64(state, "value", 1);
    } else if ([auth isEqualToString:@"manual_pairing_in_progress"]) {
        xpc_dictionary_set_string(state, "rawCase", "manualPairingInProgress");
    } else {
        xpc_dictionary_set_string(state, "rawCase", "unauthenticated");
    }
    return state;
}

static NSDictionary *decode_plist_b64(NSDictionary *record, NSString *key) {
    NSString *b64 = device_string_or_nil(record, key);
    NSData *raw = b64 ? [[NSData alloc] initWithBase64EncodedString:b64 options:0] : nil;
    if (raw.length == 0) {
        return nil;
    }
    id parsed = [NSPropertyListSerialization propertyListWithData:raw options:NSPropertyListImmutable format:NULL error:nil];
    return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
}

static NSData *encode_device_kvs_data(NSDictionary *record, NSString *udid, NSString *name) {
    // RemotePairing.DeviceKeyValueStore keys the lockdown global domain with the literal "NULL".
    NSMutableDictionary *domains = [decode_plist_b64(record, @"lockdown_bplist_b64") mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *nullDomain = [domains[@"NULL"] isKindOfClass:NSDictionary.class] ? [domains[@"NULL"] mutableCopy]
                                                                                       : [NSMutableDictionary dictionary];
    NSDictionary *props = decode_plist_b64(record, @"properties_bplist_b64");

    static NSString *const kDirectKeys[] = {
        @"ProductName",
        @"ProductType",
        @"BuildVersion",
        @"SupplementalBuildVersion",
        @"ProductVersion",
        @"HumanReadableProductVersionString",
        @"ProductVersionExtra",
        @"CPUArchitecture",
        @"DeviceSupportsLockdown",
        @"SupportedDeviceFamilies",
        @"RunnableArchitectures",
        @"DeviceClass",
        @"SerialNumber",
        @"UniqueDeviceID",
        @"UniqueChipID",
        @"IsVirtualDevice",
        @"HardwareModel",
        @"HWModelStr",
        @"DeviceColor",
        @"DeviceEnclosureColor",
        @"MobileDeviceMinimumVersion",
        @"ReleaseType",
    };
    if (props) {
        for (size_t i = 0; i < sizeof(kDirectKeys) / sizeof(kDirectKeys[0]); i++) {
            NSString *key = kDirectKeys[i];
            id value = props[key];
            if (value && !nullDomain[key]) {
                nullDomain[key] = value;
            }
        }
        NSString *hwModel = [props[@"HWModel"] isKindOfClass:NSString.class] ? props[@"HWModel"] : nil;
        if (hwModel.length > 0) {
            if (!nullDomain[@"HardwareModel"]) {
                nullDomain[@"HardwareModel"] = hwModel;
            }
            if (!nullDomain[@"HWModelStr"]) {
                nullDomain[@"HWModelStr"] = hwModel;
            }
        }
        NSString *osVersion = [props[@"OSVersion"] isKindOfClass:NSString.class] ? props[@"OSVersion"] : nil;
        if (osVersion.length > 0) {
            if (!nullDomain[@"ProductVersion"]) {
                nullDomain[@"ProductVersion"] = osVersion;
            }
            if (!nullDomain[@"HumanReadableProductVersionString"]) {
                nullDomain[@"HumanReadableProductVersionString"] = osVersion;
            }
        }
    }

    NSString *model = device_string_or_nil(record, @"model");
    if (model && !nullDomain[@"ProductType"]) {
        nullDomain[@"ProductType"] = model;
    }
    if (udid.length > 0 && !nullDomain[@"UniqueDeviceID"]) {
        nullDomain[@"UniqueDeviceID"] = udid;
    }
    uint64_t ecid = [record[@"ecid"] unsignedLongLongValue];
    if (ecid > 0 && !nullDomain[@"UniqueChipID"]) {
        nullDomain[@"UniqueChipID"] = @(ecid);
    }
    if (name.length > 0) {
        nullDomain[@"DeviceName"] = name;
        nullDomain[@"UserAssignedDeviceName"] = name;
    }
    if (!nullDomain[@"IsVirtualDevice"]) {
        nullDomain[@"IsVirtualDevice"] = @NO;
    }
    domains[@"NULL"] = nullDomain;
    return [NSPropertyListSerialization dataWithPropertyList:domains
                                                      format:NSPropertyListBinaryFormat_v1_0
                                                     options:0
                                                       error:nil];
}

static xpc_object_t encode_device_info(RPDeviceEntry *entry, NSString *resolvedUDID) XPC_RETURNS_RETAINED;
static xpc_object_t encode_device_info(RPDeviceEntry *entry, NSString *resolvedUDID) {
    NSDictionary *record = entry.record;
    NSDictionary *state = record;
    if (resolvedUDID) {
        state = @{@"connection_state" : @"available", @"attached_physically" : @NO, @"auth_state" : @"authenticated"};
    }
    xpc_object_t info = xpc_dictionary_create(NULL, NULL, 0);
    NSString *name = device_string_or_nil(record, @"name") ?: entry.udid;
    xpc_dictionary_set_string(info, "name", name.UTF8String);
    xpc_object_t connectionState = encode_connection_state(state);
    xpc_dictionary_set_value(info, "connectionState", connectionState);
    xpc_dictionary_set_bool(info, "networkAdvertActive", [record[@"network_advert_active"] boolValue]);
    xpc_dictionary_set_value(info, "authState", encode_auth_state(state));
    xpc_dictionary_set_string(info, "udid", entry.udid.UTF8String);
    bool wirelesslyPairable = resolvedUDID || [record[@"is_wirelessly_pairable"] boolValue];
    xpc_dictionary_set_bool(info, "isWirelesslyPairableDevice", wirelesslyPairable);
    // RemotePairing drops DeviceInfo updates unless monotonicIdentifier strictly increases.
    xpc_dictionary_set_uint64(info, "monotonicIdentifier", ++entry.monotonicIdentifier);
    xpc_dictionary_set_bool(info, "virtual",
                            [decode_plist_b64(record, @"properties_bplist_b64")[@"IsVirtualDevice"] boolValue]);
    xpc_dictionary_set_value(info, "endpoint", entry.endpoint);

    NSData *kvsData = encode_device_kvs_data(record, entry.udid, name);
    if (kvsData.length > 0) {
        xpc_dictionary_set_data(info, "deviceKVSData", kvsData.bytes, kvsData.length);
    }

    NSString *model = device_string_or_nil(record, @"model");
    if (model) {
        xpc_dictionary_set_string(info, "model", model.UTF8String);
    }
    // RemotePairing.WirelessConnectivity: 1 is the local network, 3 is every medium.
    int64_t wireless = wirelesslyPairable ? 3 : [record[@"wireless_connectivity"] longLongValue];
    if (wireless > 0) {
        xpc_dictionary_set_int64(info, "wirelessConnectivity", wireless);
    }
    uint64_t ecid = [record[@"ecid"] unsignedLongLongValue];
    if (ecid > 0) {
        xpc_dictionary_set_uint64(info, "ecid", ecid);
    }
    if (strcmp(xpc_dictionary_get_string(connectionState, "rawCase"), "connected") == 0) {
        NSString *transport = device_string_or_nil(record, @"transport_protocol");
        if (transport) {
            xpc_dictionary_set_string(info, "transportProtocolType", transport.UTF8String);
        }
        NSString *tunnelIP = device_string_or_nil(record, @"tunnel_ip");
        if (tunnelIP) {
            xpc_dictionary_set_string(info, "tunnelDeviceAddress", tunnelIP.UTF8String);
        }
    }
    if (wirelesslyPairable) {
        xpc_object_t pairableInfo = xpc_dictionary_create(NULL, NULL, 0);
        if (resolvedUDID) {
            xpc_dictionary_set_string(pairableInfo, "resolvedUDID", resolvedUDID.UTF8String);
        }
        xpc_dictionary_set_value(info, "wirelesslyPairableDeviceInfo", pairableInfo);
    }
    int64_t wireVersion = [record[@"wire_protocol_version"] longLongValue];
    if (wireVersion > 0) {
        xpc_dictionary_set_int64(info, "wireProtocolVersion", wireVersion);
    }
    return info;
}

static xpc_object_t make_device_found_event(RPDeviceEntry *entry) XPC_RETURNS_RETAINED;
static xpc_object_t make_device_found_event(RPDeviceEntry *entry) {
    xpc_object_t cmd = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(cmd, "deviceInfo", encode_device_info(entry, nil));
    xpc_object_t arg = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(arg, "_0", cmd);
    xpc_object_t body = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(body, "deviceFound", arg);
    return mercury_wrap("RemotePairing.ServiceEvent", body);
}

static xpc_object_t make_simple_service_event(const char *case_name) XPC_RETURNS_RETAINED;
static xpc_object_t make_simple_service_event(const char *case_name) {
    xpc_object_t body = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(body, case_name, xpc_dictionary_create(NULL, NULL, 0));
    return mercury_wrap("RemotePairing.ServiceEvent", body);
}

static BOOL apply_record(RPDeviceEntry *entry, NSDictionary *record) {
    uint64_t seq = [record[@"state_seq"] isKindOfClass:NSNumber.class] ? [record[@"state_seq"] unsignedLongLongValue] : 0;
    if (![device_string_or_nil(record, @"udid") isEqualToString:entry.udid] || seq < entry.stateSeq ||
        [record isEqualToDictionary:entry.record]) {
        return NO;
    }
    entry.stateSeq = seq;
    entry.record = record;
    return YES;
}

static void publish_state(RPDeviceEntry *entry) {
    if (entry.peers.count == 0) {
        return;
    }
    xpc_object_t event = make_device_found_event(entry);
    for (RPDevicePeer *peer in entry.peers) {
        xpc_connection_send_message(peer.connection, event);
    }
}

static void end_assertion(NSNumber *fd);
static void send_invalidation(RPDevicePeer *peer, NSArray<NSString *> *identifiers, xpc_object_t error);

// An unavailable device leaves remotepairingd; when it comes back it is a new device with a new endpoint.
static void retire_device(RPDeviceEntry *entry) {
    [g_devices removeObjectForKey:entry.udid];
    for (RPDevicePeer *peer in entry.peers) {
        if (peer.assertions.count > 0) {
            NSArray<NSString *> *owned = peer.assertions.allKeys;
            for (NSNumber *fd in peer.assertions.allValues) {
                end_assertion(fd);
            }
            [peer.assertions removeAllObjects];
            send_invalidation(peer, owned, remote_pairing_nserror(REMOTE_PAIRING_CONNECTION_FAILED, nil));
        }
    }
    publish_state(entry);
    // The host can remove the wireless candidate before its pair RPC returns the hardware UDID.
    dispatch_group_notify(entry.pairingLifetime, g_queue, ^{ xpc_connection_cancel(entry.listener); });
}

static void update_device(RPDeviceEntry *entry, NSDictionary *record) {
    if (!apply_record(entry, record)) {
        return;
    }
    if (is_unavailable(record)) {
        retire_device(entry);
    } else {
        publish_state(entry);
    }
}

// MARK: - Assertions

static void end_assertion(NSNumber *fd) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ close(fd.intValue); });
}

static void send_invalidation(RPDevicePeer *peer, NSArray<NSString *> *identifiers, xpc_object_t error) {
    xpc_object_t ids = xpc_array_create(NULL, 0);
    for (NSString *identifier in identifiers) {
        uuid_t parsed;
        if (device_parse_uuid(identifier, parsed)) {
            xpc_array_append_value(ids, xpc_uuid_create(parsed));
        }
    }
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(payload, "assertionIdentifiers", ids);
    xpc_dictionary_set_value(payload, "error", error);
    xpc_object_t body = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(body, "tunnelUsageAssertionsInvalidated", payload);
    xpc_connection_send_message(peer.connection, mercury_wrap("RemotePairing.ServiceEvent", body));
}

static void handle_assertions_invalidated(NSDictionary *msg) {
    NSMutableSet<NSString *> *invalidated = [NSMutableSet set];
    xpc_object_t error = host_nserror(msg, REMOTE_PAIRING_CONNECTION_FAILED);
    for (id item in [msg[@"assertion_ids"] isKindOfClass:NSArray.class] ? msg[@"assertion_ids"] : @[]) {
        if ([item isKindOfClass:NSString.class]) {
            [invalidated addObject:[item lowercaseString]];
        }
    }
    if (g_pending_assertions > 0) {
        for (NSString *identifier in invalidated) {
            g_early_invalidations[identifier] = error;
        }
    }
    for (RPDevicePeer *peer in g_device_peers) {
        NSMutableArray<NSString *> *owned = [NSMutableArray array];
        for (NSString *identifier in peer.assertions.allKeys) {
            if ([invalidated containsObject:identifier]) {
                [owned addObject:identifier];
                end_assertion(peer.assertions[identifier]);
                [peer.assertions removeObjectForKey:identifier];
            }
        }
        if (owned.count > 0) {
            send_invalidation(peer, owned, error);
        }
    }
}

static void finish_assertion(RPDeviceEntry *entry, RPDevicePeer *peer, xpc_object_t request, NSDictionary *reply, int fd) {
    NSString *identifier = device_string_or_nil(reply, @"assertion_id").lowercaseString;
    xpc_object_t invalidationError = identifier ? g_early_invalidations[identifier] : nil;
    if (--g_pending_assertions == 0) {
        [g_early_invalidations removeAllObjects];
    }
    if (fd < 0) {
        if (!peer.closed) {
            mercury_reply_error(peer.connection, request, host_nserror(reply, REMOTE_PAIRING_CONNECTION_FAILED));
        }
        return;
    }
    BOOL current = g_devices[entry.udid] == entry;
    if (current && !invalidationError && [reply[@"device"] isKindOfClass:NSDictionary.class]) {
        update_device(entry, reply[@"device"]);
    }
    uuid_t uuid;
    NSString *tunnelIP = device_string_or_nil(entry.record, @"tunnel_ip");
    xpc_object_t rsdInfo =
        encode_rsd_device_info(device_string_or_nil(entry.record, @"rsd_name"), device_string_or_nil(entry.record, @"rsd_uuid"));
    if (peer.closed || !current || invalidationError || !is_connected(entry.record) || !tunnelIP || !rsdInfo ||
        !device_parse_uuid(identifier, uuid)) {
        end_assertion(@(fd));
        if (!peer.closed) {
            int64_t fallback = current ? REMOTE_PAIRING_CONNECTION_FAILED : REMOTE_PAIRING_DEVICE_NOT_FOUND;
            mercury_reply_error(peer.connection, request, invalidationError ?: host_nserror(reply, fallback));
        }
        return;
    }
    peer.assertions[identifier] = @(fd);

    xpc_object_t info = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(info, "rsdDeviceInfo", rsdInfo);
    xpc_dictionary_set_string(info, "tunnelIPAddress", tunnelIP.UTF8String);
    xpc_object_t result = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uuid(result, "assertionIdentifier", uuid);
    xpc_dictionary_set_value(result, "info", info);
    xpc_dictionary_set_value(result, "newDeviceState", encode_device_info(entry, nil));
    mercury_reply_value(peer.connection, request, result);
}

static void release_assertion(RPDeviceEntry *entry, RPDevicePeer *peer, xpc_object_t request, NSString *identifier) {
    NSNumber *fd = peer.assertions[identifier];
    if (!fd) {
        mercury_reply_empty(peer.connection, request);
        return;
    }
    [peer.assertions removeObjectForKey:identifier];
    NSString *udid = entry.udid;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        device_rpc_on_fd(fd.intValue, @{@"op" : @"release_assertion", @"udid" : udid, @"assertion_id" : identifier}, nullptr);
        NSDictionary *reply = device_rpc_on_fd(fd.intValue, @{@"op" : @"get_device", @"udid" : udid}, nullptr);
        close(fd.intValue);
        dispatch_async(g_queue, ^{
            if (g_devices[udid] == entry && [reply[@"device"] isKindOfClass:NSDictionary.class]) {
                update_device(entry, reply[@"device"]);
            }
            if (!peer.closed) {
                send_invalidation(peer, @[ identifier ], remote_pairing_nserror(REMOTE_PAIRING_ASSERTION_RELEASED, nil));
                mercury_reply_empty(peer.connection, request);
            }
        });
    });
}

// MARK: - Per-Device Anonymous Endpoint

static void close_device_peer(RPDeviceEntry *entry, RPDevicePeer *peer) {
    if (peer.closed) {
        return;
    }
    peer.closed = YES;
    [entry.peers removeObject:peer];
    [g_device_peers removeObject:peer];
    [peer.pendingRPCs cancelAll];
    if (peer.holdsPairingEndpoint) {
        dispatch_group_leave(entry.pairingLifetime);
    }
    for (NSNumber *fd in peer.assertions.allValues) {
        end_assertion(fd);
    }
    [peer.assertions removeAllObjects];
    if (peer.pairingCount > 0) {
        NSString *udid = entry.udid;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            device_rpc(@{@"op" : @"cancel_pair", @"udid" : udid}, nullptr);
        });
    }
}

static void reply_device_rpc(RPDevicePeer *peer, xpc_object_t request, NSDictionary *reply, int64_t fallback,
                             RPDeviceEntry *entry, BOOL pairingCandidate) {
    if (peer.closed) {
        return;
    }
    if (![reply[@"ok"] boolValue]) {
        mercury_reply_error(peer.connection, request, host_nserror(reply, fallback));
        return;
    }
    if (!entry) {
        mercury_reply_empty(peer.connection, request);
        return;
    }
    NSDictionary *record = [reply[@"device"] isKindOfClass:NSDictionary.class] ? reply[@"device"] : nil;
    NSString *recordUDID = device_string_or_nil(record, @"udid");
    if ([recordUDID isEqualToString:entry.udid]) {
        if (g_devices[entry.udid] == entry) {
            update_device(entry, record);
        }
        mercury_reply_value(peer.connection, request, encode_device_info(entry, nil));
    } else if (pairingCandidate && recordUDID) {
        // Canceling the listener can invalidate the endpoint even after XPC has sent the reply.
        if (!peer.holdsPairingEndpoint) {
            peer.holdsPairingEndpoint = YES;
            dispatch_group_enter(entry.pairingLifetime);
        }
        mercury_reply_value(peer.connection, request, encode_device_info(entry, recordUDID));
    } else {
        mercury_reply_error(peer.connection, request, host_nserror(reply, REMOTE_PAIRING_DEVICE_NOT_FOUND));
    }
}

static void perform_device_rpc(RPDevicePeer *peer, xpc_object_t request, NSDictionary *message, int64_t fallback,
                               RPDeviceEntry *responseDevice) {
    BOOL pairing = [message[@"op"] isEqual:@"pair"];
    BOOL pairingCandidate = pairing && [responseDevice.record[@"is_wirelessly_pairable"] boolValue];
    if (pairingCandidate) {
        dispatch_group_enter(responseDevice.pairingLifetime);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *reply = [peer.pendingRPCs performRPC:message];
        if (responseDevice && [reply[@"ok"] boolValue] && ![reply[@"device"] isKindOfClass:NSDictionary.class]) {
            reply = [peer.pendingRPCs performRPC:@{@"op" : @"get_device", @"udid" : message[@"udid"]}];
        }
        dispatch_async(g_queue, ^{
            if (pairing && peer.pairingCount > 0) {
                peer.pairingCount--;
            }
            reply_device_rpc(peer, request, reply, fallback, responseDevice, pairingCandidate);
            if (pairingCandidate) {
                xpc_connection_send_barrier(peer.connection,
                                            ^{ dispatch_group_leave(responseDevice.pairingLifetime); });
            }
        });
    });
}

static void handle_device_message(RPDeviceEntry *entry, RPDevicePeer *peer, xpc_object_t event) {
    xpc_connection_t connection = peer.connection;
    const char *typeName = xpc_dictionary_get_string(event, "mangledTypeName");
    xpc_object_t value = xpc_dictionary_get_value(event, "value");
    if (!typeName || !value || xpc_get_type(value) != XPC_TYPE_DICTIONARY) {
        mercury_reply_unregistered(connection, event);
        return;
    }
    NSString *udid = entry.udid;

    if (strcmp(typeName, "RemotePairing.DeviceCheckInRequest") == 0) {
        xpc_object_t expectedConn = xpc_dictionary_get_value(value, "expectedConnectionState");
        xpc_object_t expectedAuth = xpc_dictionary_get_value(value, "expectedAuthState");
        if (!expectedConn || !expectedAuth || !xpc_equal(expectedConn, encode_connection_state(entry.record)) ||
            !xpc_equal(expectedAuth, encode_auth_state(entry.record))) {
            xpc_connection_send_message(connection, make_device_found_event(entry));
        }
        mercury_reply_empty(connection, event);
        return;
    }

    if (strcmp(typeName, "RemotePairing.CreateAssertionCommand") == 0) {
        if (g_devices[udid] != entry) {
            mercury_reply_error(connection, event, remote_pairing_nserror(REMOTE_PAIRING_DEVICE_NOT_FOUND, nil));
            return;
        }
        NSMutableDictionary *message =
            [@{@"op" : @"acquire_assertion",
               @"udid" : udid,
               @"bound_to_connection" : @YES} mutableCopy];
        xpc_object_t flags = xpc_dictionary_get_value(value, "flags");
        if (flags && xpc_get_type(flags) == XPC_TYPE_INT64) {
            message[@"flags"] = @(xpc_int64_get_value(flags));
        } else if (flags && xpc_get_type(flags) == XPC_TYPE_UINT64) {
            message[@"flags"] = @((int64_t)xpc_uint64_get_value(flags));
        }
        g_pending_assertions++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int fd = -1;
            NSDictionary *reply = [peer.pendingRPCs performRPC:message keepingFD:&fd];
            dispatch_async(g_queue, ^{ finish_assertion(entry, peer, event, reply, fd); });
        });
        return;
    }

    if (strcmp(typeName, "RemotePairing.ReleaseAssertionRequest") == 0) {
        const uint8_t *raw = xpc_dictionary_get_uuid(value, "assertionIdentifier");
        if (!raw) {
            mercury_reply_error(connection, event, remote_pairing_nserror(REMOTE_PAIRING_INVALID_INPUT, nil));
            return;
        }
        uuid_string_t identifier;
        uuid_unparse_lower(raw, identifier);
        release_assertion(entry, peer, event, @(identifier));
        return;
    }

    if (strcmp(typeName, "RemotePairing.InitiatePairingCommand") == 0) {
        peer.pairingCount++;
        perform_device_rpc(
            peer, event, @{
                @"op" : @"pair",
                @"udid" : udid,
                @"require_non_interactive" : @(xpc_dictionary_get_bool(value, "requireNonInteractive"))
            },
            REMOTE_PAIRING_PAIRING_FAILED, entry);
        return;
    }

    if (strcmp(typeName, "RemotePairing.AttemptPairingPinCommand") == 0) {
        const char *pin = xpc_dictionary_get_string(value, "pinAttempt");
        if (!pin) {
            mercury_reply_error(connection, event, remote_pairing_nserror(REMOTE_PAIRING_INVALID_INPUT, nil));
            return;
        }
        perform_device_rpc(peer, event, @{@"op" : @"attempt_pin", @"udid" : udid, @"pin" : @(pin)},
                           REMOTE_PAIRING_PAIRING_FAILED, nil);
        return;
    }

    if (strcmp(typeName, "RemotePairing.CancelPairingCommand") == 0) {
        perform_device_rpc(peer, event, @{@"op" : @"cancel_pair", @"udid" : udid}, REMOTE_PAIRING_INVALID_OPERATION,
                           entry);
        return;
    }

    if (strcmp(typeName, "RemotePairing.UnpairRequest") == 0) {
        perform_device_rpc(peer, event, @{@"op" : @"unpair", @"udid" : udid}, REMOTE_PAIRING_RECORD_REMOVAL_FAILED,
                           entry);
        return;
    }

    if (strcmp(typeName, "RemotePairing.PopulateDeviceMetadataRequest") == 0) {
        perform_device_rpc(peer, event, @{@"op" : @"populate_metadata", @"udid" : udid},
                           REMOTE_PAIRING_INVALID_OPERATION, entry);
        return;
    }

    if (strcmp(typeName, "RemotePairing.CreateWakeupTokenCommand") == 0) {
        // A token carries the device's MAC address, which iOS hides from the host app.
        BOOL overNetwork = !is_unavailable(entry.record) && ![entry.record[@"attached_physically"] boolValue];
        mercury_reply_error(
            connection, event,
            overNetwork
                ? remote_pairing_nserror(REMOTE_PAIRING_MAC_ADDRESS_UNAVAILABLE,
                                         @"Cannot produce wakeup token because MAC address is not available.")
                : remote_pairing_nserror(REMOTE_PAIRING_NOT_CONNECTED_OVER_NETWORK,
                                         @"Cannot produce wakeup token because the device is not connected over the network."));
        return;
    }

    mercury_reply_unregistered(connection, event);
}

static void accept_device_peer(RPDeviceEntry *entry, xpc_connection_t connection) {
    RPDevicePeer *peer = [RPDevicePeer new];
    peer.connection = connection;
    [entry.peers addObject:peer];
    [g_device_peers addObject:peer];
    xpc_connection_set_target_queue(connection, g_queue);
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_DICTIONARY) {
            handle_device_message(entry, peer, event);
        } else {
            close_device_peer(entry, peer);
        }
    });
    xpc_connection_activate(connection);
}

static void discover_device(NSDictionary *record) {
    RPDeviceEntry *entry = [RPDeviceEntry new];
    entry.udid = record[@"udid"];
    apply_record(entry, record);
    entry.listener = xpc_connection_create(NULL, g_queue);
    __weak RPDeviceEntry *weakEntry = entry;
    xpc_connection_set_event_handler(entry.listener, ^(xpc_object_t event) {
        RPDeviceEntry *strongEntry = weakEntry;
        if (strongEntry && xpc_get_type(event) == XPC_TYPE_CONNECTION) {
            accept_device_peer(strongEntry, event);
        }
    });
    xpc_connection_activate(entry.listener);
    entry.endpoint = xpc_endpoint_create(entry.listener);
    g_devices[entry.udid] = entry;
    for (xpc_connection_t browser in g_browse_peers) {
        xpc_connection_send_message(browser, make_device_found_event(entry));
    }
}

// MARK: - Host Events

static void send_to_pairing_peers(NSString *udid, xpc_object_t event) {
    for (RPDevicePeer *peer in g_devices[udid].peers) {
        if (peer.pairingCount > 0) {
            xpc_connection_send_message(peer.connection, event);
        }
    }
}

static void finish_listing(void) {
    for (NSString *udid in g_listing ? g_devices.allKeys : @[]) {
        if (![g_listing containsObject:udid]) {
            RPDeviceEntry *entry = g_devices[udid];
            NSMutableDictionary *record = [entry.record mutableCopy];
            record[@"connection_state"] = @"unavailable";
            update_device(entry, record);
        }
    }
    g_listing = nil;
    g_initial_listed = YES;
    NSArray<dispatch_block_t> *pending = [g_pending_browses copy];
    [g_pending_browses removeAllObjects];
    for (dispatch_block_t browse in pending) {
        browse();
    }
}

static void handle_host_event(NSDictionary *msg) {
    NSString *event = device_string_or_nil(msg, @"event");
    NSString *udid = device_string_or_nil(msg, @"udid");
    if ([event isEqualToString:@"device_found"] || [event isEqualToString:@"device_updated"]) {
        NSDictionary *record = [msg[@"device"] isKindOfClass:NSDictionary.class] ? msg[@"device"] : nil;
        NSString *recordUDID = device_string_or_nil(record, @"udid");
        if (!recordUDID) {
            return;
        }
        [g_listing addObject:recordUDID];
        RPDeviceEntry *entry = g_devices[recordUDID];
        if (entry) {
            update_device(entry, record);
        } else if (!is_unavailable(record)) {
            discover_device(record);
        }
    } else if ([event isEqualToString:@"all_listed"]) {
        finish_listing();
    } else if ([event isEqualToString:@"device_removed"]) {
        RPDeviceEntry *entry = udid ? g_devices[udid] : nil;
        if (entry) {
            NSMutableDictionary *record = [entry.record mutableCopy];
            record[@"connection_state"] = @"unavailable";
            update_device(entry, record);
        }
    } else if ([event isEqualToString:@"awaiting_user_consent"]) {
        if (udid) {
            send_to_pairing_peers(udid, make_simple_service_event("awaitingUserConsent"));
        }
    } else if ([event isEqualToString:@"pairing_challenge"]) {
        xpc_object_t challenge = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_bool(challenge, "lastAttemptIncorrect", [msg[@"last_attempt_incorrect"] boolValue]);
        int64_t throttle = [msg[@"throttle_seconds"] longLongValue];
        if (throttle > 0) {
            xpc_dictionary_set_int64(challenge, "throttleSeconds", throttle);
        }
        xpc_object_t arg = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_value(arg, "_0", challenge);
        xpc_object_t body = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_value(body, "pairingChallenge", arg);
        if (udid) {
            send_to_pairing_peers(udid, mercury_wrap("RemotePairing.ServiceEvent", body));
        }
    } else if ([event isEqualToString:@"assertions_invalidated"]) {
        handle_assertions_invalidated(msg);
    }
}

static void start_watch_loop(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            int fd = device_open();
            int openErr = fd < 0 ? errno : 0;
            if (fd < 0 || !device_send_json(fd, @{@"op" : @"watch_devices", @"current_only" : @NO})) {
                if (fd >= 0) {
                    close(fd);
                }
                dispatch_async(g_queue, ^{
                    if (!g_initial_listed) {
                        finish_listing();
                    }
                });
                if (openErr == ENOSYS) {
                    return;
                }
                usleep(500000);
                continue;
            }
            dispatch_async(g_queue, ^{
                g_listing = [NSMutableSet set];
                // A restarted host counts state_seq from the beginning.
                for (RPDeviceEntry *entry in g_devices.allValues) {
                    entry.stateSeq = 0;
                }
            });
            for (;;) {
                @autoreleasepool {
                    NSDictionary *msg = device_recv_json(fd, nullptr);
                    if (!msg) {
                        break;
                    }
                    dispatch_async(g_queue, ^{ handle_host_event(msg); });
                }
            }
            close(fd);
            usleep(250000);
        }
    });
}

// MARK: - Top-Level Mach Service

static void start_beaconing_session(xpc_connection_t peer, xpc_object_t request, xpc_endpoint_t clientEndpoint,
                                    int fd) {
    xpc_connection_t client = xpc_connection_create_from_endpoint(clientEndpoint);
    __block int streamFD = fd;
    xpc_connection_set_target_queue(client, g_queue);
    xpc_connection_set_event_handler(client, ^(xpc_object_t event) {
        if (event == XPC_ERROR_CONNECTION_INVALID || event == XPC_ERROR_CONNECTION_INTERRUPTED) {
            if (streamFD >= 0) {
                shutdown(streamFD, SHUT_RDWR);
            }
        }
    });
    xpc_connection_activate(client);
    mercury_reply_empty(peer, request);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            @autoreleasepool {
                NSDictionary *msg = device_recv_json(fd, nullptr);
                if (!msg) {
                    break;
                }
                NSString *event = device_string_or_nil(msg, @"event");
                xpc_object_t body = xpc_dictionary_create(NULL, NULL, 0);
                if ([event isEqualToString:@"show_pin"]) {
                    xpc_object_t show = xpc_dictionary_create(NULL, NULL, 0);
                    NSString *pin = device_string_or_nil(msg, @"pin") ?: @"";
                    xpc_dictionary_set_string(show, "pin", pin.UTF8String);
                    NSString *sender = device_string_or_nil(msg, @"sending_device");
                    if (sender) {
                        xpc_dictionary_set_string(show, "sendingDevice", sender.UTF8String);
                    }
                    xpc_dictionary_set_value(body, "show", show);
                } else if ([event isEqualToString:@"success"]) {
                    xpc_dictionary_set_value(body, "success", xpc_dictionary_create(NULL, NULL, 0));
                } else if ([event isEqualToString:@"failure"]) {
                    xpc_object_t fail = xpc_dictionary_create(NULL, NULL, 0);
                    xpc_dictionary_set_value(fail, "error", host_nserror(msg, REMOTE_PAIRING_PAIRING_FAILED));
                    xpc_dictionary_set_value(body, "failure", fail);
                } else if ([event isEqualToString:@"empty"]) {
                    xpc_dictionary_set_value(body, "empty", xpc_dictionary_create(NULL, NULL, 0));
                } else {
                    continue;
                }
                xpc_object_t wrapped =
                    mercury_wrap("RemotePairing.CodableDeviceInitiatedPairingBeaconingSessionEvent", body);
                xpc_connection_send_message(client, wrapped);
            }
        }
        dispatch_async(g_queue, ^{
            streamFD = -1;
            close(fd);
            xpc_connection_send_barrier(client, ^{ xpc_connection_cancel(client); });
        });
    });
}

static void browse_devices(xpc_connection_t peer, NSMutableArray<xpc_object_t> *openBrowses, xpc_object_t request,
                           bool currentOnly) {
    for (RPDeviceEntry *entry in g_devices.allValues) {
        if (!is_unavailable(entry.record)) {
            xpc_connection_send_message(peer, make_device_found_event(entry));
        }
    }
    xpc_connection_send_message(peer, make_simple_service_event("allCurrentDevicesListed"));
    if (currentOnly) {
        // A reply uses its own Mach port and can overtake pending service events.
        xpc_connection_send_barrier(peer, ^{
            mercury_reply_empty(peer, request);
            xpc_connection_send_barrier(peer, ^{ xpc_connection_cancel(peer); });
        });
        return;
    }
    // A continuous BrowseRequest stays unanswered until its peer goes away.
    [openBrowses addObject:request];
    [g_browse_peers addObject:peer];
}

static void accept_main_peer(xpc_connection_t peer) {
    RPPendingRPCs *pendingRPCs = [RPPendingRPCs new];
    NSMutableArray<xpc_object_t> *openBrowses = [NSMutableArray array];
    __block BOOL closed = NO;
    xpc_connection_set_target_queue(peer, g_queue);
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
        if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) {
            closed = YES;
            [openBrowses removeAllObjects];
            [g_browse_peers removeObject:peer];
            [pendingRPCs cancelAll];
            return;
        }
        const char *typeName = xpc_dictionary_get_string(event, "mangledTypeName");
        xpc_object_t value = xpc_dictionary_get_value(event, "value");
        if (!typeName || !value || xpc_get_type(value) != XPC_TYPE_DICTIONARY) {
            mercury_reply_unregistered(peer, event);
            return;
        }

        if (strcmp(typeName, "RemotePairing.BrowseRequest") == 0) {
            bool currentOnly = xpc_dictionary_get_bool(value, "currentDevicesOnly");
            dispatch_block_t browse = ^{
                if (!closed) {
                    browse_devices(peer, openBrowses, event, currentOnly);
                }
            };
            if (g_initial_listed) {
                browse();
            } else {
                [g_pending_browses addObject:browse];
            }
            return;
        }

        if (strcmp(typeName, "RemotePairing.UnpairRequest") == 0) {
            const char *deviceUDID = xpc_dictionary_get_string(value, "deviceUDID");
            if (!deviceUDID) {
                mercury_reply_error(peer, event, remote_pairing_nserror(REMOTE_PAIRING_INVALID_INPUT, nil));
                return;
            }
            NSString *udid = @(deviceUDID);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSDictionary *reply = [pendingRPCs performRPC:@{@"op" : @"unpair", @"udid" : udid}];
                dispatch_async(g_queue, ^{
                    if (closed) {
                        return;
                    }
                    if (![reply[@"ok"] boolValue]) {
                        mercury_reply_error(peer, event, host_nserror(reply, REMOTE_PAIRING_RECORD_REMOVAL_FAILED));
                        return;
                    }
                    RPDeviceEntry *entry = g_devices[udid];
                    if (entry && [reply[@"device"] isKindOfClass:NSDictionary.class]) {
                        update_device(entry, reply[@"device"]);
                    }
                    mercury_reply_empty(peer, event);
                });
            });
            return;
        }

        if (strcmp(typeName, "RemotePairing.WakeDeviceCommand") == 0) {
            mercury_reply_error(peer, event, remote_pairing_nserror(REMOTE_PAIRING_WAKE_ON_LAN_FAILED, nil));
            return;
        }

        if (strcmp(typeName, "RemotePairing.CreateDeviceInitiatedPairingBeaconingSessionRequest") == 0) {
            xpc_endpoint_t endpoint = xpc_dictionary_get_value(value, "endpoint");
            if (!endpoint || xpc_get_type(endpoint) != XPC_TYPE_ENDPOINT) {
                mercury_reply_error(peer, event, remote_pairing_nserror(REMOTE_PAIRING_INVALID_INPUT, nil));
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                int fd = -1;
                NSDictionary *reply = [pendingRPCs performRPC:@{@"op" : @"start_beaconing"} keepingFD:&fd];
                dispatch_async(g_queue, ^{
                    if (closed) {
                        if (fd >= 0) {
                            close(fd);
                        }
                    } else if (fd < 0) {
                        mercury_reply_error(peer, event, host_nserror(reply, REMOTE_PAIRING_PAIRING_FAILED));
                    } else {
                        start_beaconing_session(peer, event, endpoint, fd);
                    }
                });
            });
            return;
        }

        mercury_reply_unregistered(peer, event);
    });
    xpc_connection_activate(peer);
}

int main(void) {
    @autoreleasepool {
        g_queue = dispatch_queue_create("com.apple.CoreDevice.remotepairingd", DISPATCH_QUEUE_SERIAL);
        g_devices = [NSMutableDictionary dictionary];
        g_browse_peers = [NSMutableArray array];
        g_pending_browses = [NSMutableArray array];
        g_device_peers = [NSMutableArray array];
        g_early_invalidations = [NSMutableDictionary dictionary];
        start_watch_loop();
        g_mach_listener = xpc_connection_create_mach_service("com.apple.CoreDevice.remotepairingd", g_queue,
                                                             XPC_CONNECTION_MACH_SERVICE_LISTENER);
        xpc_connection_set_event_handler(g_mach_listener, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_CONNECTION) {
                accept_main_peer(event);
            }
        });
        xpc_connection_activate(g_mach_listener);
    }
    dispatch_main();
}
