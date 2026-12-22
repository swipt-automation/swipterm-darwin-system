#import "codesign.h"
#import "timestamp.h"

const char *const digest_names[] = {nullptr, "sha1", "sha256", "sha256T", "sha384", "sha512", nullptr};

static const char *digest_name(unsigned type) {
    return type && type < kSecCodeSignatureHashSHA512 + 1 ? digest_names[type] : "unknown";
}

NSString *hex_string(NSData *data) {
    static const char digits[] = "0123456789abcdef";
    const uint8_t *bytes = data.bytes;
    NSMutableData *text = [NSMutableData dataWithLength:2 * data.length + 1];
    char *result = text.mutableBytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        result[i * 2] = digits[bytes[i] >> 4];
        result[i * 2 + 1] = digits[bytes[i] & 15];
    }
    return [[NSString alloc] initWithUTF8String:result];
}

static NSData *payload(NSData *blob) {
    if (blob.length <= sizeof(CS_GenericBlob)) {
        return nil;
    }
    return [blob subdataWithRange:NSMakeRange(sizeof(CS_GenericBlob), blob.length - sizeof(CS_GenericBlob))];
}

static void constraints(NSDictionary *info, int verbose) {
    NSArray *keys = @[
        @"LaunchConstraints-self", @"LaunchConstraints-parent", @"LaunchConstraints-responsible", @"LibraryConstraints"
    ];
    const char *names[] = {"Self Launch", "Parent Launch", "Responsible Launch", "Library Load"};
    bool launch = false;
    for (NSUInteger i = 0; i < keys.count; i++) {
        NSData *data = payload(info[keys[i]]);
        if (!data) {
            continue;
        }
        if (i == 3) {
            fputs("Library Load Constraints:\n", stderr);
        } else if (!launch) {
            fputs("Launch Constraints:\n", stderr);
            launch = true;
        }
        fprintf(stderr, "\tHas %s Constraints\n", names[i]);
        if (verbose >= 4) {
            print_constraint(data, 1);
        }
    }
}

