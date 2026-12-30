#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

struct swipterm_device_model {
    const char *model;
    const char *identifier;
    const char *description;
    const char *base_type;
};

#include "device_models.inc"

// Matches UniformTypeIdentifiers' private {UTHardwareColor=C[3C](?={?=CCC}i)} ABI.
typedef struct {
    uint8_t type;
    uint8_t pad[3];
    union {
        struct {
            uint8_t r;
            uint8_t g;
            uint8_t b;
        } rgb;
        int32_t index;
    } value;
} SwiptermUTHardwareColor;

static const void *kModelKey = &kModelKey;
static const void *kIdentifierKey = &kIdentifierKey;
static const void *kDescriptionKey = &kDescriptionKey;
static const void *kBaseIdentifierKey = &kBaseIdentifierKey;
static const void *kBaseTypeKey = &kBaseTypeKey;

static Class gDeviceUTTypeClass = Nil;
static IMP gNSObjectInit = NULL;
static os_unfair_lock gCacheLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, UTType *> *gDeviceTypeCache = nil;

static UTType *(*gOrigTypeWithModelCode)(id, SEL, NSString *);
static UTType *(*gOrigTypeWithModelCodeNoResolve)(id, SEL, NSString *);
static UTType *(*gOrigTypeWithModelCodeColor)(id, SEL, NSString *, SwiptermUTHardwareColor);
static UTType *(*gOrigTypeWithTag)(id, SEL, NSString *, NSString *, UTType *);

static int compare_device_model(const void *key, const void *element) {
    const char *model = (const char *)key;
    const struct swipterm_device_model *entry = (const struct swipterm_device_model *)element;
    return strcmp(model, entry->model);
}

static const struct swipterm_device_model *find_device_model(NSString *code) {
    if (![code isKindOfClass:NSString.class] || code.length == 0) {
        return NULL;
    }
    const char *utf8 = code.UTF8String;
    if (!utf8) {
        return NULL;
    }
    return bsearch(utf8, kSwiptermDeviceModels,
                   sizeof(kSwiptermDeviceModels) / sizeof(kSwiptermDeviceModels[0]),
                   sizeof(kSwiptermDeviceModels[0]), compare_device_model);
}

static id swipterm_uttype_copy(id self, SEL _cmd, NSZone *zone) NS_RETURNS_RETAINED;
static id swipterm_uttype_copy(id self, SEL _cmd, NSZone *zone) {
    (void)_cmd;
    (void)zone;
    return self;
}

