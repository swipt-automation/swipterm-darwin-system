#import "foundation.h"

#import <objc/message.h>

extern CFDictionaryRef _CFPrefsCopyAppDictionary(CFStringRef application);
extern void _CFXPreferencesRegisterDefaultValues(CFDictionaryRef defaults);
extern CFArrayRef _CFXPreferencesCopyVolatileSourceNames(void);
extern CFDictionaryRef _CFXPreferencesCopyDictionaryForNamedVolatileSource(CFStringRef name);
extern void _CFXPreferencesReplaceValuesInNamedVolatileSource(CFStringRef name, CFDictionaryRef values);
extern void _CFXPreferencesRemoveNamedVolatileSource(CFStringRef name);

static NSString *current_application(void) {
    NSString *identifier = (__bridge NSString *)CFBundleGetIdentifier(CFBundleGetMainBundle());
    return identifier.length > 0 ? identifier : @(getprogname());
}

static void domain_replace(NSString *domain, NSDictionary *values) {
    NSDictionary *existing = CFBridgingRelease(CFPreferencesCopyMultiple(
        nullptr, (__bridge CFStringRef)domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    NSMutableArray *removed = [existing.allKeys mutableCopy];
    [removed removeObjectsInArray:values.allKeys ?: @[]];
    CFPreferencesSetMultiple((__bridge CFDictionaryRef)(values ?: @{}), (__bridge CFArrayRef)removed,
                             (__bridge CFStringRef)domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

// MARK: - User defaults

@interface SwiptermUserDefaults : NSUserDefaults
@end

@implementation SwiptermUserDefaults {
    NSString *_domain;
    BOOL _customSuite;
}

- (instancetype)init {
    return [self initWithSuiteName:nil];
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"

- (instancetype)initWithSuiteName:(NSString *)suite {
    struct objc_super base = {.receiver = self, .super_class = NSObject.class};
    self = ((id (*)(struct objc_super *, SEL))objc_msgSendSuper)(&base, @selector(init));
    if (self == nil) {
        return nil;
    }
    NSString *application = current_application();
    if ([suite isEqualToString:application] || [suite isEqualToString:NSGlobalDomain]) {
        return nil;
    }
    _customSuite = suite.length > 0;
    _domain = _customSuite ? [suite copy] : application;
    return self;
}

#pragma clang diagnostic pop

- (instancetype)initWithUser:(NSString *)user {
    (void)user;
    return [self initWithSuiteName:nil];
}

- (void)_willBeginKeyValueObserving {
}

- (void)_didEndKeyValueObserving {
}

- (NSArray *)searchList {
    return @[];
}

- (void)setSearchList:(NSArray *)list {
    (void)list;
}

- (id)objectForKey:(NSString *)key {
    if (key == nil) {
        return nil;
    }
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)_domain));
}

- (id)objectForKey:(NSString *)key inDomain:(NSString *)domain {
    if (key == nil || domain.length == 0) {
        return nil;
    }
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)domain));
}

- (void)setObject:(id)value forKey:(NSString *)key inDomain:(NSString *)domain {
    if (key == nil || domain.length == 0) {
        return;
    }
    [self willChangeValueForKey:key];
    CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)domain,
                          kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    [self didChangeValueForKey:key];
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

- (void)setObject:(id)value forKey:(NSString *)key {
    [self setObject:value forKey:key inDomain:_domain];
}

- (void)removeObjectForKey:(NSString *)key inDomain:(NSString *)domain {
    [self setObject:nil forKey:key inDomain:domain];
}

- (void)removeObjectForKey:(NSString *)key {
    [self setObject:nil forKey:key inDomain:_domain];
}

- (id)valueForKey:(NSString *)key {
    return [self objectForKey:key];
}

- (void)setValue:(id)value forKey:(NSString *)key {
    [self setObject:value forKey:key];
}

- (NSString *)stringForKey:(NSString *)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSString.class]) {
        return value;
    }
    return [value isKindOfClass:NSNumber.class] ? [value stringValue] : nil;
}

- (NSArray *)arrayForKey:(NSString *)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSArray.class] ? value : nil;
}

- (NSDictionary *)dictionaryForKey:(NSString *)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (NSData *)dataForKey:(NSString *)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSData.class] ? value : nil;
}

- (NSArray<NSString *> *)stringArrayForKey:(NSString *)key {
    NSArray *value = [self arrayForKey:key];
    for (id element in value) {
        if (![element isKindOfClass:NSString.class]) {
            return nil;
        }
    }
    return value;
}

- (NSInteger)integerForKey:(NSString *)key {
    return key == nil
               ? 0
               : CFPreferencesGetAppIntegerValue((__bridge CFStringRef)key, (__bridge CFStringRef)_domain, nullptr);
}

- (long)longForKey:(NSString *)key {
    return (long)[self integerForKey:key];
}

- (float)floatForKey:(NSString *)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class] ? [value floatValue] : 0;
}

- (double)doubleForKey:(NSString *)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class] ? [value doubleValue] : 0;
}

