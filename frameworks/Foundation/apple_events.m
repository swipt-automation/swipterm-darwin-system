// Apple events between parts of one process. Nothing else in the container answers them.
#import "foundation.h"
#import "apple_events.h"

#define SECONDS_FROM_1904_TO_1970 2082844800

extern NSString *NSFileTypeForHFSTypeCode(OSType code);

@interface SwiptermAppleEventDescriptor : NSObject <NSCopying>
@property(readonly) const AEDesc *aeDesc;
@property(readonly) NSData *data;
@property(readonly) DescType descriptorType;
@property(readonly) AEEventClass eventClass;
@property(readonly) AEEventID eventID;
@property(readonly) NSInteger numberOfItems;
@property(readonly) NSNumber *number;
@property(readonly) NSString *text;
@property(readonly) OSType code;
- (instancetype)coerceToDescriptorType:(DescType)type;
- (SwiptermAppleEventDescriptor *)itemAtIndex:(NSInteger)index;
- (void)insertDescriptor:(SwiptermAppleEventDescriptor *)desc atIndex:(NSInteger)index;
- (instancetype)initWithAEDescNoCopy:(const AEDesc *)desc;
@end

@implementation SwiptermAppleEventDescriptor {
    AEDesc _descriptor;
}

- (instancetype)initWithAEDescNoCopy:(const AEDesc *)desc {
    if (!desc) {
        return nil;
    }
    if ((self = [super init])) {
        _descriptor = *desc;
    }
    return self;
}

- (instancetype)init {
    return [self initWithDescriptorType:typeNull data:nil];
}

- (instancetype)initListDescriptor {
    return [self initWithDescriptorType:typeAEList data:nil];
}

- (instancetype)initRecordDescriptor {
    return [self initWithDescriptorType:typeAERecord data:nil];
}

