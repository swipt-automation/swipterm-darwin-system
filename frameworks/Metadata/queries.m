#include <stdatomic.h>

#import "metadata.h"

#define QUERY_KEY(name) SWIPTERM_EXPORT const CFStringRef kMDQuery##name = CFSTR("kMDQuery" #name)
QUERY_KEY(DidFinishNotification);
QUERY_KEY(DidUpdateNotification);
QUERY_KEY(ScopeAllIndexed);
QUERY_KEY(ScopeComputer);
QUERY_KEY(ScopeComputerIndexed);
QUERY_KEY(ScopeHome);
QUERY_KEY(UpdateAddedItems);
QUERY_KEY(UpdateChangedItems);
QUERY_KEY(UpdateRemovedItems);

static NSArray<NSString *> *computer(void) {
    return @[ NSHomeDirectory(), @"/Applications", @"/Library/Developer" ];
}

@interface SwiptermMetadataQuery : NSObject
@property(copy) metadata_condition condition;
@property(copy) NSArray<NSString *> *scope;
@property(copy) NSArray<NSMutableDictionary *> *results;
@property(strong) dispatch_queue_t delivery;
@end

// A query keeps the run loop it was executed on running, which is where its notifications arrive.
@implementation SwiptermMetadataQuery {
    dispatch_queue_t _queue;
    CFRunLoopRef _loop;
    CFRunLoopSourceRef _source;
    FSEventStreamRef _changes;
    NSUInteger _paused;
    BOOL _pending;
    atomic_bool _stopped;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.apple.metadata.query", DISPATCH_QUEUE_SERIAL);
        _scope = computer();
        _results = @[];
    }
    return self;
}

- (void)dealloc {
    [self stop];
    if (_loop != nullptr) {
        CFRelease(_loop);
    }
}

// Finds the items as Spotlight does, which looks neither into packages nor at what is hidden or marked not to be
// indexed. Returns nil once the query is stopped.
- (NSArray<NSMutableDictionary *> *)gather {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *found = [NSMutableDictionary dictionary];
    for (NSString *base in _scope) {
        NSDirectoryEnumerator<NSString *> *files = [NSFileManager.defaultManager enumeratorAtPath:base];
        for (NSString *name in files) {
            @autoreleasepool {
                if (_stopped) {
                    return nil;
                }
                NSString *path = [base stringByAppendingPathComponent:name];
                if ([name.lastPathComponent hasPrefix:@"."] || [name.pathExtension isEqual:@"noindex"] ||
                    [path hasSuffix:@"/Library/Caches"]) {
                    [files skipDescendants];
                    continue;
                }
                NSMutableDictionary *item = metadata_item(path);
                if (item != nil && _condition(item)) {
                    found[path] = item;
                }
                if (metadata_is_package(path)) {
                    [files skipDescendants];
                }
            }
        }
    }
    NSArray *paths = [found.allKeys sortedArrayUsingSelector:@selector(compare:)];
    return [found objectsForKeys:paths notFoundMarker:[NSMutableDictionary dictionary]];
}

- (void)post:(CFStringRef)notification changes:(NSDictionary *)changes {
    [NSNotificationCenter.defaultCenter postNotificationName:(__bridge NSString *)notification
                                                      object:self
                                                    userInfo:changes];
}

- (void)deliver:(void (^)(SwiptermMetadataQuery *query))block {
    __weak SwiptermMetadataQuery *weak = self;
    void (^perform)(void) = ^{
        SwiptermMetadataQuery *query = weak;
        if (query != nil && !query->_stopped) {
            block(query);
        }
    };
    if (_delivery != nil) {
        dispatch_async(_delivery, perform);
    } else {
        CFRunLoopPerformBlock(_loop, kCFRunLoopCommonModes, perform);
        CFRunLoopWakeUp(_loop);
    }
}

- (void)update:(NSArray<NSMutableDictionary *> *)results {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *old = [NSMutableDictionary dictionary];
    for (NSMutableDictionary *item in self.results) {
        old[item[@"kMDItemPath"]] = item;
    }
    NSMutableArray *added = [NSMutableArray array], *changed = [NSMutableArray array];
    for (NSMutableDictionary *item in results) {
        NSMutableDictionary *previous = old[item[@"kMDItemPath"]];
        if (previous == nil) {
            [added addObject:item];
        } else if (![previous[@"kMDItemFSContentChangeDate"] isEqual:item[@"kMDItemFSContentChangeDate"]]) {
            [changed addObject:item];
        }
        [old removeObjectForKey:item[@"kMDItemPath"]];
    }
    if (added.count == 0 && changed.count == 0 && old.count == 0) {
        return;
    }
    self.results = results;
    [self post:kMDQueryDidUpdateNotification
        changes:@{
            (__bridge NSString *)kMDQueryUpdateAddedItems : added,
            (__bridge NSString *)kMDQueryUpdateChangedItems : changed,
            (__bridge NSString *)kMDQueryUpdateRemovedItems : old.allValues,
        }];
}

- (void)refresh {
    @synchronized(self) {
        _pending = _paused > 0;
        if (_pending) {
            return;
        }
    }
    NSArray *results = [self gather];
    if (results != nil) {
        [self deliver:^(SwiptermMetadataQuery *query) { [query update:results]; }];
    }
}

static void files_changed(ConstFSEventStreamRef, void *info, size_t, void *, const FSEventStreamEventFlags[],
                          const FSEventStreamEventId[]) {
    ((__bridge void (^)(void))info)();
}