static void directory_details(NSDictionary *info, int verbose) {
    NSData *directory = info[KEY(kSecCodeInfoCodeDirectory)];
    const CS_CodeDirectory *cd = directory.bytes;
    if (directory.length < offsetof(CS_CodeDirectory, end_earliest)) {
        return;
    }
    uint32_t flags = ntohl(cd->flags);
    NSMutableArray *names = [NSMutableArray array];
    for (const SecCodeDirectoryFlagTable *item = kSecCodeDirectoryFlagTable; item->name; item++) {
        if (flags & item->value) {
            [names addObject:@(item->name)];
            flags &= ~item->value;
        }
    }
    if (flags) {
        [names addObject:@"???"];
    }
    NSString *description = names.count ? [names componentsJoinedByString:@","] : @"none";
    fprintf(stderr, "CodeDirectory v=%x size=%zu flags=0x%x(%s) hashes=%u+%u location=%s\n", ntohl(cd->version),
            directory.length, ntohl(cd->flags), description.UTF8String, ntohl(cd->nCodeSlots), ntohl(cd->nSpecialSlots),
            [info[KEY(kSecCodeInfoSource)] UTF8String]);
    if (cd->platform) {
        fprintf(stderr, "Platform identifier=%d\n", cd->platform);
    }
    NSDictionary *disk = info[KEY(kSecCodeInfoDiskRepInfo)];
    if (verbose >= 4 && disk[KEY(kSecCodeInfoDiskRepVersionPlatform)]) {
        fprintf(stderr, "VersionPlatform=%u\nVersionMin=%u\nVersionSDK=%u\n",
                [disk[KEY(kSecCodeInfoDiskRepVersionPlatform)] unsignedIntValue],
                [disk[KEY(kSecCodeInfoDiskRepVersionMin)] unsignedIntValue],
                [disk[KEY(kSecCodeInfoDiskRepVersionSDK)] unsignedIntValue]);
    }
    if (verbose < 3) {
        return;
    }
    fprintf(stderr, "Hash type=%s size=%d\n", digest_name(cd->hashType), cd->hashSize);
    NSDictionary *hashes = info[KEY(kSecCodeInfoCdHashesFull)];
    NSMutableArray *choices = [NSMutableArray array];
    for (NSNumber *type in [hashes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        const char *name = digest_name(type.unsignedIntValue);
        [choices addObject:@(name)];
        NSString *hash = hex_string(hashes[type]);
        fprintf(stderr, "CandidateCDHash %s=%.40s\nCandidateCDHashFull %s=%s\n", name, hash.UTF8String, name,
                hash.UTF8String);
    }
    fprintf(stderr, "Hash choices=%s\n", [choices componentsJoinedByString:@","].UTF8String);
    if (info[KEY(kSecCodeInfoCMSDigest)]) {
        fprintf(stderr, "CMSDigest=%s\nCMSDigestType=%d\n", hex_string(info[KEY(kSecCodeInfoCMSDigest)]).UTF8String,
                [info[KEY(kSecCodeInfoCMSDigestHashType)] intValue]);
    }
    if (verbose >= 4) {
        if (ntohl(cd->version) >= CS_SUPPORTSEXECSEG &&
            directory.length >= offsetof(CS_CodeDirectory, end_withExecSeg)) {
            fprintf(stderr,
                    "Executable Segment base=%llu\nExecutable Segment limit=%llu\nExecutable Segment flags=0x%llx\n",
                    ntohll(cd->execSegBase), ntohll(cd->execSegLimit), ntohll(cd->execSegFlags));
        }
        if (cd->pageSize && cd->pageSize < 32) {
            fprintf(stderr, "Page size=%u\n", 1u << cd->pageSize);
        } else {
            fputs("Page size=none\n", stderr);
        }
    }
    if (verbose >= 5 && cd->hashSize) {
        int64_t end = verbose == 5 ? -1 : (int64_t)ntohl(cd->nCodeSlots);
        for (int64_t i = -(int64_t)ntohl(cd->nSpecialSlots); i < end; i++) {
            int64_t offset = ntohl(cd->hashOffset) + i * cd->hashSize;
            if (offset < 0 || (size_t)offset + cd->hashSize > directory.length) {
                break;
            }
            fprintf(stderr, "%6lld=%s\n", i,
                    hex_string([directory subdataWithRange:NSMakeRange(offset, cd->hashSize)]).UTF8String);
        }
    }
    constraints(info, verbose);
    fprintf(stderr, "CDHash=%s\n", hex_string(info[KEY(kSecCodeInfoUnique)]).UTF8String);
}

static void details(SecStaticCodeRef code, NSDictionary *info, const display_options *options) {
    fprintf(stderr, "Identifier=%s\nFormat=%s\n", [info[KEY(kSecCodeInfoIdentifier)] UTF8String],
            [info[KEY(kSecCodeInfoFormat)] UTF8String]);
    directory_details(info, options->verbose);
    NSData *cms = info[KEY(kSecCodeInfoCMS)];
    if (cms.length) {
        fprintf(stderr, "Signature size=%zu\n", cms.length);
        if (options->verbose >= 2) {
            NSArray *certificates = info[KEY(kSecCodeInfoCertificates)];
            if (!certificates) {
                fputs("Authority=(unavailable)\n", stderr);
            }
            for (id certificate in certificates) {
                CFStringRef name = nullptr;
                SecCertificateCopyCommonName((__bridge SecCertificateRef)certificate, &name);
                fprintf(stderr, "Authority=%s\n", [CFBridgingRelease(name) UTF8String] ?: "");
            }
        }
        NSDate *timestamp = info[KEY(kSecCodeInfoTimestamp)];
        NSDate *date = timestamp ?: info[KEY(kSecCodeInfoTime)];
        if (date) {
            NSString *text = [NSDateFormatter localizedStringFromDate:date
                                                            dateStyle:NSDateFormatterMediumStyle
                                                            timeStyle:NSDateFormatterMediumStyle];
            fprintf(stderr, "%s=%s\n", timestamp ? "Timestamp" : "Signed Time", text.UTF8String);
        }
    } else {
        fputs("Signature=adhoc\n", stderr);
    }
    NSDictionary *plist = info[KEY(kSecCodeInfoPList)];
    if (plist) {
        fprintf(stderr, "Info.plist entries=%zu\n", plist.count);
    } else {
        fputs("Info.plist=not bound\n", stderr);
    }
    fprintf(stderr, "TeamIdentifier=%s\n", [info[KEY(kSecCodeInfoTeamIdentifier)] UTF8String] ?: "not set");
    uint32_t version = [info[KEY(kSecCodeInfoRuntimeVersion)] unsignedIntValue];
    if (version) {
        fprintf(stderr, "Runtime Version=%u.%u.%u\n", version >> 16, (version >> 8) & 255, version & 255);
    }
    NSDictionary *resources = info[KEY(kSecCodeInfoResourceDirectory)];
    if (resources) {
        bool v2 = resources[@"files2"] != nil;
        fprintf(stderr, "Sealed Resources version=%d rules=%zu files=%zu\n", v2 ? 2 : 1,
                [resources[v2 ? @"rules2" : @"rules"] count], [resources[v2 ? @"files2" : @"files"] count]);
    } else {
        fputs("Sealed Resources=none\n", stderr);
    }
    if (!options->requirements) {
        NSData *data = info[KEY(kSecCodeInfoRequirementData)]
                           ?: CFBridgingRelease(SecCodeCopyComponent((SecCodeRef)code, CSSLOT_REQUIREMENTS, nullptr));
        if (data.length >= sizeof(CS_SuperBlob)) {
            const CS_SuperBlob *requirements = data.bytes;
            fprintf(stderr, "Internal requirements count=%u size=%zu\n", ntohl(requirements->count), data.length);
        } else {
            fputs("Internal requirements=none\n", stderr);
        }
    }
    if (options->lightweight && info[@"default-designated-lwcr"]) {
        fputs("Default Designated Lightweight Code Requirement:\n", stderr);
    }
    if (options->verbose >= 2 && info[@"total-signatures"]) {
        fprintf(stderr, "Total signatures=%d\nChosen signature=%d\n", [info[@"total-signatures"] intValue],
                [info[@"chosen-signature"] intValue]);
    }
}

static OSStatus write_requirements(SecStaticCodeRef code, const char *path) {
    const char *names[] = {nullptr, "host", "guest", "designated", "library", "plugin"};
    NSMutableString *text = [NSMutableString string];
    bool designated = false;
    for (SecRequirementType type = kSecHostRequirementType; type <= kSecInvalidRequirementType; type++) {
        bool implicit = type == kSecInvalidRequirementType;
        if (implicit && designated) {
            break;
        }
        SecRequirementRef requirement = nullptr;
        OSStatus status = implicit ? SecCodeCopyDesignatedRequirement(code, 0, &requirement)
                                   : SecCodeCopyInternalRequirement(code, type, 0, &requirement);
        if (status) {
            return status;
        }
        if (!requirement) {
            continue;
        }
        CFStringRef string;
        status = SecRequirementCopyString(requirement, 0, &string);
        CFRelease(requirement);
        if (status) {
            return status;
        }
        [text appendFormat:@"%s => %@\n", implicit ? "# designated" : names[type], CFBridgingRelease(string)];
        designated |= type == kSecDesignatedRequirementType;
    }
    write_data(path, [text dataUsingEncoding:NSUTF8StringEncoding]);
    return 0;
}

static void write_entitlements(NSDictionary *info, const display_options *options) {
    const char *path = options->entitlements;
    bool legacy = path[0] == ':';
    if (legacy) {
        path++;
        fputs("warning: Specifying ':' in the path is deprecated and will not work in a future release\n", stderr);
    }
    NSData *data = payload(info[KEY(kSecCodeInfoEntitlementsDER)]);
    if (!data && info[KEY(kSecCodeInfoEntitlementsDict)]) {
        data = serialize_der(info[KEY(kSecCodeInfoEntitlementsDict)]);
    }
    if (!data) {
        return;
    }
    if (options->der) {
        write_data(path, data);
    } else if (options->xml || legacy) {
        NSMutableData *xml = [query_der(data, false, nullptr, nullptr, true) mutableCopy];
        [xml appendBytes:"\n" length:1];
        write_data(path, xml);
    } else {
        FILE *output = !strcmp(path, "-") ? stdout : fopen(path, "w");
        if (!output) {
            err(1, "%s", path);
        }
        query_der(data, false, nullptr, output, false);
        if ((output == stdout ? fflush(output) : fclose(output))) {
            err(1, "%s", path);
        }
    }
}

OSStatus display(SecStaticCodeRef code, const display_options *options) {
    SecCSFlags flags = kSecCSInternalInformation | kSecCSSigningInformation | kSecCSRequirementInformation;
    if (options->verbose >= 3) {
        flags |= kSecCSCalculateCMSDigest;
    }
    if (options->skip_validation) {
        flags |= kSecCSSkipCodeDirectoryValidation;
    }
    CFDictionaryRef result;
    OSStatus status = SecCodeCopySigningInformation(code, flags, &result);
    if (status) {
        return status;
    }
    NSDictionary *info = CFBridgingRelease(result);
    if (!info[KEY(kSecCodeInfoIdentifier)]) {
        return errSecCSUnsigned;
    }
    NSURL *executable = info[KEY(kSecCodeInfoMainExecutable)];
    fprintf(stderr, "Executable=%s\n", executable.path.fileSystemRepresentation);
    if ((options->verbose || options->certificates) && info[KEY(kSecCodeInfoCertificates)] &&
        !info[KEY(kSecCodeInfoTimestamp)]) {
        NSDate *timestamp;
        status = signing_timestamp(info[KEY(kSecCodeInfoCMS)], info[KEY(kSecCodeInfoCertificates)], &timestamp);
        if (status || timestamp) {
            NSMutableDictionary *checked = [info mutableCopy];
            if (status) {
                // macOS withholds signer metadata if timestamp verification fails, even for display-only requests.
                checked[KEY(kSecCodeInfoCertificates)] = nil;
                checked[KEY(kSecCodeInfoTime)] = nil;
            } else {
                checked[KEY(kSecCodeInfoTimestamp)] = timestamp;
            }
            info = checked;
        }
    }
    if (options->verbose) {
        details(code, info, options);
    }
    if (options->requirements) {
        status = write_requirements(code, options->requirements);
        if (status) {
            return status;
        }
    }
    if (options->lightweight && info[@"default-designated-lwcr"]) {
        print_constraint(encode_constraint(info[@"default-designated-lwcr"], 0), 0);
    }
    if (options->entitlements) {
        write_entitlements(info, options);
    }
    if (options->cms && info[KEY(kSecCodeInfoCMS)]) {
        write_data(options->cms, info[KEY(kSecCodeInfoCMS)]);
    }
    if (options->directory && info[KEY(kSecCodeInfoCodeDirectory)]) {
        write_data(options->directory, info[KEY(kSecCodeInfoCodeDirectory)]);
    }
    if (options->certificates) {
        unsigned index = 0;
        for (id certificate in info[KEY(kSecCodeInfoCertificates)]) {
            NSString *path = [NSString stringWithFormat:@"%s%u", options->certificates, index++];
            write_data(path.fileSystemRepresentation,
                       CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)certificate)));
        }
    }
    return 0;
}