- (id)copyWithZone:(NSZone *)zone {
    AEDesc copy = copy_event(&_descriptor);
    return [[self.class allocWithZone:zone] initWithAEDescNoCopy:&copy];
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

+ (instancetype)descriptorWithDouble:(double)value {
    return [self descriptorWithDescriptorType:typeIEEE64BitFloatingPoint bytes:&value length:sizeof(value)];
}

+ (instancetype)descriptorWithTypeCode:(OSType)code {
    return [self descriptorWithDescriptorType:typeType bytes:&code length:sizeof(code)];
}

+ (instancetype)descriptorWithEnumCode:(OSType)code {
    return [self descriptorWithDescriptorType:typeEnumerated bytes:&code length:sizeof(code)];
}

// Seconds from the start of 1904 in local time.
+ (instancetype)descriptorWithDate:(NSDate *)date {
    int64_t seconds = (int64_t)floor(date.timeIntervalSince1970) + SECONDS_FROM_1904_TO_1970 + [NSTimeZone.localTimeZone secondsFromGMTForDate:date];
    return [self descriptorWithDescriptorType:typeLongDateTime bytes:&seconds length:sizeof(seconds)];
}

+ (instancetype)currentProcessDescriptor {
    enum { CURRENT_PROCESS = 2 };
    ProcessSerialNumber current = {0, CURRENT_PROCESS};
    return [self descriptorWithDescriptorType:typeProcessSerialNumber bytes:&current length:sizeof(current)];
}

+ (instancetype)descriptorWithProcessIdentifier:(pid_t)pid {
    return [self descriptorWithDescriptorType:typeKernelProcessID bytes:&pid length:sizeof(pid)];
}

+ (instancetype)descriptorWithBundleIdentifier:(NSString *)identifier {
    return [self descriptorWithDescriptorType:typeApplicationBundleID
                                         data:[identifier dataUsingEncoding:NSUTF8StringEncoding]];
}

+ (instancetype)descriptorWithApplicationURL:(NSURL *)url {
    return [self descriptorWithDescriptorType:typeApplicationURL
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

// MARK: Values

- (NSNumber *)number {
    NSData *data = self.data;
    const void *bytes = data.bytes;
#define NUMBER(kind, type)                                                                                             \
    case kind:                                                                                                         \
        return data.length == sizeof(type) ? @(({                                                                    \
            type value;                                                                                                \
            memcpy(&value, bytes, sizeof(value));                                                                      \
            value;                                                                                                     \
        }))                                                                                                            \
                                           : nil
    switch (self.descriptorType) {
    case typeTrue:
        return @YES;
    case typeFalse:
        return @NO;
    case typeBoolean:
        return data.length ? @(*(const uint8_t *)bytes != 0) : nil;
        NUMBER(typeSInt16, int16_t);
        NUMBER(typeUInt16, uint16_t);
        NUMBER(typeSInt32, int32_t);
        NUMBER(typeUInt32, uint32_t);
        NUMBER(typeSInt64, int64_t);
        NUMBER(typeUInt64, uint64_t);
        NUMBER(typeIEEE32BitFloatingPoint, float);
        NUMBER(typeIEEE64BitFloatingPoint, double);
    default:
        return nil;
    }
#undef NUMBER
}

- (NSString *)text {
    switch (self.descriptorType) {
    case typeUnicodeText:
        return [[NSString alloc] initWithData:self.data encoding:NSUTF16LittleEndianStringEncoding];
    case typeUTF8Text:
        return [[NSString alloc] initWithData:self.data encoding:NSUTF8StringEncoding];
    case typeChar:
        return [[NSString alloc] initWithData:self.data encoding:NSMacOSRomanStringEncoding];
    case typeTrue:
    case typeFalse:
    case typeBoolean:
        return self.number.boolValue ? @"true" : @"false";
    default:
        return self.number.stringValue;
    }
}

- (OSType)code {
    OSType code = 0;
    if (self.data.length == sizeof(code)) {
        [self.data getBytes:&code length:sizeof(code)];
    }
    return code;
}

- (instancetype)coerceToDescriptorType:(DescType)type {
    DescType current = self.descriptorType;
    if (type == current || type == typeWildCard) {
        return [self copy];
    }
    if (type == typeAEList) {
        SwiptermAppleEventDescriptor *list = [self.class listDescriptor];
        [list insertDescriptor:self atIndex:0];
        return list;
    }
    if (current == typeAEList) {
        return self.numberOfItems == 1 ? [[self itemAtIndex:1] coerceToDescriptorType:type] : nil;
    }
    NSNumber *number = self.number;
#define FROM_NUMBER(kind, type, value)                                                                                 \
    case kind: {                                                                                                       \
        type result = (type)number.value;                                                                              \
        return number ? [self.class descriptorWithDescriptorType:kind bytes:&result length:sizeof(result)] : nil;      \
    }
    switch (type) {
    case typeUnicodeText:
        return self.text ? [self.class descriptorWithString:self.text] : nil;
    case typeUTF8Text:
        return self.text ? [self.class descriptorWithDescriptorType:type
                                                               data:[self.text dataUsingEncoding:NSUTF8StringEncoding]]
                         : nil;
    case typeBoolean: {
        NSString *text = number ? nil : self.text.lowercaseString;
        if ([text isEqual:@"true"] || [text isEqual:@"false"]) {
            return [self.class descriptorWithBoolean:[text isEqual:@"true"]];
        }
        return number ? [self.class descriptorWithBoolean:number.boolValue] : nil;
    }
        // Fractions are rounded.
    case typeSInt32: {
        return number ? [self.class descriptorWithInt32:(int32_t)llround(number.doubleValue)] : nil;
    }
        FROM_NUMBER(typeSInt16, int16_t, shortValue)
        FROM_NUMBER(typeUInt32, uint32_t, unsignedIntValue)
        FROM_NUMBER(typeSInt64, int64_t, longLongValue)
        FROM_NUMBER(typeUInt64, uint64_t, unsignedLongLongValue)
        FROM_NUMBER(typeIEEE32BitFloatingPoint, float, floatValue)
        FROM_NUMBER(typeIEEE64BitFloatingPoint, double, doubleValue)
    case typeType:
    case typeEnumerated:
        return current == typeType || current == typeEnumerated
                   ? [self.class descriptorWithDescriptorType:type data:self.data]
                   : nil;
    default:
        return nil;
    }
#undef FROM_NUMBER
}

- (NSString *)stringValue {
    return [self coerceToDescriptorType:typeUnicodeText].text;
}

- (int32_t)int32Value {
    return [self coerceToDescriptorType:typeSInt32].number.intValue;
}

- (double)doubleValue {
    return [self coerceToDescriptorType:typeIEEE64BitFloatingPoint].number.doubleValue;
}

- (BOOL)booleanValue {
    return [self coerceToDescriptorType:typeBoolean].number.boolValue;
}

- (OSType)typeCodeValue {
    return [self coerceToDescriptorType:typeType].code;
}

- (OSType)enumCodeValue {
    return [self coerceToDescriptorType:typeEnumerated].code;
}

- (NSDate *)dateValue {
    int64_t seconds;
    if (self.descriptorType != typeLongDateTime || self.data.length != sizeof(seconds)) {
        return nil;
    }
    [self.data getBytes:&seconds length:sizeof(seconds)];
    NSTimeInterval local = seconds - SECONDS_FROM_1904_TO_1970;
    NSInteger offset = [NSTimeZone.localTimeZone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:local]];
    return [NSDate dateWithTimeIntervalSince1970:local - offset];
}

- (NSURL *)fileURLValue {
    if (self.descriptorType != typeFileURL) {
        return nil;
    }
    return [NSURL URLWithString:[[NSString alloc] initWithData:self.data encoding:NSUTF8StringEncoding]];
}

// MARK: Parameters and attributes

static id stored(SwiptermAppleEventDescriptor *descriptor) {
    return [event_storage(descriptor.aeDesc) copy] ?: @{@"type" : @(typeNull)};
}

- (instancetype)descriptorWithStorage:(NSDictionary *)object {
    if (!object || !object[@"type"]) {
        return nil;
    }
    AEDesc desc = event_desc([object[@"type"] unsignedIntValue], object);
    return [[self.class alloc] initWithAEDescNoCopy:&desc];
}

- (void)setParamDescriptor:(SwiptermAppleEventDescriptor *)desc forKeyword:(AEKeyword)key {
    put_param(event_storage(&_descriptor), key, stored(desc));
}

- (instancetype)paramDescriptorForKeyword:(AEKeyword)key {
    return [self descriptorWithStorage:event_storage(&_descriptor)[@(key)]];
}

- (void)removeParamDescriptorWithKeyword:(AEKeyword)key {
    remove_param(event_storage(&_descriptor), key);
}

- (void)setDescriptor:(SwiptermAppleEventDescriptor *)desc forKeyword:(AEKeyword)key {
    [self setParamDescriptor:desc forKeyword:key];
}

- (instancetype)descriptorForKeyword:(AEKeyword)key {
    return [self paramDescriptorForKeyword:key];
}

- (void)removeDescriptorWithKeyword:(AEKeyword)key {
    [self removeParamDescriptorWithKeyword:key];
}

- (AEKeyword)keywordForDescriptorAtIndex:(NSInteger)index {
    NSArray<NSNumber *> *keys = event_storage(&_descriptor)[@"keys"];
    return index > 0 && (NSUInteger)index <= keys.count ? keys[(NSUInteger)index - 1].unsignedIntValue : 0;
}

- (BOOL)isRecordDescriptor {
    return self.descriptorType != typeAEList && self.descriptorType != typeAppleEvent &&
           (self.descriptorType == typeAERecord || event_storage(&_descriptor)[@"keys"]);
}

- (AEReturnID)returnID {
    return [event_storage(&_descriptor)[@"return"] shortValue];
}

- (AETransactionID)transactionID {
    return [event_storage(&_descriptor)[@"transaction"] intValue];
}

- (instancetype)attributeDescriptorForKeyword:(AEKeyword)key {
    NSDictionary *storage = event_storage(&_descriptor);
    if (self.descriptorType != typeAppleEvent) {
        return nil;
    }
    switch (key) {
    case keyEventClassAttr:
        return [self.class descriptorWithTypeCode:self.eventClass];
    case keyEventIDAttr:
        return [self.class descriptorWithTypeCode:self.eventID];
    case keyAddressAttr:
        return [self descriptorWithStorage:storage[@"target"]];
    case keyReturnIDAttr:
        return [self.class descriptorWithInt32:self.returnID];
    case keyTransactionIDAttr:
        return [self.class descriptorWithInt32:self.transactionID];
    default:
        return [self descriptorWithStorage:storage[@"attributes"][@(key)]];
    }
}

- (void)setAttributeDescriptor:(SwiptermAppleEventDescriptor *)desc forKeyword:(AEKeyword)key {
    NSMutableDictionary *storage = event_storage(&_descriptor);
    if (key == keyAddressAttr) {
        storage[@"target"] = stored(desc);
        return;
    }
    NSMutableDictionary *attributes = [storage[@"attributes"] mutableCopy] ?: [NSMutableDictionary dictionary];
    attributes[@(key)] = stored(desc);
    storage[@"attributes"] = [attributes copy];
}

// MARK: Lists

// Replaces the descriptor at an index that has one. 0 appends.
- (void)insertDescriptor:(SwiptermAppleEventDescriptor *)desc atIndex:(NSInteger)index {
    NSMutableDictionary *info = event_storage(&_descriptor);
    NSMutableArray *items = [info[@"items"] mutableCopy] ?: [NSMutableArray array];
    if (index > 0 && (NSUInteger)index <= items.count) {
        items[(NSUInteger)index - 1] = stored(desc);
    } else {
        [items addObject:stored(desc)];
    }
    info[@"items"] = [items copy];
}

- (void)removeDescriptorAtIndex:(NSInteger)index {
    NSMutableDictionary *info = event_storage(&_descriptor);
    NSArray *items = info[@"items"];
    if (index > 0 && (NSUInteger)index <= items.count) {
        NSMutableArray *remaining = [items mutableCopy];
        [remaining removeObjectAtIndex:(NSUInteger)index - 1];
        info[@"items"] = [remaining copy];
    }
}

- (NSInteger)numberOfItems {
    NSDictionary *info = event_storage(&_descriptor);
    return (NSInteger)[info[self.descriptorType == typeAEList ? @"items" : @"keys"] count];
}

- (id)descriptorAtIndex:(NSInteger)index {
    return [self itemAtIndex:index];
}

- (SwiptermAppleEventDescriptor *)itemAtIndex:(NSInteger)index {
    if (index <= 0 || index > self.numberOfItems) {
        return nil;
    }
    if (self.descriptorType != typeAEList) {
        return [self paramDescriptorForKeyword:[self keywordForDescriptorAtIndex:index]];
    }
    return [self descriptorWithStorage:event_storage(&_descriptor)[@"items"][(NSUInteger)index - 1]];
}

- (NSString *)format {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    DescType type = self.descriptorType;
    BOOL list = type == typeAEList;
    if (list || self.isRecordDescriptor || type == typeAppleEvent) {
        for (NSInteger index = 1; index <= self.numberOfItems; ++index) {
            NSString *value = [[self itemAtIndex:index] format];
            [parts addObject:list ? value
                                  : [NSString stringWithFormat:@"%@:%@",
                                                               NSFileTypeForHFSTypeCode(
                                                                   [self keywordForDescriptorAtIndex:index]),
                                                               value]];
        }
        NSString *contents = [parts componentsJoinedByString:@", "];
        if (list) {
            return [NSString stringWithFormat:@"[ %@ ]", contents];
        }
        NSString *prefix =
            type == typeAppleEvent
                ? [NSString stringWithFormat:@"%@\\%@", NSFileTypeForHFSTypeCode(self.eventClass),
                                             NSFileTypeForHFSTypeCode(self.eventID)]
            : type == typeAERecord ? @""
                                   : NSFileTypeForHFSTypeCode(type);
        return [NSString stringWithFormat:@"%@{ %@ }", prefix, contents];
    }
    switch (type) {
    case typeNull:
        return @"null()";
    case typeType:
    case typeEnumerated:
        return NSFileTypeForHFSTypeCode(self.code);
    case typeUnicodeText:
    case typeUTF8Text:
        return [NSString stringWithFormat:@"%@(\"%@\")", NSFileTypeForHFSTypeCode(type), self.text];
    case typeFileURL:
        return [NSString stringWithFormat:@"\"%@\"", self.fileURLValue];
    }
    if (self.number) {
        return self.number.stringValue;
    }
    NSMutableString *hex = [NSMutableString string];
    [self.data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *) {
        for (NSUInteger index = 0; index < range.length; ++index) {
            [hex appendFormat:@"%02X", ((const uint8_t *)bytes)[index]];
        }
    }];
    return [NSString stringWithFormat:@"%@($%@$)", NSFileTypeForHFSTypeCode(type), hex];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<NSAppleEventDescriptor: %@>", [self format]];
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
    if (!handler || !selector) {
        return;
    }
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

// MARK: - Scripts

SWIPTERM_EXPORT NSString *const NSAppleScriptErrorAppName = @"NSAppleScriptErrorAppName";
SWIPTERM_EXPORT NSString *const NSAppleScriptErrorBriefMessage = @"NSAppleScriptErrorBriefMessage";
SWIPTERM_EXPORT NSString *const NSAppleScriptErrorMessage = @"NSAppleScriptErrorMessage";
SWIPTERM_EXPORT NSString *const NSAppleScriptErrorNumber = @"NSAppleScriptErrorNumber";
SWIPTERM_EXPORT NSString *const NSAppleScriptErrorRange = @"NSAppleScriptErrorRange";

// A script whose language has no component, as the container has no AppleScript.
@interface SwiptermAppleScript : NSObject <NSCopying>
@property(readonly, copy) NSString *source;
@end

@implementation SwiptermAppleScript

static id fail(NSInteger number, NSString *message, NSDictionary **error) {
    if (error) {
        NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:@(number) forKey:NSAppleScriptErrorNumber];
        info[NSAppleScriptErrorMessage] = message;
        info[NSAppleScriptErrorBriefMessage] = message;
        *error = info;
    }
    return nil;
}

static id no_language(NSDictionary **error) {
    enum { ERROR_CANNOT_OPEN_COMPONENT = -1762 };
    return fail(ERROR_CANNOT_OPEN_COMPONENT, @"The scripting component “AppleScript” could not be opened.", error);
}

- (instancetype)initWithSource:(NSString *)source {
    if ((self = [super init])) {
        _source = [source copy];
    }
    return self;
}

- (instancetype)initWithContentsOfURL:(NSURL *)url error:(NSDictionary **)error {
    if (![url checkResourceIsReachableAndReturnError:nil]) {
        return fail(fnfErr, nil, error);
    }
    NSString *source = [NSString stringWithContentsOfURL:url usedEncoding:nil error:nil];
    return source ? [self initWithSource:source] : no_language(error);
}

- (id)copyWithZone:(NSZone *)zone {
    return [[self.class allocWithZone:zone] initWithSource:_source];
}

- (BOOL)isCompiled {
    return NO;
}

- (BOOL)compileAndReturnError:(NSDictionary **)error {
    return no_language(error) != nil;
}

- (id)executeAndReturnError:(NSDictionary **)error {
    return no_language(error);
}

- (id)executeAppleEvent:(id)event error:(NSDictionary **)error {
    return no_language(error);
}

@end
