#import "appkit.h"
#import <objc/message.h>
#include <pthread.h>

SWIPTERM_EXPORT NSString *const IBCocoaFramework = @"IBCocoaFramework";

@interface NSResponder ()
- (void)_objc_initiateDealloc;
- (void)_dealloc;
@end

static void destroy_responder(void *context) {
    [(__bridge NSResponder *)context _dealloc];
}

// The runtime performs the atomic decrement and marks weak references unavailable
// before the last release dispatches deallocation to the main thread.
extern bool _objc_rootReleaseWasZero(id object);

static void release_responder(__unsafe_unretained NSResponder *object, SEL selector) {
    if (_objc_rootReleaseWasZero(object)) {
        [object _objc_initiateDealloc];
    }
}

@implementation NSResponder

+ (void)initialize {
    if (self != NSResponder.class) {
        return;
    }
    // Install only on NSResponder. Subclasses inherit the override and retain stays native.
    SEL release = sel_registerName("release");
    Method inherited = class_getInstanceMethod(self, release);
    class_addMethod(self, release, (IMP)release_responder, method_getTypeEncoding(inherited));
}

- (void)_objc_initiateDealloc {
    if (pthread_main_np()) {
        [self _dealloc];
    } else {
        dispatch_async_f(dispatch_get_main_queue(), (__bridge void *)self, destroy_responder);
    }
}

- (void)_dealloc {
    ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("dealloc"));
}

- (BOOL)acceptsFirstResponder {
    return NO;
}

- (BOOL)becomeFirstResponder {
    return YES;
}

- (BOOL)resignFirstResponder {
    return YES;
}

@end

@interface NSObject (AppKitBindings)
@end

@implementation NSObject (AppKitBindings)
static char bindingNamesKey;

+ (void)exposeBinding:(NSString *)name {
    @synchronized(self) {
        NSMutableArray *names = objc_getAssociatedObject(self, &bindingNamesKey);
        if (!names) {
            names = [NSMutableArray array];
            objc_setAssociatedObject(self, &bindingNamesKey, names, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (![names containsObject:name]) {
            [names addObject:name];
        }
    }
}

- (NSArray *)exposedBindings {
    NSMutableSet *names = [NSMutableSet set];
    for (Class cls = self.class; cls; cls = class_getSuperclass(cls)) {
        @synchronized(cls) {
            NSArray *bindings = objc_getAssociatedObject(cls, &bindingNamesKey);
            if (bindings) {
                [names addObjectsFromArray:bindings];
            }
        }
    }
    return names.allObjects;
}

- (void)bind:(NSString *)name toObject:(id)object withKeyPath:(NSString *)path options:(NSDictionary *)options {
    [NSException raise:@"NSInvalidArgumentException" format:@"%@ does not expose the binding %@", self, name];
}

- (NSDictionary *)infoForBinding:(NSString *)name {
    return nil;
}

- (void)unbind:(NSString *)name {
}

@end