- (void)watch {
    __weak SwiptermMetadataQuery *weak = self;
    void (^refresh)(void) = ^{ [weak refresh]; };
    FSEventStreamContext context = {.info = (__bridge void *)refresh, .retain = CFRetain, .release = CFRelease};
    // A build changes files all the time, but its products appear once.
    CFTimeInterval latency = 10;
    _changes = FSEventStreamCreate(nullptr, files_changed, &context, (__bridge CFArrayRef)_scope,
                                   kFSEventStreamEventIdSinceNow, latency, kFSEventStreamCreateFlagNone);
    if (_changes != nullptr) {
        FSEventStreamSetDispatchQueue(_changes, _queue);
        FSEventStreamStart(_changes);
    }
}

static void keep_running(void *) {}

- (void)execute:(CFOptionFlags)options {
    [self stop];
    _stopped = false;
    if (options & kMDQuerySynchronous) {
        self.results = [self gather];
        [self post:kMDQueryDidFinishNotification changes:nil];
        if (!(options & kMDQueryWantsUpdates)) {
            return;
        }
    }
    if (_delivery == nil) {
        if (_loop == nullptr) {
            _loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
        }
        CFRunLoopSourceContext context = {.perform = keep_running};
        _source = CFRunLoopSourceCreate(nullptr, 0, &context);
        CFRunLoopAddSource(_loop, _source, kCFRunLoopCommonModes);
    }
    if (options & kMDQueryWantsUpdates) {
        [self watch];
    }
    if (options & kMDQuerySynchronous) {
        return;
    }
    dispatch_async(_queue, ^{
        NSArray *results = [self gather];
        if (results != nil) {
            [self deliver:^(SwiptermMetadataQuery *query) {
                query.results = results;
                [query post:kMDQueryDidFinishNotification changes:nil];
            }];
        }
    });
}

- (void)stop {
    _stopped = true;
    if (_changes != nullptr) {
        FSEventStreamStop(_changes);
        FSEventStreamInvalidate(_changes);
        FSEventStreamRelease(_changes);
        _changes = nullptr;
    }
    if (_source != nullptr) {
        CFRunLoopSourceInvalidate(_source);
        CFRelease(_source);
        _source = nullptr;
    }
}

- (void)pause {
    @synchronized(self) {
        _paused++;
    }
}

- (void)resume {
    @synchronized(self) {
        if (_paused == 0 || --_paused > 0 || !_pending) {
            return;
        }
    }
    dispatch_async(_queue, ^{ [self refresh]; });
}

@end

SWIPTERM_EXPORT MDQueryRef MDQueryCreate(CFAllocatorRef, CFStringRef expression, CFArrayRef, CFArrayRef) {
    metadata_condition condition = expression == nullptr ? nil : metadata_parse((__bridge NSString *)expression);
    if (condition == nil) {
        return nullptr;
    }
    SwiptermMetadataQuery *query = [SwiptermMetadataQuery new];
    query.condition = condition;
    return (__bridge_retained MDQueryRef)query;
}

SWIPTERM_EXPORT void MDQuerySetSearchScope(MDQueryRef ref, CFArrayRef scope, OptionBits) {
    NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
    for (id location in (__bridge NSArray *)scope) {
        NSString *path = [location isKindOfClass:NSURL.class] ? [location path] : location;
        if ([path isEqual:(__bridge NSString *)kMDQueryScopeHome]) {
            [paths addObject:NSHomeDirectory()];
        } else if ([path hasPrefix:@"kMDQueryScope"]) {
            [paths addObjectsFromArray:computer()];
        } else {
            [paths addObject:path];
        }
    }
    ((__bridge SwiptermMetadataQuery *)ref).scope = paths.array;
}

SWIPTERM_EXPORT void MDQuerySetDispatchQueue(MDQueryRef ref, dispatch_queue_t queue) {
    ((__bridge SwiptermMetadataQuery *)ref).delivery = queue;
}

SWIPTERM_EXPORT Boolean MDQueryExecute(MDQueryRef ref, CFOptionFlags options) {
    [(__bridge SwiptermMetadataQuery *)ref execute:options];
    return ref != nullptr;
}

SWIPTERM_EXPORT void MDQueryStop(MDQueryRef ref) {
    [(__bridge SwiptermMetadataQuery *)ref stop];
}

SWIPTERM_EXPORT void MDQueryEnableUpdates(MDQueryRef ref) {
    [(__bridge SwiptermMetadataQuery *)ref resume];
}

SWIPTERM_EXPORT void MDQueryDisableUpdates(MDQueryRef ref) {
    [(__bridge SwiptermMetadataQuery *)ref pause];
}

SWIPTERM_EXPORT CFIndex MDQueryGetResultCount(MDQueryRef ref) {
    return (CFIndex)((__bridge SwiptermMetadataQuery *)ref).results.count;
}

SWIPTERM_EXPORT const void *MDQueryGetResultAtIndex(MDQueryRef ref, CFIndex index) {
    NSArray *results = ((__bridge SwiptermMetadataQuery *)ref).results;
    return (NSUInteger)index < results.count ? (__bridge const void *)results[(NSUInteger)index] : nullptr;
}

SWIPTERM_EXPORT void *MDQueryGetAttributeValueOfResultAtIndex(MDQueryRef ref, CFStringRef key, CFIndex index) {
    return (__bridge void *)metadata_attribute((__bridge NSMutableDictionary *)MDQueryGetResultAtIndex(ref, index),
                                               (__bridge NSString *)key);
}
