#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import "swipterm.h"

// Applications of the container have no scripting interface, so that every event to one fails as if it did not run.

@protocol SBApplicationDelegate
- (id)eventDidFail:(const AppleEvent *)event withError:(NSError *)error;
@end

@class SBApplication, SBElementArray;

SWIPTERM_EXPORT
@interface SBObject : NSObject <NSCoding>
@property(readonly) NSError *lastError;
- (id)fail;
@end

SWIPTERM_EXPORT
@interface SBElementArray : NSMutableArray
@end

SWIPTERM_EXPORT
@interface SBApplication : SBObject
@property(strong) id<SBApplicationDelegate> delegate;
@property LSLaunchFlags launchFlags;
@property AESendMode sendMode;
@property long timeout;
@end

@implementation SBObject {
    NSDictionary *_properties;
    id _data;
    __weak SBApplication *_application;
}

- (instancetype)initWithProperties:(NSDictionary *)properties {
    return [self initWithElementCode:0 properties:properties data:nil];
}

- (instancetype)initWithData:(id)data {
    return [self initWithElementCode:0 properties:nil data:data];
}

- (instancetype)initWithElementCode:(DescType)code properties:(NSDictionary *)properties data:(id)data {
    (void)code;
    if ((self = [super init])) {
        _properties = [properties copy];
        _data = data;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    (void)coder;
    return [self init];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    (void)coder;
    [NSException raise:NSInvalidArchiveOperationException format:@"%@ cannot be archived", self.class];
}

- (id)fail {
    _lastError = [NSError errorWithDomain:NSOSStatusErrorDomain code:procNotFound userInfo:nil];
    SBApplication *application = [self isKindOfClass:SBApplication.class] ? (SBApplication *)self : _application;
    AppleEvent event = {typeNull, nullptr};
    return [application.delegate eventDidFail:&event withError:_lastError];
}

- (id)get {
    return _data ?: _properties ?: [self fail];
}

- (void)setTo:(id)value {
    (void)value;
    [self fail];
}

- (SBObject *)propertyWithClass:(Class)cls code:(AEKeyword)code {
    (void)code;
    SBObject *property = [cls new];
    property->_application = [self isKindOfClass:SBApplication.class] ? (SBApplication *)self : _application;
    return property;
}

- (SBObject *)propertyWithCode:(AEKeyword)code {
    return [self propertyWithClass:SBObject.class code:code];
}

- (SBElementArray *)elementArrayWithCode:(DescType)code {
    (void)code;
    return [SBElementArray new];
}

- (id)sendEvent:(AEEventClass)eventClass id:(AEEventID)eventID parameters:(DescType)firstParamCode, ... {
    (void)eventClass, (void)eventID, (void)firstParamCode;
    return [self fail];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    NSMethodSignature *signature = [super methodSignatureForSelector:selector];
    if (signature) {
        return signature;
    }
    NSMutableString *types = [NSMutableString stringWithString:@"@@:"];
    for (NSUInteger count = [NSStringFromSelector(selector) componentsSeparatedByString:@":"].count; count > 1; --count) {
        [types appendString:@"@"];
    }
    return [NSMethodSignature signatureWithObjCTypes:types.UTF8String];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    id value = [self fail];
    __unsafe_unretained id result = value;
    [invocation setReturnValue:&result];
}

@end

@implementation SBElementArray {
    NSMutableArray *_objects;
}

- (instancetype)init {
    if ((self = [super init])) {
        _objects = [NSMutableArray new];
    }
    return self;
}

- (instancetype)initWithCapacity:(NSUInteger)capacity {
    if ((self = [super init])) {
        _objects = [NSMutableArray arrayWithCapacity:capacity];
    }
    return self;
}

- (NSUInteger)count {
    return _objects.count;
}

- (id)objectAtIndex:(NSUInteger)index {
    return _objects[index];
}

- (void)insertObject:(id)object atIndex:(NSUInteger)index {
    [_objects insertObject:object atIndex:index];
}

- (void)removeObjectAtIndex:(NSUInteger)index {
    [_objects removeObjectAtIndex:index];
}

- (void)addObject:(id)object {
    [_objects addObject:object];
}

- (void)removeLastObject {
    [_objects removeLastObject];
}

- (void)replaceObjectAtIndex:(NSUInteger)index withObject:(id)object {
    _objects[index] = object;
}

- (id)objectWithName:(NSString *)name {
    (void)name;
    return nil;
}

- (id)objectWithID:(id)identifier {
    (void)identifier;
    return nil;
}

- (id)objectAtLocation:(id)location {
    (void)location;
    return nil;
}

- (NSArray *)arrayByApplyingSelector:(SEL)selector {
    return [_objects valueForKey:NSStringFromSelector(selector)];
}

- (NSArray *)get {
    return [_objects copy];
}

@end

extern const CFStringRef _kLSBundlePathKey;
extern const CFStringRef _kLSPIDKey;
extern CFArrayRef _LSCopyMatchingApplicationsWithItems(int session, NSUInteger count, CFStringRef *keys,
                                                       CFTypeRef *values);
extern CFTypeRef _LSASNCreateWithPid(CFAllocatorRef allocator, pid_t pid);
extern CFTypeRef _LSCopyApplicationInformationItem(int session, CFTypeRef asn, CFStringRef key);

enum { DEFAULT_SESSION = -2 };

@implementation SBApplication {
    NSURL *_url;
}

+ (instancetype)applicationWithBundleIdentifier:(NSString *)identifier {
    return [[self alloc] initWithBundleIdentifier:identifier];
}

+ (instancetype)applicationWithURL:(NSURL *)url {
    return [[self alloc] initWithURL:url];
}

+ (instancetype)applicationWithProcessIdentifier:(pid_t)pid {
    return [[self alloc] initWithProcessIdentifier:pid];
}

- (instancetype)initWithBundleIdentifier:(NSString *)identifier {
    NSArray *urls = identifier ? CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier(
                                     (__bridge CFStringRef)identifier, nullptr))
                               : nil;
    return [self initWithURL:urls.firstObject];
}

- (instancetype)initWithURL:(NSURL *)url {
    if (![url checkResourceIsReachableAndReturnError:nil]) {
        return nil;
    }
    if ((self = [super init])) {
        _url = url;
        _launchFlags = kLSLaunchDontAddToRecents | kLSLaunchDontSwitch;
        _sendMode = kAEWaitReply;
        _timeout = kAEDefaultTimeout;
    }
    return self;
}

- (instancetype)initWithProcessIdentifier:(pid_t)pid {
    id asn = CFBridgingRelease(_LSASNCreateWithPid(nullptr, pid));
    NSString *path = CFBridgingRelease(
        _LSCopyApplicationInformationItem(DEFAULT_SESSION, (__bridge CFTypeRef)asn, _kLSBundlePathKey));
    return [self initWithURL:path ? [NSURL fileURLWithPath:path isDirectory:YES] : nil];
}

- (BOOL)isRunning {
    CFStringRef key = _kLSBundlePathKey;
    CFTypeRef path = (__bridge CFTypeRef)_url.path;
    NSArray *running = CFBridgingRelease(_LSCopyMatchingApplicationsWithItems(DEFAULT_SESSION, 1, &key, &path));
    return running.count != 0;
}

- (void)activate {
    LSOpenCFURLRef((__bridge CFURLRef)_url, nullptr);
}

- (Class)classForScriptingClass:(NSString *)name {
    (void)name;
    return nil;
}

@end
