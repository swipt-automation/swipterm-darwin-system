#import "codesign.h"

static OSStatus report_nested(SecStaticCodeRef code) {
    return SecStaticCodeSetCallback(code, 0, nullptr,
                                    ^CFTypeRef(SecStaticCodeRef object, CFStringRef stage, CFDictionaryRef details) {
                                        (void)details;
                                        CFURLRef url;
                                        if (object != code && !SecCodeCopyPath(object, 0, &url)) {
                                            fprintf(stderr, "--%s:%s\n", ((__bridge NSString *)stage).UTF8String,
                                                    ((NSURL *)CFBridgingRelease(url)).path.UTF8String);
                                        }
                                        return nullptr;
                                    });
}

OSStatus verify_code(SecStaticCodeRef code, const char *path, const verify_options *options, bool *satisfied,
                     CFErrorRef *errors) {
    SecCSFlags flags = options->flags;
    OSStatus status = options->verbose >= 2 ? report_nested(code) : errSecSuccess;
    if (!status) {
        status = SecStaticCodeCheckValidityWithErrors(code, flags, nullptr, errors);
    }
    if (!status) {
        status = SecStaticCodeSetCallback(code, 0, nullptr, nullptr);
    }
    if (status) {
        return status;
    }
    if (options->verbose) {
        const SecCSFlags incomplete = kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources;
        fprintf(stderr, "%s: valid on disk%s\n", path, flags & incomplete ? " (not all contents verified)" : "");
        SecRequirementRef designated;
        status = SecCodeCopyDesignatedRequirement(code, 0, &designated);
        if (status) {
            fprintf(stderr, "%s\n", status_message(status).UTF8String);
            fatal("%s: cannot retrieve designated requirement", path);
        }
        if (SecStaticCodeCheckValidity(code, incomplete, designated)) {
            fprintf(stderr, "%s: does not satisfy its designated Requirement\n", path);
            *satisfied = false;
        } else {
            fprintf(stderr, "%s: satisfies its Designated Requirement\n", path);
        }
        CFRelease(designated);
    }
    if (options->requirement) {
        status = SecStaticCodeCheckValidity(code, flags, options->requirement);
        if (status) {
            if (options->numeric) {
                printf("%d\n", errSecCSReqFailed);
            }
            fprintf(stderr, "test-requirement: %s\n", status_message(status).UTF8String);
            *satisfied = false;
        } else if (options->verbose) {
            fprintf(stderr, "%s: explicit requirement satisfied\n", path);
        }
    }
    return errSecSuccess;
}
