#import "codesign.h"
#import "timestamp.h"

#import <Security/SecRequirementPriv.h>
#include <fcntl.h>
#include <mach-o/utils.h>
#include <unistd.h>

static OSStatus validate_integrity(SecStaticCodeRef code, SecCSFlags flags, CFErrorRef *errors) {
    __block bool validated = false;
    OSStatus status = SecStaticCodeSetCallback(
        code, 0, nullptr, ^CFTypeRef(SecStaticCodeRef object, CFStringRef stage, CFDictionaryRef details) {
            (void)details;
            if (object == code && CFEqual(stage, CFSTR("validated"))) {
                validated = true;
            }
            return nullptr;
        });
    if (status) {
        return status;
    }
    CFErrorRef failure = nullptr;
    status = SecStaticCodeCheckValidityWithErrors(code, flags, nullptr, &failure);
    SecStaticCodeSetCallback(code, 0, nullptr, nullptr);

    // SecStaticCode.cpp applies the embedded signing policy after StaticCode.cpp reports "validated".
    // Only that final policy decision belongs to the container's code signing trust evaluation.
    if (status && !(status == errSecCSSignatureUntrusted && validated)) {
        *errors = failure;
        return status;
    }
    if (failure) {
        CFRelease(failure);
    }
    return errSecSuccess;
}

static OSStatus check_signature(SecStaticCodeRef code, SecCSFlags flags, SecRequirementRef requested,
                                bool check_designated, OSStatus *test_status, NSDictionary **information) {
    CFDictionaryRef result;
    OSStatus status =
        SecCodeCopySigningInformation(code, kSecCSSigningInformation | kSecCSInternalInformation, &result);
    if (status) {
        return status;
    }
    NSDictionary *info = CFBridgingRelease(result);
    if (information) {
        *information = info;
    }
    NSNumber *signature_flags = info[KEY(kSecCodeInfoFlags)];
    NSData *hash = info[KEY(kSecCodeInfoUnique)];
    NSString *identifier = info[KEY(kSecCodeInfoIdentifier)];
    if (!signature_flags || !identifier || !hash.length) {
        return errSecCSSignatureFailed;
    }
    NSData *cms = info[KEY(kSecCodeInfoCMS)];
    NSArray *certificates = info[KEY(kSecCodeInfoCertificates)] ?: @[];
    NSDate *timestamp = nil;
    if (signature_flags.unsignedIntValue & CS_ADHOC) {
        if (cms.length || certificates.count) {
            return errSecCSSignatureFailed;
        }
    } else {
        if (!cms.length || !certificates.count) {
            return errSecCSSignatureFailed;
        }
        status = signing_timestamp(cms, certificates, &timestamp);
        if (status) {
            return status;
        }
        status =
            verify_trust((__bridge CFArrayRef)certificates, (__bridge CFDateRef)timestamp, flags,
                         signature_flags.unsignedIntValue, (__bridge CFStringRef)info[KEY(kSecCodeInfoTeamIdentifier)]);
        if (status) {
            return status;
        }
    }
    if (!requested && !check_designated) {
        return errSecSuccess;
    }

    NSMutableDictionary *context = [NSMutableDictionary dictionary];
    context[KEY(kSecRequirementKeyIdentifier)] = identifier;
    context[KEY(kSecRequirementKeyInfoPlist)] = info[KEY(kSecCodeInfoPList)];
    context[KEY(kSecRequirementKeyEntitlements)] = info[KEY(kSecCodeInfoEntitlementsDict)];
    context[KEY(kSecRequirementKeyTeamIdentifier)] = info[KEY(kSecCodeInfoTeamIdentifier)];
    context[KEY(kSecRequirementKeySecureTimestamp)] = timestamp;
    context[KEY(kSecCodeInfoUnique)] = hash;
    context[KEY(kSecCodeInfoPlatformIdentifier)] = info[KEY(kSecCodeInfoPlatformIdentifier)];
    if (check_designated) {
        SecRequirementRef designated;
        status = SecCodeCopyDesignatedRequirement(code, 0, &designated);
        if (!status) {
            status = SecRequirementEvaluate(designated, (__bridge CFArrayRef)certificates,
                                            (__bridge CFDictionaryRef)context, 0);
            CFRelease(designated);
        }
    }
    if (!status && requested && !*test_status) {
        *test_status =
            SecRequirementEvaluate(requested, (__bridge CFArrayRef)certificates, (__bridge CFDictionaryRef)context, 0);
    }
    return status;
}

OSStatus check_other_architectures(NSDictionary *info, const char *path, OSStatus (^check)(SecStaticCodeRef)) {
    if (![info[KEY(kSecCodeInfoFormat)] containsString:@"universal"]) {
        return errSecSuccess;
    }
    if (@available(macOS 13, *)) {
        NSURL *executable = info[KEY(kSecCodeInfoMainExecutable)];
        uint64_t primary = [info[KEY(kSecCodeInfoCodeOffset)] unsignedLongLongValue];
        int fd = open(executable.fileSystemRepresentation, O_RDONLY);
        if (fd < 0) {
            return errno;
        }
        __block OSStatus failure = 0;
        int rc = macho_for_each_slice_in_fd(
            fd, ^(const struct mach_header *header, uint64_t offset, size_t size, bool *stop) {
                (void)header;
                (void)size;
                if (offset == primary) {
                    return;
                }
                NSDictionary *attributes = @{KEY(kSecCodeAttributeUniversalFileOffset) : @(offset)};
                SecStaticCodeRef slice = nullptr;
                failure = SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)file_url(path), 0,
                                                                   (__bridge CFDictionaryRef)attributes, &slice);
                if (!failure) {
                    failure = check(slice);
                    CFRelease(slice);
                }
                *stop = failure != 0;
            });
        close(fd);
        return failure ?: rc;
    }
    return errSecCSUnimplemented;
}

OSStatus verify_code(SecStaticCodeRef code, const char *path, SecCSFlags flags, SecRequirementRef requested,
                     int verbose, NSData *detached, CFErrorRef *errors) {
    OSStatus status = validate_integrity(code, flags, errors);
    if (status) {
        return status;
    }
    __block OSStatus test_status = errSecSuccess;
    NSDictionary *info;
    status = check_signature(code, flags, requested, verbose >= 2, &test_status, &info);
    if (status) {
        return status;
    }

    if (flags & kSecCSCheckAllArchitectures) {
        status = check_other_architectures(info, path, ^OSStatus(SecStaticCodeRef slice) {
            OSStatus failure = 0;
            if (detached) {
                failure = SecCodeSetDetachedSignature(slice, (__bridge CFDataRef)detached, 0);
            }
            if (!failure) {
                failure = validate_integrity(slice, flags & ~kSecCSCheckAllArchitectures, errors);
            }
            return failure ?: check_signature(slice, flags, requested, verbose >= 2, &test_status, nullptr);
        });
        if (status) {
            return status;
        }
    }
    if (verbose >= 2) {
        fprintf(stderr, "%s: valid on disk\n%s: satisfies its Designated Requirement\n", path, path);
        if (requested && !test_status) {
            fprintf(stderr, "%s: explicit requirement satisfied\n", path);
        }
    }
    return test_status;
}
