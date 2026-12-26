#pragma once

#import "tool.h"
#import <Security/SecCodeSigner.h>
#import <Security/SecStaticCodePriv.h>

typedef struct {
    int verbose;
    const char *entitlements;
    const char *requirements;
    const char *certificates;
    const char *cms;
    const char *directory;
    bool der;
    bool xml;
    bool skip_validation;
    bool lightweight;
} display_options;

typedef struct {
    SecCSFlags flags;
    SecRequirementRef requirement;
    int verbose;
    bool numeric;
} verify_options;

typedef struct {
    bool sign;
    bool force;
    bool detached;
    int verbose;
} signing_options;

extern const char *const digest_names[];
[[noreturn]] void fatal(const char *format, ...) __attribute__((format(printf, 1, 2)));
NSString *hex_string(NSData *data);
NSData *encode_constraint(NSDictionary *requirements, int category);
OSStatus display(SecStaticCodeRef code, const display_options *options);
OSStatus verify_code(SecStaticCodeRef code, const char *path, const verify_options *options, bool *satisfied,
                     CFErrorRef *errors);
id find_identity(const char *name, const char *keychain);
