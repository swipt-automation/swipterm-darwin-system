#import "foundation.h"

#import <objc/message.h>

// MARK: - Observers

@interface SwiptermDistributedObserver : NSObject
@property(nonatomic, weak) id observer;
@property(nonatomic) SEL selector;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *object;
@property(nonatomic, copy) void (^block)(NSNotification *);
@property(nonatomic, strong) NSOperationQueue *queue;
@end

@implementation SwiptermDistributedObserver
@end

static void deliver(SwiptermDistributedObserver *record, NSNotification *notification) {
    if (record.block != nil) {
        if (record.queue != nil) {
            [record.queue addOperationWithBlock:^{ record.block(notification); }];
        } else {
            record.block(notification);
        }
        return;
    }
    id observer = record.observer;
    if (observer != nil) {
        ((void (*)(id, SEL, NSNotification *))objc_msgSend)(observer, record.selector, notification);
    }
}

// MARK: - Center

@interface SwiptermDistributedNotificationCenter : NSNotificationCenter
- (void)receive:(NSData *)data;
@end

static void distributed_receive(const void *bytes, size_t length) {
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:bytes length:length];
        [(SwiptermDistributedNotificationCenter *)[SwiptermDistributedNotificationCenter defaultCenter] receive:data];
    }
}

@implementation SwiptermDistributedNotificationCenter {
    NSMutableArray<SwiptermDistributedObserver *> *_observers;
    BOOL _suspended;
}

+ (instancetype)defaultCenter {
    static dispatch_once_t once;
    static SwiptermDistributedNotificationCenter *center;
    dispatch_once(&once, ^{
        center = [[SwiptermDistributedNotificationCenter alloc] init];
        center->_observers = [NSMutableArray array];
    });
    return center;
}

+ (SwiptermDistributedNotificationCenter *)notificationCenterForType:(NSString *)type {
    (void)type;
    return (SwiptermDistributedNotificationCenter *)[self defaultCenter];
}

- (BOOL)suspended {
    @synchronized(self) {
        return _suspended;
    }
}

- (void)setSuspended:(BOOL)suspended {
    @synchronized(self) {
        _suspended = suspended;
    }
}

- (void)receive:(NSData *)data {
    NSDictionary *message = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    NSString *name = message[@"name"];
    if (![message isKindOfClass:NSDictionary.class] || ![name isKindOfClass:NSString.class] || self.suspended) {
        return;
    }
    NSString *object = message[@"object"];
    NSNotification *notification = [NSNotification notificationWithName:name
                                                                 object:object
                                                               userInfo:message[@"userInfo"]];
    NSArray<SwiptermDistributedObserver *> *observers;
    @synchronized(self) {
        observers = [_observers copy];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (SwiptermDistributedObserver *record in observers) {
            if ((record.name == nil || [record.name isEqualToString:name]) &&
                (record.object == nil || [record.object isEqual:object])) {
                deliver(record, notification);
            }
        }
    });
}

- (void)addRecord:(SwiptermDistributedObserver *)record {
    swipterm_distributed_listen(distributed_receive);
    @synchronized(self) {
        [_observers addObject:record];
    }
}

- (void)addObserver:(id)observer selector:(SEL)selector name:(NSNotificationName)name object:(id)object {
    SwiptermDistributedObserver *record = [SwiptermDistributedObserver new];
    record.observer = observer;
    record.selector = selector;
    record.name = name;
    record.object = object;
    [self addRecord:record];
}

- (void)addObserver:(id)observer
              selector:(SEL)selector
                  name:(NSNotificationName)name
                object:(NSString *)object
    suspensionBehavior:(NSUInteger)behavior {
    (void)behavior;
    [self addObserver:observer selector:selector name:name object:object];
}

- (id<NSObject>)addObserverForName:(NSNotificationName)name
                            object:(id)object
                             queue:(NSOperationQueue *)queue
                        usingBlock:(void (^)(NSNotification *))block {
    SwiptermDistributedObserver *record = [SwiptermDistributedObserver new];
    record.name = name;
    record.object = object;
    record.queue = queue;
    record.block = block;
    [self addRecord:record];
    return record;
}

- (void)removeObserver:(id)observer name:(NSNotificationName)name object:(id)object {
    @synchronized(self) {
        NSIndexSet *indexes = [_observers
            indexesOfObjectsPassingTest:^BOOL(SwiptermDistributedObserver *record, NSUInteger index, BOOL *stop) {
                (void)index, (void)stop;
                id target = record.observer;
                bool same = record == observer || target == observer || (record.block == nil && target == nil);
                return same && (name == nil || [record.name isEqualToString:name]) &&
                       (object == nil || [record.object isEqual:object]);
            }];
        [_observers removeObjectsAtIndexes:indexes];
    }
}

- (void)removeObserver:(id)observer {
    [self removeObserver:observer name:nil object:nil];
}

- (void)postNotification:(NSNotification *)notification {
    NSMutableDictionary *message = [NSMutableDictionary dictionaryWithObject:notification.name forKey:@"name"];
    message[@"object"] = notification.object;
    message[@"userInfo"] = notification.userInfo;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:message
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (data != nil) {
        swipterm_distributed_post(data.bytes, data.length);
    }
}

- (void)postNotificationName:(NSNotificationName)name object:(id)object {
    [self postNotificationName:name object:object userInfo:nil];
}

- (void)postNotificationName:(NSNotificationName)name object:(id)object userInfo:(NSDictionary *)info {
    [self postNotification:[NSNotification notificationWithName:name object:object userInfo:info]];
}

- (void)postNotificationName:(NSNotificationName)name
                      object:(NSString *)object
                    userInfo:(NSDictionary *)info
          deliverImmediately:(BOOL)immediately {
    (void)immediately;
    [self postNotificationName:name object:object userInfo:info];
}

- (void)postNotificationName:(NSNotificationName)name
                      object:(NSString *)object
                    userInfo:(NSDictionary *)info
                     options:(NSUInteger)options {
    (void)options;
    [self postNotificationName:name object:object userInfo:info];
}

@end
