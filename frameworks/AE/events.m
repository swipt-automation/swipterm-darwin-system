#import <CoreServices/CoreServices.h>
#import "apple_events.h"
#import "swipterm.h"

SWIPTERM_EXPORT OSErr AECreateDesc(DescType type, const void *bytes, Size size, AEDesc *out) {
    if (!out || size < 0 || (!bytes && size)) {
        return paramErr;
    }
    *out = event_desc(type, @{@"data" : [NSData dataWithBytes:bytes length:size]});
    return noErr;
}

SWIPTERM_EXPORT OSErr AEDisposeDesc(AEDesc *desc) {
    if (!desc) {
        return paramErr;
    }
    release_event(desc);
    return noErr;
}

SWIPTERM_EXPORT OSErr AEGetDescData(const AEDesc *desc, void *bytes, Size maximum) {
    if (!desc || !bytes || maximum < 0) {
        return paramErr;
    }
    NSData *data = event_storage(desc)[@"data"];
    [data getBytes:bytes length:MIN(data.length, (NSUInteger)maximum)];
    return noErr;
}

SWIPTERM_EXPORT OSErr AECreateAppleEvent(AEEventClass cls, AEEventID ident, const AEAddressDesc *target,
                                         AEReturnID returnID, AETransactionID transaction, AppleEvent *out) {
    if (!out) {
        return paramErr;
    }
    *out = event_desc(
        typeAppleEvent, @{
            @"class" : @(cls),
            @"id" : @(ident),
            @"target" : event_storage(target) ?: @{},
            @"return" : @(returnID),
            @"transaction" : @(transaction)
        });
    return noErr;
}

SWIPTERM_EXPORT OSErr AEPutParamDesc(AppleEvent *event, AEKeyword key, const AEDesc *item) {
    if (!event_storage(event) || !item) {
        return paramErr;
    }
    event_storage(event)[@(key)] = [event_storage(item) copy] ?: @{@"type" : @(item->descriptorType)};
    return noErr;
}

SWIPTERM_EXPORT OSErr CreateObjSpecifier(DescType cls, AEDesc *container, DescType form, AEDesc *data, Boolean dispose,
                                         AEDesc *out) {
    if (!out || !data || !container) {
        return paramErr;
    }
    *out = event_desc(
        typeObjectSpecifier, @{
            @(keyAEDesiredClass) : @(cls),
            @(keyAEKeyForm) : @(form),
            @(keyAEContainer) : [event_storage(container) copy] ?: @{},
            @(keyAEKeyData) : [event_storage(data) copy] ?: @{}
        });
    if (dispose) {
        release_event(container);
        release_event(data);
    }
    return noErr;
}

SWIPTERM_EXPORT OSStatus AESendMessage(const AppleEvent *event, AppleEvent *reply, AESendMode mode, long timeout) {
    (void)timeout;
    if (!event || event->descriptorType != typeAppleEvent) {
        return errAENotAppleEvent;
    }
    NSDictionary *target = event_storage(event)[@"target"];
    NSData *address = target[@"data"];
    if ([target[@"type"] unsignedIntValue] == typeKernelProcessID && address.length == sizeof(pid_t)) {
        pid_t pid;
        [address getBytes:&pid length:sizeof(pid)];
        if (pid != getpid()) {
            return procNotFound;
        }
    }
    if ([target[@"type"] unsignedIntValue] == typeApplicationBundleID) {
        NSString *identifier = [[NSString alloc] initWithData:address encoding:NSUTF8StringEncoding];
        if (![identifier isEqual:NSBundle.mainBundle.bundleIdentifier]) {
            return procNotFound;
        }
    }
    AppleEvent response = {typeNull, nullptr};
    OSStatus error = [NSAppleEventManager.sharedAppleEventManager dispatchRawAppleEvent:event
                                                                           withRawReply:&response
                                                                          handlerRefCon:&response];
    if (reply && (mode & 3) != kAENoReply) {
        *reply = response;
    } else {
        release_event(&response);
    }
    return error;
}
