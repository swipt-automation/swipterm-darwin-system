#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>

int main(void) {
    @autoreleasepool {
        unsigned count = 0;
        Class *classes = objc_copyClassList(&count);
        for (unsigned i = 0; i < count; i++) {
            for (int meta = 0; meta <= 1; meta++) {
                Class cls = meta ? object_getClass(classes[i]) : classes[i];
                unsigned n = 0;
                Method *methods = class_copyMethodList(cls, &n);
                for (unsigned j = 0; j < n; j++) {
                    Method method = methods[j];
                    Dl_info info;
                    if (!dladdr((const void *)method_getImplementation(method), &info)) {
                        continue;
                    }
                    const char *library = strrchr(info.dli_fname, '/');
                    if (!library || (strcmp(library, "/Foundation") && strcmp(library, "/CoreFoundation"))) {
                        continue;
                    }
                    printf("%s\t%c%s\t%s\t%s\n", library + 1, meta ? '+' : '-', class_getName(cls),
                           sel_getName(method_getName(method)), method_getTypeEncoding(method));
                }
                free(methods);
            }
        }
        free(classes);
    }
}
