#define __STDC_WANT_LIB_EXT1__ 1
#include "password.h"
#include "user.h"

int od_passwd(char *name, char *location, char *auth) {
    if (location && strcmp(location, "/Local/Default")) {
        errx(1, "only /Local/Default is available");
    }
    printf("Changing password for %s.\n", name);
    CFMutableDictionaryRef record = load_user(name, auth);
    for (;;) {
        char *input = getpass("New password:");
        if (!input || !*input) {
            printf("Password unchanged.\n");
            exit(0);
        }
        char *password = strdup(input);
        if (!password) {
            err(1, "strdup");
        }
        char *verify = getpass("Retype new password:");
        bool match = verify && !strcmp(password, verify);
        CFDataRef hash = match ? shadow_hash(password) : nullptr;
        memset_s(password, strlen(password), 0, strlen(password));
        free(password);
        if (!match) {
            printf("Mismatch; try again, EOF to quit.\n");
            continue;
        }
        if (!hash) {
            errx(1, "cannot encode password");
        }
        CFArrayRef values = CFArrayCreate(nullptr, (const void **)&hash, 1, &kCFTypeArrayCallBacks);
        CFDictionarySetValue(record, CFSTR("ShadowHashData"), values);
        CFRelease(values);
        CFRelease(hash);
        save_record(record);
        CFRelease(record);
        return 0;
    }
}
