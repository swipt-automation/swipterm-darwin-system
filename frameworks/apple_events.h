#pragma once
#import <Foundation/Foundation.h>

static inline NSMutableDictionary *event_storage(const AEDesc *desc) {
    return desc && desc->dataHandle ? (__bridge NSMutableDictionary *)(void *)desc->dataHandle : nil;
}

static inline AEDesc event_desc(DescType type, NSDictionary *info) {
    NSMutableDictionary *storage = [info mutableCopy] ?: [NSMutableDictionary dictionary];
    storage[@"type"] = @(type);
    return (AEDesc){type, (AEDataStorage)(__bridge_retained void *)storage};
}

static inline AEDesc copy_event(const AEDesc *desc) {
    return desc ? event_desc(desc->descriptorType, event_storage(desc)) : (AEDesc){typeNull, nullptr};
}

static inline void release_event(AEDesc *desc) {
    if (desc->dataHandle) {
        (void)CFBridgingRelease((void *)desc->dataHandle);
    }
    *desc = (AEDesc){typeNull, nullptr};
}

// Parameters keep the order in which they were added.
static inline void put_param(NSMutableDictionary *storage, AEKeyword key, NSDictionary *value) {
    if (!storage[@(key)]) {
        storage[@"keys"] = [storage[@"keys"] ?: @[] arrayByAddingObject:@(key)];
    }
    storage[@(key)] = value;
}

static inline void remove_param(NSMutableDictionary *storage, AEKeyword key) {
    storage[@(key)] = nil;
    storage[@"keys"] = [storage[@"keys"] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF != %@", @(key)]];
}