- (BOOL)boolForKey:(NSString *)key {
    return key != nil &&
           CFPreferencesGetAppBooleanValue((__bridge CFStringRef)key, (__bridge CFStringRef)_domain, nullptr);
}

- (NSURL *)URLForKey:(NSString *)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSData.class]) {
        return [NSKeyedUnarchiver unarchivedObjectOfClass:NSURL.class fromData:value error:nil];
    }
    if ([value isKindOfClass:NSString.class]) {
        NSString *path = [value stringByExpandingTildeInPath];
        return [path isAbsolutePath] ? [NSURL fileURLWithPath:path isDirectory:NO] : [NSURL URLWithString:value];
    }
    return nil;
}

- (void)setInteger:(NSInteger)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setLong:(long)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setFloat:(float)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setDouble:(double)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setBool:(BOOL)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setURL:(NSURL *)url forKey:(NSString *)key {
    NSData *data =
        url == nil ? nil : [NSKeyedArchiver archivedDataWithRootObject:url requiringSecureCoding:YES error:nil];
    [self setObject:data forKey:key];
}

- (void)registerDefaults:(NSDictionary<NSString *, id> *)defaults {
    if (defaults.count == 0) {
        return;
    }
    _CFXPreferencesRegisterDefaultValues((__bridge CFDictionaryRef)defaults);
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

- (void)addSuiteNamed:(NSString *)suite {
    CFPreferencesAddSuitePreferencesToApp((__bridge CFStringRef)_domain, (__bridge CFStringRef)suite);
}

- (void)removeSuiteNamed:(NSString *)suite {
    CFPreferencesRemoveSuitePreferencesFromApp((__bridge CFStringRef)_domain, (__bridge CFStringRef)suite);
}

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    return CFBridgingRelease(_CFPrefsCopyAppDictionary((__bridge CFStringRef)_domain)) ?: @{};
}

- (NSArray<NSString *> *)volatileDomainNames {
    return CFBridgingRelease(_CFXPreferencesCopyVolatileSourceNames()) ?: @[];
}

- (NSDictionary<NSString *, id> *)volatileDomainForName:(NSString *)name {
    if (_customSuite && [name isEqualToString:NSArgumentDomain]) {
        return @{};
    }
    return name == nil
               ? nil
               : CFBridgingRelease(_CFXPreferencesCopyDictionaryForNamedVolatileSource((__bridge CFStringRef)name));
}

- (void)setVolatileDomain:(NSDictionary<NSString *, id> *)domain forName:(NSString *)name {
    if (name == nil || domain == nil) {
        return;
    }
    _CFXPreferencesReplaceValuesInNamedVolatileSource((__bridge CFStringRef)name, (__bridge CFDictionaryRef)domain);
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

- (void)removeVolatileDomainForName:(NSString *)name {
    if (name == nil) {
        return;
    }
    _CFXPreferencesRemoveNamedVolatileSource((__bridge CFStringRef)name);
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

- (NSArray *)persistentDomainNames {
    return CFBridgingRelease(CFPreferencesCopyApplicationList(kCFPreferencesCurrentUser, kCFPreferencesAnyHost)) ?: @[];
}

- (NSDictionary<NSString *, id> *)persistentDomainForName:(NSString *)name {
    if (name.length == 0) {
        return nil;
    }
    NSDictionary *values = CFBridgingRelease(CFPreferencesCopyMultiple(
        nullptr, (__bridge CFStringRef)name, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    return values.count == 0 ? nil : values;
}

- (void)setPersistentDomain:(NSDictionary<NSString *, id> *)domain forName:(NSString *)name {
    if (name.length == 0) {
        return;
    }
    domain_replace(name, domain);
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

- (void)removePersistentDomainForName:(NSString *)name {
    if (name.length == 0) {
        return;
    }
    domain_replace(name, nil);
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

- (BOOL)objectIsForcedForKey:(NSString *)key {
    (void)key;
    return NO;
}

- (BOOL)objectIsForcedForKey:(NSString *)key inDomain:(NSString *)domain {
    (void)key, (void)domain;
    return NO;
}

- (BOOL)synchronize {
    return CFPreferencesAppSynchronize((__bridge CFStringRef)_domain);
}

@end

// MARK: - Init

void defaults_init(void) {
    static SwiptermUserDefaults *standard;
    Class defaults = NSUserDefaults.class;
    hook_alloc(defaults, SwiptermUserDefaults.class);
    hook(defaults, @selector(standardUserDefaults), true, ^id(IMP original) {
        return ^NSUserDefaults *(id self) {
            @synchronized(defaults) {
                if (standard == nil) {
                    standard = [[SwiptermUserDefaults alloc] initWithSuiteName:nil];
                }
                return standard;
            }
        };
    });
    hook(defaults, @selector(resetStandardUserDefaults), true, ^id(IMP original) {
        return ^(id self) {
            @synchronized(defaults) {
                [standard synchronize];
                standard = nil;
            }
        };
    });
}
