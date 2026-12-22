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
