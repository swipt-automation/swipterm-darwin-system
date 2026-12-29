// macOS interfaces that the host's Foundation lacks.
#import "foundation.h"
#import <objc/runtime.h>

@implementation NSFileManager (SwiptermMacOS)

- (NSURL *)homeDirectoryForCurrentUser {
    return CFBridgingRelease(CFCopyHomeDirectoryURLForUser(nullptr));
}

- (NSURL *)homeDirectoryForUser:(NSString *)user {
    return user == nil ? nil : CFBridgingRelease(CFCopyHomeDirectoryURLForUser((__bridge CFStringRef)user));
}

@end

#import "apple_events.h"

@interface SwiptermAppleEventDescriptor : NSObject
@property(readonly) const AEDesc *aeDesc;
@property(readonly) NSData *data;
@property(readonly) DescType descriptorType;
@property(readonly) AEEventClass eventClass;
@property(readonly) AEEventID eventID;
- (instancetype)initWithAEDescNoCopy:(const AEDesc *)desc;
@end

@implementation SwiptermAppleEventDescriptor {
    AEDesc _descriptor;
}

- (instancetype)initWithAEDescNoCopy:(const AEDesc *)desc {
    if ((self = [super init])) {
        _descriptor = *desc;
    }
    return self;
}

- (instancetype)initWithDescriptorType:(DescType)type data:(NSData *)data {
    AEDesc value = event_desc(type, @{@"data" : data ?: NSData.data});
    return [self initWithAEDescNoCopy:&value];
}

- (instancetype)initWithDescriptorType:(DescType)type bytes:(const void *)bytes length:(NSUInteger)length {
    return [self initWithDescriptorType:type data:[NSData dataWithBytes:bytes length:length]];
}

- (void)dealloc {
    release_event(&_descriptor);
}

- (const AEDesc *)aeDesc {
    return &_descriptor;
}

- (DescType)descriptorType {
    return _descriptor.descriptorType;
}

- (NSData *)data {
    return event_storage(&_descriptor)[@"data"];
}

- (AEEventClass)eventClass {
    return [event_storage(&_descriptor)[@"class"] unsignedIntValue];
}

- (AEEventID)eventID {
    return [event_storage(&_descriptor)[@"id"] unsignedIntValue];
}

+ (instancetype)descriptorWithDescriptorType:(DescType)type data:(NSData *)data {
    return [[self alloc] initWithDescriptorType:type data:data];
}

+ (instancetype)descriptorWithDescriptorType:(DescType)type bytes:(const void *)bytes length:(NSUInteger)length {
    return [[self alloc] initWithDescriptorType:type bytes:bytes length:length];
}