static UTType *make_device_uttype(NSString *code, const struct swipterm_device_model *entry) {
    os_unfair_lock_lock(&gCacheLock);
    UTType *cached = gDeviceTypeCache[code];
    os_unfair_lock_unlock(&gCacheLock);
    if (cached) {
        return cached;
    }

    // -[UTType init] calls abort(); allocate via +alloc and initialize directly with -[NSObject init].
    id (*alloc_msg)(id, SEL) __attribute__((ns_returns_retained)) = (void *)objc_msgSend;
    id allocated = alloc_msg((id)gDeviceUTTypeClass, @selector(alloc));
    id obj = ((id (*)(id, SEL))gNSObjectInit)(allocated, @selector(init));
    if (!obj) {
        return nil;
    }

    NSString *identifier = [NSString stringWithUTF8String:entry->identifier];
    NSString *description = [NSString stringWithUTF8String:entry->description];
    NSString *baseIdentifier = [NSString stringWithUTF8String:entry->base_type];
    UTType *baseType = [UTType typeWithIdentifier:baseIdentifier];

    objc_setAssociatedObject(obj, kModelKey, [code copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(obj, kIdentifierKey, identifier, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(obj, kDescriptionKey, description, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(obj, kBaseIdentifierKey, baseIdentifier, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (baseType) {
        objc_setAssociatedObject(obj, kBaseTypeKey, baseType, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UTType *result = (UTType *)obj;
    os_unfair_lock_lock(&gCacheLock);
    if (!gDeviceTypeCache) {
        gDeviceTypeCache = [NSMutableDictionary dictionary];
    }
    UTType *existing = gDeviceTypeCache[code];
    if (existing) {
        result = existing;
    } else {
        gDeviceTypeCache[code] = result;
    }
    os_unfair_lock_unlock(&gCacheLock);
    return result;
}

static UTType *resolve_device_model_type(NSString *code, UTType *hostType) {
    if (hostType && hostType.localizedDescription.length > 0) {
        return hostType;
    }
    const struct swipterm_device_model *entry = find_device_model(code);
    if (!entry) {
        return hostType;
    }
    return make_device_uttype(code, entry) ?: hostType;
}

static UTType *hook_type_with_model_code(id self, SEL _cmd, NSString *code) {
    return resolve_device_model_type(code, gOrigTypeWithModelCode(self, _cmd, code));
}

static UTType *hook_type_with_model_code_no_resolve(id self, SEL _cmd, NSString *code) {
    return resolve_device_model_type(code, gOrigTypeWithModelCodeNoResolve(self, _cmd, code));
}

static UTType *hook_type_with_model_code_color(id self, SEL _cmd, NSString *code, SwiptermUTHardwareColor color) {
    return resolve_device_model_type(code, gOrigTypeWithModelCodeColor(self, _cmd, code, color));
}

static UTType *hook_type_with_tag(id self, SEL _cmd, NSString *tag, NSString *tagClass, UTType *supertype) {
    UTType *hostType = gOrigTypeWithTag(self, _cmd, tag, tagClass, supertype);
    if (![tagClass isEqualToString:@"com.apple.device-model-code"]) {
        return hostType;
    }
    UTType *resolved = resolve_device_model_type(tag, hostType);
    if (resolved && (!supertype || [resolved conformsToType:supertype])) {
        return resolved;
    }
    return hostType;
}

__attribute__((constructor)) static void swipterm_install_device_uttypes(void) {
    Class utClass = NSClassFromString(@"UTType");
    if (!utClass) {
        return;
    }
    Method initMethod = class_getInstanceMethod(NSObject.class, @selector(init));
    if (!initMethod) {
        return;
    }
    gNSObjectInit = method_getImplementation(initMethod);

    gDeviceUTTypeClass = objc_allocateClassPair(utClass, "SwiptermDeviceUTType", 0);
    if (!gDeviceUTTypeClass) {
        return;
    }

    class_addMethod(gDeviceUTTypeClass, @selector(identifier), imp_implementationWithBlock(^NSString *(id self) {
        return objc_getAssociatedObject(self, kIdentifierKey);
    }), "@@:");
    class_addMethod(gDeviceUTTypeClass, @selector(localizedDescription), imp_implementationWithBlock(^NSString *(id self) {
        return objc_getAssociatedObject(self, kDescriptionKey);
    }), "@@:");
    class_addMethod(gDeviceUTTypeClass, @selector(description), imp_implementationWithBlock(^NSString *(id self) {
        return objc_getAssociatedObject(self, kIdentifierKey);
    }), "@@:");
    class_addMethod(gDeviceUTTypeClass, @selector(debugDescription), imp_implementationWithBlock(^NSString *(id self) {
        return [NSString stringWithFormat:@"<SwiptermDeviceUTType %@ (%@)>",
                                          objc_getAssociatedObject(self, kIdentifierKey),
                                          objc_getAssociatedObject(self, kDescriptionKey)];
    }), "@@:");
    class_addMethod(gDeviceUTTypeClass, @selector(conformsToType:), imp_implementationWithBlock(^BOOL(id self, UTType *other) {
        if (!other) {
            return NO;
        }
        NSString *otherID = other.identifier;
        NSString *ident = objc_getAssociatedObject(self, kIdentifierKey);
        if ([ident isEqualToString:otherID]) {
            return YES;
        }
        UTType *baseType = objc_getAssociatedObject(self, kBaseTypeKey);
        if (baseType && [baseType conformsToType:other]) {
            return YES;
        }
        NSString *baseID = objc_getAssociatedObject(self, kBaseIdentifierKey);
        return [baseID isEqualToString:otherID] || [otherID isEqualToString:@"public.device"];
    }), "B@:@");
    class_addMethod(gDeviceUTTypeClass, @selector(isEqual:), imp_implementationWithBlock(^BOOL(id self, id other) {
        if (self == other) {
            return YES;
        }
        if (![other isKindOfClass:utClass]) {
            return NO;
        }
        NSString *ident = objc_getAssociatedObject(self, kIdentifierKey);
        return [ident isEqualToString:[(UTType *)other identifier]];
    }), "B@:@");
    class_addMethod(gDeviceUTTypeClass, @selector(hash), imp_implementationWithBlock(^NSUInteger(id self) {
        return [objc_getAssociatedObject(self, kIdentifierKey) hash];
    }), "Q@:");
    class_addMethod(gDeviceUTTypeClass, @selector(isDeclared), imp_implementationWithBlock(^BOOL(id self) {
        (void)self;
        return YES;
    }), "B@:");
    class_addMethod(gDeviceUTTypeClass, @selector(isDynamic), imp_implementationWithBlock(^BOOL(id self) {
        (void)self;
        return NO;
    }), "B@:");
    class_addMethod(gDeviceUTTypeClass, @selector(isPublicType), imp_implementationWithBlock(^BOOL(id self) {
        (void)self;
        return NO;
    }), "B@:");
    class_addMethod(gDeviceUTTypeClass, @selector(copyWithZone:), (IMP)swipterm_uttype_copy, "@@:^{_NSZone=}");
    class_addMethod(gDeviceUTTypeClass, @selector(supertypes), imp_implementationWithBlock(^NSSet<UTType *> *(id self) {
        UTType *baseType = objc_getAssociatedObject(self, kBaseTypeKey);
        if (baseType) {
            return [baseType.supertypes setByAddingObject:baseType];
        }
        UTType *device = [UTType typeWithIdentifier:@"public.device"];
        return device ? [NSSet setWithObject:device] : [NSSet set];
    }), "@@:");
    class_addMethod(gDeviceUTTypeClass, @selector(tags), imp_implementationWithBlock(^NSDictionary *(id self) {
        NSString *model = objc_getAssociatedObject(self, kModelKey);
        return model ? @{@"com.apple.device-model-code" : @[model]} : @{};
    }), "@@:");

    objc_registerClassPair(gDeviceUTTypeClass);

    Method method;
    if ((method = class_getClassMethod(utClass, NSSelectorFromString(@"_typeWithDeviceModelCode:")))) {
        gOrigTypeWithModelCode = (UTType *(*)(id, SEL, NSString *))method_getImplementation(method);
        method_setImplementation(method, (IMP)hook_type_with_model_code);
    }
    if ((method = class_getClassMethod(utClass, NSSelectorFromString(@"_typeWithDeviceModelCodeWithoutResolvingCurrentDevice:")))) {
        gOrigTypeWithModelCodeNoResolve = (UTType *(*)(id, SEL, NSString *))method_getImplementation(method);
        method_setImplementation(method, (IMP)hook_type_with_model_code_no_resolve);
    }
    if ((method = class_getClassMethod(utClass, NSSelectorFromString(@"_typeWithDeviceModelCode:enclosureColor:")))) {
        gOrigTypeWithModelCodeColor = (UTType *(*)(id, SEL, NSString *, SwiptermUTHardwareColor))method_getImplementation(method);
        method_setImplementation(method, (IMP)hook_type_with_model_code_color);
    }
    if ((method = class_getClassMethod(utClass, @selector(typeWithTag:tagClass:conformingToType:)))) {
        gOrigTypeWithTag = (UTType *(*)(id, SEL, NSString *, NSString *, UTType *))method_getImplementation(method);
        method_setImplementation(method, (IMP)hook_type_with_tag);
    }
}
