#include "path_methods.h"

@interface TDDistiller : NSObject
- (void)saveAndDistillWithCompletionHandler:(void (^)(uintptr_t, void *))completion;
@end

@interface TDAssetPack : NSObject
@property(copy) NSString *outputPath;
@end

static const path_method methods[] = {
    {"CTDPSDPreviewRef", "initWithPath:", .paths = 1 << 0},
    {"CoreThemeDocument", "addThemeBitSourceAtPath:", .paths = 1 << 0},
    {"CoreThemeDocument", "addThemeBitSourceAtPath:createProductions:", .paths = 1 << 0},
    {"CoreThemeDocument", "assetAtPath:", .paths = 1 << 0},
    {"CoreThemeDocument", "pathToAsset:", .translate_result = true},
    {"CoreThemeDocument", "pathToRepresentedDocument", .translate_result = true},
    {"CoreThemeDocument", "rootPathForProductionData", .translate_result = true},
    {"CoreThemeDocument", "setPathToRepresentedDocument:", .paths = 1 << 0},
    {"TDAssetPack", "outputPath", .translate_result = true},
    {"TDAssetPack", "setOutputPath:", .paths = 1 << 0},
    {"TDDistiller", "documentPath", .translate_result = true},
    {"TDDistillRunner", "runDistillWithDocumentURL:outputURL:attemptIncremental:forceDistill:", .paths = 1 << 0,
     .creates = 1 << 1},
    {"TDProMergeableCommonAssetStorage", "initWithPath:", .creates = 1 << 0},
};

// MARK: - Distillers

typedef void (^completion_handler)(uintptr_t, void *);

static const char written_files;

static NSArray<NSValue *> *begin_creations(NSArray<NSString *> *files) {
    NSMutableArray<NSValue *> *creations = [NSMutableArray array];
    for (NSString *file in files) {
        [creations addObject:[NSValue valueWithPointer:swipterm_creation_begin(file.fileSystemRepresentation)]];
    }
    return creations;
}

static void end_creations(NSArray<NSValue *> *creations) {
    for (NSValue *creation in creations) {
        swipterm_creation_end(creation.pointerValue);
    }
}

// Creates the file at `outputPath` and those of the asset packs, which `usingAssetPackMapping` enumerates.
static void route_distiller(const char *name, const char *initializer) {
    Class cls = objc_getClass(name);
    SEL selector = sel_registerName(initializer);
    Method method = class_getInstanceMethod(cls, selector);
    if (method == nullptr) {
        return;
    }
    bool packs = strstr(initializer, "usingAssetPackMapping:") != nullptr;
    void *(*original)(void *, SEL, void *, void *, void *, void *, void *) = (void *)method_getImplementation(method);
    swipterm_objc_route(
        cls, selector,
        imp_implementationWithBlock(^void *(void *self, void *a0, NSString *output, void *a2, void *a3, void *a4) {
            NSMutableArray<NSString *> *files = [NSMutableArray array];
            char host[PATH_MAX];
            if (!swipterm_path_to_host(output.fileSystemRepresentation, host, true)) {
                CFRelease(self);
                return nullptr;
            }
            [files addObject:@(host)];
            for (TDAssetPack *pack in packs ? (__bridge id<NSFastEnumeration>)a3 : nil) {
                if (swipterm_path_to_host(pack.outputPath.fileSystemRepresentation, host, true)) {
                    [files addObject:@(host)];
                }
            }
            NSArray<NSValue *> *creations = begin_creations(files);
            void *result = original(self, selector, a0, (__bridge void *)files.firstObject, a2, a3, a4);
            end_creations(creations);
            if (result != nullptr) {
                objc_setAssociatedObject((__bridge id)result, &written_files, files, OBJC_ASSOCIATION_RETAIN);
            }
            return result;
        }));
}

// Finishing replaces the files with compact ones.
static void route_distillation(void) {
    Class cls = objc_getClass("TDDistiller");
    SEL selector = @selector(saveAndDistillWithCompletionHandler:);
    Method method = class_getInstanceMethod(cls, selector);
    if (method == nullptr) {
        return;
    }
    void (*original)(id, SEL, completion_handler) = (void *)method_getImplementation(method);
    swipterm_objc_route(cls, selector, imp_implementationWithBlock(^(id self, completion_handler completion) {
                            NSArray<NSValue *> *creations =
                                begin_creations(objc_getAssociatedObject(self, &written_files));
                            original(self, selector, ^(uintptr_t success, void *error) {
                                end_creations(creations);
                                if (completion != nil) {
                                    completion(success, error);
                                }
                            });
                        }));
}

__attribute__((constructor)) static void initialize(void) {
    route_path_methods(methods, sizeof(methods) / sizeof(*methods));
    route_distiller("TDDistiller", "initWithDocument:outputPath:");
    route_distiller("TDDistiller", "initWithDocument:outputPath:attemptIncremental:");
    route_distiller("TDDistiller", "initWithDocument:outputPath:attemptIncremental:versionString:");
    route_distiller("TDDistiller", "initWithDocument:outputPath:versionString:");
    route_distiller("TDAssetPackDistiller",
                    "initWithDocument:outputPath:versionString:usingAssetPackMapping:attemptIncremental:");
    route_distillation();
}