+ (instancetype)descriptorWithString:(NSString *)string {
    return [self descriptorWithDescriptorType:typeUnicodeText
                                         data:[string dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
}

+ (instancetype)descriptorWithInt32:(int32_t)value {
    return [self descriptorWithDescriptorType:typeSInt32 bytes:&value length:sizeof(value)];
}

+ (instancetype)descriptorWithBoolean:(BOOL)value {
    return [self descriptorWithDescriptorType:typeBoolean bytes:&value length:sizeof(value)];
}

+ (instancetype)descriptorWithFileURL:(NSURL *)url {
    return [self descriptorWithDescriptorType:typeFileURL
                                         data:[url.absoluteString dataUsingEncoding:NSUTF8StringEncoding]];
}

+ (instancetype)nullDescriptor {
    return [self descriptorWithDescriptorType:typeNull data:nil];
}

+ (instancetype)listDescriptor {
    return [self descriptorWithDescriptorType:typeAEList data:nil];
}

+ (instancetype)recordDescriptor {
    return [self descriptorWithDescriptorType:typeAERecord data:nil];
}

+ (instancetype)appleEventWithEventClass:(AEEventClass)cls
                                 eventID:(AEEventID)ident
                        targetDescriptor:(SwiptermAppleEventDescriptor *)target
                                returnID:(AEReturnID)returnID
                           transactionID:(AETransactionID)transaction {
    AEDesc event = event_desc(typeAppleEvent, @{
        @"class" : @(cls),
        @"id" : @(ident),
        @"target" : event_storage(target.aeDesc) ?: @{},
        @"return" : @(returnID),
        @"transaction" : @(transaction)
    });
    return [[self alloc] initWithAEDescNoCopy:&event];
}

- (NSString *)stringValue {
    return [[NSString alloc]
        initWithData:self.data
            encoding:self.descriptorType == typeUnicodeText ? NSUTF16LittleEndianStringEncoding : NSUTF8StringEncoding];
}

- (int32_t)int32Value {
    int32_t value = 0;
    [self.data getBytes:&value length:MIN(self.data.length, sizeof(value))];
    return value;
}

- (BOOL)booleanValue {
    return [self int32Value] != 0;
}

- (void)setParamDescriptor:(SwiptermAppleEventDescriptor *)desc forKeyword:(AEKeyword)key {
    event_storage(&_descriptor)[@(key)] = [event_storage(desc.aeDesc) copy];
}

- (instancetype)paramDescriptorForKeyword:(AEKeyword)key {
    NSDictionary *object = event_storage(&_descriptor)[@(key)];
    if (!object) {
        return nil;
    }
    AEDesc desc = event_desc([object[@"type"] unsignedIntValue], object);
    return [[[self class] alloc] initWithAEDescNoCopy:&desc];
}

- (void)insertDescriptor:(SwiptermAppleEventDescriptor *)desc atIndex:(NSInteger)index {
    NSMutableDictionary *info = event_storage(&_descriptor);
    NSMutableArray *items = [info[@"items"] mutableCopy] ?: [NSMutableArray array];
    [items insertObject:desc atIndex:index > 0 ? (NSUInteger)index - 1 : items.count];
    info[@"items"] = items;
}

- (NSInteger)numberOfItems {
    return [event_storage(&_descriptor)[@"items"] count];
}

- (id)descriptorAtIndex:(NSInteger)index {
    return event_storage(&_descriptor)[@"items"][index - 1];
}

@end

@interface SwiptermAppleEventManager : NSObject
@property(strong) NSMutableDictionary *handlers;
@end

@implementation SwiptermAppleEventManager

+ (instancetype)sharedAppleEventManager {
    static dispatch_once_t once;
    static SwiptermAppleEventManager *manager;
    dispatch_once(&once, ^{
        manager = [SwiptermAppleEventManager new];
        manager.handlers = [NSMutableDictionary dictionary];
    });
    return manager;
}

- (void)setEventHandler:(id)handler
            andSelector:(SEL)selector
          forEventClass:(AEEventClass)cls
             andEventID:(AEEventID)ident {
    @synchronized(self) {
        _handlers[@(((uint64_t)cls << 32) | ident)] = @[ handler, NSStringFromSelector(selector) ];
    }
}

- (void)removeEventHandlerForEventClass:(AEEventClass)cls andEventID:(AEEventID)ident {
    @synchronized(self) {
        [_handlers removeObjectForKey:@(((uint64_t)cls << 32) | ident)];
    }
}

- (id)currentAppleEvent {
    return NSThread.currentThread.threadDictionary[@"SwiptermAppleEvent"];
}

- (id)currentReplyAppleEvent {
    return NSThread.currentThread.threadDictionary[@"SwiptermReply"];
}

- (OSErr)dispatchRawAppleEvent:(const AppleEvent *)event
                  withRawReply:(AppleEvent *)reply
                 handlerRefCon:(SRefCon)refCon {
    AEDesc copy = copy_event(event);
    SwiptermAppleEventDescriptor *incoming = [[SwiptermAppleEventDescriptor alloc] initWithAEDescNoCopy:&copy];
    NSArray *handler;
    @synchronized(self) {
        handler = _handlers[@(((uint64_t)incoming.eventClass << 32) | incoming.eventID)];
    }
    if (!handler) {
        return errAEEventNotHandled;
    }
    SwiptermAppleEventDescriptor *outgoing = [SwiptermAppleEventDescriptor recordDescriptor];
    NSMutableDictionary *state = NSThread.currentThread.threadDictionary;
    id previous = [self currentAppleEvent], previousReply = [self currentReplyAppleEvent];
    @try {
        state[@"SwiptermAppleEvent"] = incoming;
        state[@"SwiptermReply"] = outgoing;
        SEL selector = NSSelectorFromString(handler[1]);
        void (*deliver)(id, SEL, id, id) = (void (*)(id, SEL, id, id))[handler[0] methodForSelector:selector];
        deliver(handler[0], selector, incoming, outgoing);
        if (reply) {
            *reply = copy_event(outgoing.aeDesc);
        }
    } @finally {
        state[@"SwiptermAppleEvent"] = previous;
        state[@"SwiptermReply"] = previousReply;
    }
    return noErr;
}

@end

@implementation NSNumberFormatter (SwiptermMacOS)

- (BOOL)hasThousandSeparators {
    return self.usesGroupingSeparator;
}

- (void)setHasThousandSeparators:(BOOL)enabled {
    self.usesGroupingSeparator = enabled;
}

- (NSString *)thousandSeparator {
    return self.groupingSeparator;
}

- (void)setThousandSeparator:(NSString *)separator {
    self.groupingSeparator = separator;
    self.usesGroupingSeparator = YES;
}

@end

// NSObject's scripting comparisons are used by document types even outside AppleScript.
static BOOL equal_to(id self, SEL, id other) {
    return [self isEqual:other];
}

static BOOL not_equal_to(id self, SEL, id other) {
    return ![self isEqual:other];
}

static BOOL less_than(id self, SEL, id other) {
    return [self compare:other] == NSOrderedAscending;
}

static BOOL less_than_or_equal_to(id self, SEL, id other) {
    NSComparisonResult order = [self compare:other];
    return order == NSOrderedAscending || order == NSOrderedSame;
}

static BOOL greater_than(id self, SEL, id other) {
    return [self compare:other] == NSOrderedDescending;
}

static BOOL greater_than_or_equal_to(id self, SEL, id other) {
    NSComparisonResult order = [self compare:other];
    return order == NSOrderedDescending || order == NSOrderedSame;
}

__attribute__((constructor)) static void comparisons_init(void) {
    const char *types = method_getTypeEncoding(class_getInstanceMethod(NSObject.class, @selector(isEqual:)));
    class_addMethod(NSObject.class, @selector(isEqualTo:), (IMP)equal_to, types);
    class_addMethod(NSObject.class, @selector(isNotEqualTo:), (IMP)not_equal_to, types);
    class_addMethod(NSObject.class, @selector(isLessThan:), (IMP)less_than, types);
    class_addMethod(NSObject.class, @selector(isLessThanOrEqualTo:), (IMP)less_than_or_equal_to, types);
    class_addMethod(NSObject.class, @selector(isGreaterThan:), (IMP)greater_than, types);
    class_addMethod(NSObject.class, @selector(isGreaterThanOrEqualTo:), (IMP)greater_than_or_equal_to, types);
}
