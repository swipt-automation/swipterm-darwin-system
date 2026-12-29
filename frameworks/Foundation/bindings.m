#import "foundation.h"

#import <objc/runtime.h>
#include <string.h>

// Foundation's KVC accessors perform the typed method calls and ivar loads and stores, including boxing scalars.
@interface NSObject (SwiptermKeyValueAccessors)
- (instancetype)initWithContainerClassID:(id)identifier key:(NSString *)key method:(Method)method;
- (instancetype)initWithContainerClassID:(id)identifier key:(NSString *)key containerIsa:(Class)cls ivar:(Ivar)ivar;
@end

extern id _NSGetUsingKeyValueGetter(id object, id getter);
extern void _NSSetUsingKeyValueSetter(id object, id setter, id value);

@interface SwiptermKeyValueBinding : NSObject
@property(nonatomic, readonly) Class targetClass;
@property(nonatomic, readonly, copy) NSString *key;
@property(nonatomic, readonly) BOOL isScalarProperty;
@end

static Method binding_method(Class cls, NSString *key, NSString *capitalized, bool setter, NSString *prefix) {
    NSString *name = [NSString stringWithFormat:@"%@%@%@", prefix, setter ? @"set" : @"get", capitalized];
    if (setter) {
        return class_getInstanceMethod(cls, NSSelectorFromString([name stringByAppendingString:@":"]));
    }
    Method method = class_getInstanceMethod(cls, NSSelectorFromString(name));
    return method ?: class_getInstanceMethod(cls, NSSelectorFromString([prefix stringByAppendingString:key]));
}

@implementation SwiptermKeyValueBinding {
    id _accessor;
}

- (instancetype)initWithClass:(Class)cls key:(NSString *)key typeMask:(NSUInteger)mask {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _targetClass = cls;
    _key = [key copy];
    if (key.length == 0) {
        return self;
    }

    // Legacy bindings use bit 0 for writes. Bit 1 selects stored access, where private accessors and then
    // ivars take precedence over public methods. The two modes also reverse the order of the ivar names.
    bool setter = (mask & 1) != 0;
    bool stored = (mask & 2) != 0;
    NSString *first = [[key substringToIndex:1] uppercaseString];
    NSString *capitalized = [first stringByAppendingString:[key substringFromIndex:1]];
    Method method = stored ? nullptr : binding_method(cls, key, capitalized, setter, @"");
    if (method == nullptr) {
        method = binding_method(cls, key, capitalized, setter, @"_");
    }
    Ivar ivar = nullptr;
    if (method == nullptr && [cls accessInstanceVariablesDirectly]) {
        NSString *underscored = [@"_" stringByAppendingString:key];
        ivar = class_getInstanceVariable(cls, (stored ? underscored : key).UTF8String);
        if (ivar == nullptr) {
            ivar = class_getInstanceVariable(cls, (stored ? key : underscored).UTF8String);
        }
    }
    if (stored && method == nullptr && ivar == nullptr) {
        method = binding_method(cls, key, capitalized, setter, @"");
    }

    if (method == nullptr && ivar == nullptr) {
        return self;
    }
    char type[32];
    if (method != nullptr) {
        if (setter) {
            method_getArgumentType(method, 2, type, sizeof(type));
        } else {
            method_getReturnType(method, type, sizeof(type));
        }
    }
    const char *encoding = method != nullptr ? type : ivar_getTypeEncoding(ivar);
    if (*encoding != '@' && strchr("cCsSiIlLqQfdB", *encoding) == nullptr) {
        return self;
    }
    _isScalarProperty = *encoding != '@';
    if (method != nullptr) {
        Class accessor = objc_lookUpClass(setter ? "NSKeyValueMethodSetter" : "NSKeyValueMethodGetter");
        _accessor = [[accessor alloc] initWithContainerClassID:cls key:key method:method];
    } else {
        Class accessor = objc_lookUpClass(setter ? "NSKeyValueIvarSetter" : "NSKeyValueIvarGetter");
        _accessor = [[accessor alloc] initWithContainerClassID:cls key:key containerIsa:cls ivar:ivar];
    }
    return self;
}

- (id)getValueFromObject:(id)object {
    return _accessor != nil ? _NSGetUsingKeyValueGetter(object, _accessor) : [object valueForUndefinedKey:_key];
}

- (void)setValue:(id)value inObject:(id)object {
    if (_accessor != nil) {
        _NSSetUsingKeyValueSetter(object, _accessor, value);
    } else {
        [object setValue:value forUndefinedKey:_key];
    }
}

@end

// DevToolsCore sends this message to a stack slot containing only the class pointer.
static id binding_for_key(__unsafe_unretained id object, SEL, NSString *key, NSUInteger mask) {
    return [[SwiptermKeyValueBinding alloc] initWithClass:object_getClass(object) key:key typeMask:mask];
}

__attribute__((constructor)) static void bindings_init(void) {
    SEL selector = sel_registerName("keyValueBindingForKey:typeMask:");
    class_addMethod(NSObject.class, selector, (IMP)binding_for_key, "@32@0:8@16Q24");
}
