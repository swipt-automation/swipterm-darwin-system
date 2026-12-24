#import "codesign.h"

#import <Security/SecRequirementPriv.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <openssl/evp.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

typedef struct SecCmsMessageStr *SecCmsMessageRef;
typedef struct SecCmsContentInfoStr *SecCmsContentInfoRef;
typedef struct SecCmsSignedDataStr *SecCmsSignedDataRef;
typedef struct SecCmsSignerInfoStr *SecCmsSignerInfoRef;
typedef struct SecCmsEncoderStr *SecCmsEncoderRef;
typedef void (*SecCmsContentCallback)(void *arg, const char *buf, size_t len);

enum {
    CMS_OID_SHA1 = 4,
    CMS_OID_SHA256 = 192,
    CMS_OID_SHA384 = 193,
    CMS_OID_SHA512 = 194,
    CMS_CERT_CHAIN_WITH_ROOT_OR_FAIL = 4,
    CMS_CERT_USAGE_EMAIL_SIGNER = 4,
};

extern SecCmsMessageRef SecCmsMessageCreate(void *poolp);
extern void SecCmsMessageDestroy(SecCmsMessageRef cmsg);
extern SecCmsContentInfoRef SecCmsMessageGetContentInfo(SecCmsMessageRef cmsg);
extern SecCmsSignedDataRef SecCmsSignedDataCreate(SecCmsMessageRef cmsg);
extern OSStatus SecCmsContentInfoSetContentSignedData(SecCmsMessageRef cmsg, SecCmsContentInfoRef cinfo,
                                                      SecCmsSignedDataRef sigd);
extern SecCmsContentInfoRef SecCmsSignedDataGetContentInfo(SecCmsSignedDataRef sigd);
extern OSStatus SecCmsContentInfoSetContentData(SecCmsMessageRef cmsg, SecCmsContentInfoRef cinfo, void *data,
                                                Boolean detached);
extern SecCmsSignerInfoRef SecCmsSignerInfoCreate(SecCmsMessageRef cmsg, SecIdentityRef identity, int digestalgtag);
extern void SecCmsSignerInfoDestroy(SecCmsSignerInfoRef si);
extern OSStatus SecCmsSignerInfoIncludeCerts(SecCmsSignerInfoRef signerinfo, int cm, int usage);
extern OSStatus SecCmsSignerInfoAddSigningTime(SecCmsSignerInfoRef signerinfo, CFAbsoluteTime t);
extern OSStatus SecCmsSignerInfoAddAppleCodesigningHashAgility(SecCmsSignerInfoRef signerinfo, CFDataRef attrValue);
extern OSStatus SecCmsSignerInfoAddAppleCodesigningHashAgilityV2(SecCmsSignerInfoRef signerinfo,
                                                                 CFDictionaryRef attrValues);
extern OSStatus SecCmsSignedDataAddSignerInfo(SecCmsSignedDataRef sigd, SecCmsSignerInfoRef signerinfo);
extern OSStatus SecCmsEncoderCreate(SecCmsMessageRef cmsg, SecCmsContentCallback outputfn, void *outputarg, void *dest,
                                    void *destpool, void *pwfn, void *pwfn_arg, void *decrypt_key_cb,
                                    void *decrypt_key_cb_arg, void *detached_digestalgs, void *detached_digests,
                                    SecCmsEncoderRef *outEncoder);
extern OSStatus SecCmsEncoderUpdate(SecCmsEncoderRef encoder, const void *data, CFIndex len);
extern void SecCmsEncoderDestroy(SecCmsEncoderRef encoder);
extern OSStatus SecCmsEncoderFinish(SecCmsEncoderRef encoder);

@implementation RequirementPlan
@end

static bool valid_superblob(NSData *data, uint32_t magic) {
    if (data.length < sizeof(CS_SuperBlob)) {
        return false;
    }
    const CS_SuperBlob *sb = data.bytes;
    if (ntohl(sb->magic) != magic || ntohl(sb->length) != data.length) {
        return false;
    }
    uint32_t count = ntohl(sb->count);
    if (count > (data.length - sizeof(CS_SuperBlob)) / sizeof(CS_BlobIndex)) {
        return false;
    }
    size_t indexEnd = sizeof(CS_SuperBlob) + (size_t)count * sizeof(CS_BlobIndex);
    for (uint32_t i = 0; i < count; i++) {
        uint32_t offset = ntohl(sb->index[i].offset);
        if (!offset) {
            continue;
        }
        if (offset < indexEnd || offset + sizeof(CS_GenericBlob) > data.length) {
            return false;
        }
        const CS_GenericBlob *entry = (const CS_GenericBlob *)((const uint8_t *)data.bytes + offset);
        uint32_t length = ntohl(entry->length);
        if (length < sizeof(CS_GenericBlob) || offset + length > data.length) {
            return false;
        }
    }
    return true;
}

static OSStatus compile_requirements(id input, NSString *identifier, NSData **out, CFErrorRef *errors) {
    if ([input isKindOfClass:NSData.class]) {
        if (!valid_superblob(input, CSMAGIC_REQUIREMENTS)) {
            return errSecCSReqInvalid;
        }
        *out = input;
        return errSecSuccess;
    }
    if (![input isKindOfClass:NSString.class]) {
        return errSecCSInvalidObjectRef;
    }
    NSString *text = input;
    if (identifier) {
        text = [text stringByReplacingOccurrencesOfString:@"$self.identifier" withString:identifier];
    }
    CFTypeRef result = nullptr;
    OSStatus status = SecRequirementsCreateWithString((__bridge CFStringRef)text, (SecCSFlags)kSecCSParseRequirementSet,
                                                      &result, errors);
    if (status) {
        return status;
    }
    id compiled = CFBridgingRelease(result);
    if (![compiled isKindOfClass:NSData.class] || !valid_superblob(compiled, CSMAGIC_REQUIREMENTS)) {
        return errSecCSReqInvalid;
    }
    *out = compiled;
    return errSecSuccess;
}

OSStatus prepare_requirements(id input, NSString *identifier, RequirementPlan **plan_out, CFErrorRef *errors) {
    RequirementPlan *plan = [RequirementPlan new];
    plan.input = input;
    NSData *compiled = nil;
    bool dynamic = [input isKindOfClass:NSString.class] && [input containsString:@"$self.identifier"];
    OSStatus status = compile_requirements(input, dynamic ? (identifier ?: @"placeholder") : nil, &compiled, errors);
    if (status) {
        return status;
    }
    if (!dynamic) {
        plan.blob = compiled;
        plan.reserve = compiled.length + 512;
    } else {
        plan.reserve = compiled.length + 768;
    }
    *plan_out = plan;
    return errSecSuccess;
}

static bool pread_all(int fd, void *buffer, size_t size, uint64_t offset) {
    uint8_t *cursor = buffer;
    size_t done = 0;
    while (done < size) {
        ssize_t n = pread(fd, cursor + done, size - done, (off_t)(offset + done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

static bool pwrite_all(int fd, const void *buffer, size_t size, uint64_t offset) {
    const uint8_t *cursor = buffer;
    size_t done = 0;
    while (done < size) {
        ssize_t n = pwrite(fd, cursor + done, size - done, (off_t)(offset + done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

typedef struct {
    cpu_type_t cputype;
    cpu_subtype_t cpusubtype;
    uint64_t offset;
    uint64_t size;
    uint32_t sig_offset;
    uint32_t sig_size;
    bool has_sig;
} macho_slice;

static bool parse_macho_slice(int fd, macho_slice *slice) {
    uint32_t raw_magic = 0;
    if (slice->size < sizeof(struct mach_header) || !pread_all(fd, &raw_magic, sizeof(raw_magic), slice->offset)) {
        return false;
    }
    bool is64 = false;
    bool swap = false;
    switch (raw_magic) {
    case MH_MAGIC:
        break;
    case MH_CIGAM:
        swap = true;
        break;
    case MH_MAGIC_64:
        is64 = true;
        break;
    case MH_CIGAM_64:
        is64 = true;
        swap = true;
        break;
    default:
        return false;
    }
    size_t header_size = is64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    if (slice->size < header_size) {
        return false;
    }
    struct mach_header_64 header = {};
    if (!pread_all(fd, &header, header_size, slice->offset)) {
        return false;
    }
    uint32_t ncmds = swap ? OSSwapInt32(header.ncmds) : header.ncmds;
    uint32_t sizeofcmds = swap ? OSSwapInt32(header.sizeofcmds) : header.sizeofcmds;
    slice->cputype = (cpu_type_t)(swap ? OSSwapInt32((uint32_t)header.cputype) : (uint32_t)header.cputype);
    slice->cpusubtype = (cpu_subtype_t)(swap ? OSSwapInt32((uint32_t)header.cpusubtype) : (uint32_t)header.cpusubtype);
    if ((uint64_t)header_size + sizeofcmds > slice->size) {
        return false;
    }
    NSMutableData *cmds = [NSMutableData dataWithLength:sizeofcmds];
    if (!pread_all(fd, cmds.mutableBytes, sizeofcmds, slice->offset + header_size)) {
        return false;
    }
    const uint8_t *cursor = cmds.bytes;
    size_t pos = 0;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (pos + sizeof(struct load_command) > sizeofcmds) {
            return false;
        }
        const struct load_command *lc = (const struct load_command *)(cursor + pos);
        uint32_t cmd = swap ? OSSwapInt32(lc->cmd) : lc->cmd;
        uint32_t cmdsize = swap ? OSSwapInt32(lc->cmdsize) : lc->cmdsize;
        if (cmdsize < sizeof(struct load_command) || pos + cmdsize > sizeofcmds) {
            return false;
        }
        if (cmd == LC_CODE_SIGNATURE && cmdsize >= sizeof(struct linkedit_data_command)) {
            const struct linkedit_data_command *sig = (const struct linkedit_data_command *)lc;
            uint32_t dataoff = swap ? OSSwapInt32(sig->dataoff) : sig->dataoff;
            uint32_t datasize = swap ? OSSwapInt32(sig->datasize) : sig->datasize;
            if ((uint64_t)dataoff + datasize > slice->size) {
                return false;
            }
            slice->sig_offset = dataoff;
            slice->sig_size = datasize;
            slice->has_sig = true;
            break;
        }
        pos += cmdsize;
    }
    return true;
}

static bool enumerate_macho_slices(int fd, NSMutableData *slices_out) {
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(struct mach_header)) {
        return false;
    }
    uint64_t file_size = (uint64_t)st.st_size;
    uint32_t raw_magic = 0;
    if (!pread_all(fd, &raw_magic, sizeof(raw_magic), 0)) {
        return false;
    }
    uint32_t be_magic = OSSwapBigToHostInt32(raw_magic);
    if (be_magic == FAT_MAGIC || be_magic == FAT_MAGIC_64) {
        struct fat_header fh;
        if (!pread_all(fd, &fh, sizeof(fh), 0)) {
            return false;
        }
        uint32_t count = OSSwapBigToHostInt32(fh.nfat_arch);
        size_t entry_size = be_magic == FAT_MAGIC_64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (!count || count > (file_size - sizeof(fh)) / entry_size) {
            return false;
        }
        NSMutableData *table = [NSMutableData dataWithLength:count * entry_size];
        if (!pread_all(fd, table.mutableBytes, table.length, sizeof(fh))) {
            return false;
        }
        for (uint32_t i = 0; i < count; i++) {
            macho_slice slice = {};
            if (be_magic == FAT_MAGIC_64) {
                const struct fat_arch_64 *a = (const struct fat_arch_64 *)table.bytes + i;
                slice.offset = OSSwapBigToHostInt64(a->offset);
                slice.size = OSSwapBigToHostInt64(a->size);
            } else {
                const struct fat_arch *a = (const struct fat_arch *)table.bytes + i;
                slice.offset = OSSwapBigToHostInt32(a->offset);
                slice.size = OSSwapBigToHostInt32(a->size);
            }
            if (slice.offset > file_size || slice.size > file_size - slice.offset || !parse_macho_slice(fd, &slice)) {
                return false;
            }
            [slices_out appendBytes:&slice length:sizeof(slice)];
        }
        return true;
    }
    macho_slice slice = {.offset = 0, .size = file_size};
    if (!parse_macho_slice(fd, &slice)) {
        return false;
    }
    [slices_out appendBytes:&slice length:sizeof(slice)];
    return true;
}

static NSString *slice_key(cpu_type_t cputype, cpu_subtype_t cpusubtype) {
    return [NSString stringWithFormat:@"%d:%d", cputype, cpusubtype];
}

NSDictionary *collect_preserved_requirements(SecStaticCodeRef code, NSDictionary *info, const char *path,
                                             size_t *max_size) {
    *max_size = 0;
    if ([info[KEY(kSecCodeInfoFlags)] unsignedIntValue] & CS_LINKER_SIGNED) {
        return nil;
    }
    NSMutableDictionary *preserved = [NSMutableDictionary dictionary];
    NSData *primary = CFBridgingRelease(SecCodeCopyComponent((SecCodeRef)code, CSSLOT_REQUIREMENTS, nullptr));
    if (primary && valid_superblob(primary, CSMAGIC_REQUIREMENTS)) {
        preserved[@"default"] = primary;
        *max_size = primary.length;
    }
    if ([info[KEY(kSecCodeInfoFormat)] containsString:@"universal"]) {
        NSURL *executable = info[KEY(kSecCodeInfoMainExecutable)];
        int fd = executable ? open(executable.fileSystemRepresentation, O_RDONLY) : -1;
        if (fd >= 0) {
            NSMutableData *slices_data = [NSMutableData data];
            if (enumerate_macho_slices(fd, slices_data)) {
                const macho_slice *slices = slices_data.bytes;
                size_t count = slices_data.length / sizeof(macho_slice);
                NSURL *target_url = file_url(path);
                for (size_t i = 0; i < count; i++) {
                    NSDictionary *attrs = @{KEY(kSecCodeAttributeUniversalFileOffset) : @(slices[i].offset)};
                    SecStaticCodeRef slice_code = nullptr;
                    if (!SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)target_url, 0,
                                                                  (__bridge CFDictionaryRef)attrs, &slice_code)) {
                        NSData *req = CFBridgingRelease(
                            SecCodeCopyComponent((SecCodeRef)slice_code, CSSLOT_REQUIREMENTS, nullptr));
                        if (req && valid_superblob(req, CSMAGIC_REQUIREMENTS)) {
                            preserved[slice_key(slices[i].cputype, slices[i].cpusubtype)] = req;
                            preserved[@(slices[i].cputype)] = req;
                            if (req.length > *max_size) {
                                *max_size = req.length;
                            }
                        }
                        CFRelease(slice_code);
                    }
                }
            }
            close(fd);
        }
    }
    return preserved.count ? preserved : nil;
}

static bool compute_digest(uint8_t hash_type, const void *bytes, size_t length, uint8_t out[EVP_MAX_MD_SIZE],
                           uint8_t *out_size) {
    const EVP_MD *md = nullptr;
    uint8_t truncate = 0;
    switch (hash_type) {
    case CS_HASHTYPE_SHA1:
        md = EVP_sha1();
        break;
    case CS_HASHTYPE_SHA256:
        md = EVP_sha256();
        break;
    case CS_HASHTYPE_SHA256_TRUNCATED:
        md = EVP_sha256();
        truncate = CS_SHA256_TRUNCATED_LEN;
        break;
    case CS_HASHTYPE_SHA384:
        md = EVP_sha384();
        break;
    case kSecCodeSignatureHashSHA512:
        md = EVP_sha512();
        break;
    default:
        return false;
    }
    unsigned int size = 0;
    if (!EVP_Digest(bytes, length, out, &size, md, nullptr)) {
        return false;
    }
    *out_size = truncate ?: (uint8_t)size;
    return true;
}

static int oid_tag_for_hash(uint8_t hash_type) {
    switch (hash_type) {
    case CS_HASHTYPE_SHA1:
        return CMS_OID_SHA1;
    case CS_HASHTYPE_SHA256:
    case CS_HASHTYPE_SHA256_TRUNCATED:
        return CMS_OID_SHA256;
    case CS_HASHTYPE_SHA384:
        return CMS_OID_SHA384;
    case kSecCodeSignatureHashSHA512:
        return CMS_OID_SHA512;
    default:
        return 0;
    }
}

static NSString *cd_identifier(NSData *cd_data) {
    if (cd_data.length < offsetof(CS_CodeDirectory, end_earliest)) {
        return nil;
    }
    const CS_CodeDirectory *cd = cd_data.bytes;
    uint32_t offset = ntohl(cd->identOffset);
    if (offset >= cd_data.length) {
        return nil;
    }
    const char *start = (const char *)cd_data.bytes + offset;
    const char *nul = memchr(start, '\0', cd_data.length - offset);
    if (!nul) {
        return nil;
    }
    return [[NSString alloc] initWithBytes:start length:(NSUInteger)(nul - start) encoding:NSUTF8StringEncoding];
}

static NSData *patch_code_directory(NSData *cd_data, NSData *req_blob) {
    if (cd_data.length < offsetof(CS_CodeDirectory, end_earliest)) {
        return nil;
    }
    const CS_CodeDirectory *src = cd_data.bytes;
    uint32_t old_length = ntohl(src->length);
    if (ntohl(src->magic) != CSMAGIC_CODEDIRECTORY || old_length != cd_data.length) {
        return nil;
    }
    uint32_t version = ntohl(src->version);
    uint32_t hash_offset = ntohl(src->hashOffset);
    uint32_t old_special = ntohl(src->nSpecialSlots);
    uint8_t hash_size = src->hashSize;
    uint8_t hash_type = src->hashType;
    uint8_t digest[EVP_MAX_MD_SIZE];
    uint8_t digest_len = 0;
    if (!compute_digest(hash_type, req_blob.bytes, req_blob.length, digest, &digest_len) || digest_len != hash_size) {
        return nil;
    }
    uint64_t special_bytes = (uint64_t)old_special * hash_size;
    if (hash_offset < special_bytes || hash_offset > old_length) {
        return nil;
    }
    uint32_t new_special = old_special < CSSLOT_REQUIREMENTS ? CSSLOT_REQUIREMENTS : old_special;
    uint32_t delta = (new_special - old_special) * hash_size;
    uint32_t insert_pos = hash_offset - (uint32_t)special_bytes;

    NSMutableData *out = [NSMutableData dataWithLength:old_length + delta];
    uint8_t *dst = out.mutableBytes;
    memcpy(dst, cd_data.bytes, insert_pos);
    memcpy(dst + insert_pos + delta, (const uint8_t *)cd_data.bytes + insert_pos, old_length - insert_pos);

    CS_CodeDirectory *cd = (CS_CodeDirectory *)dst;
    cd->length = htonl(old_length + delta);
    cd->nSpecialSlots = htonl(new_special);
    cd->hashOffset = htonl(hash_offset + delta);
    if (delta) {
#define SHIFT_CD_OFFSET(field)                                                                                         \
    do {                                                                                                               \
        uint32_t value = ntohl(cd->field);                                                                             \
        if (value && value >= insert_pos) {                                                                            \
            cd->field = htonl(value + delta);                                                                          \
        }                                                                                                              \
    } while (0)
        SHIFT_CD_OFFSET(identOffset);
        if (version >= CS_SUPPORTSSCATTER && old_length >= offsetof(CS_CodeDirectory, end_withScatter)) {
            SHIFT_CD_OFFSET(scatterOffset);
        }
        if (version >= CS_SUPPORTSTEAMID && old_length >= offsetof(CS_CodeDirectory, end_withTeam)) {
            SHIFT_CD_OFFSET(teamOffset);
        }
        if (version >= CS_SUPPORTSRUNTIME && old_length >= offsetof(CS_CodeDirectory, end_withPreEncryptOffset)) {
            SHIFT_CD_OFFSET(preEncryptOffset);
        }
        if (version >= CS_SUPPORTSLINKAGE && old_length >= offsetof(CS_CodeDirectory, end_withLinkage)) {
            SHIFT_CD_OFFSET(linkageOffset);
        }
#undef SHIFT_CD_OFFSET
    }
    uint32_t slot_offset = (hash_offset + delta) - CSSLOT_REQUIREMENTS * hash_size;
    memcpy(dst + slot_offset, digest, hash_size);
    return out;
}

static void cms_output(void *arg, const char *buf, size_t len) {
    [(__bridge NSMutableData *)arg appendBytes:buf length:len];
}

static OSStatus cms_status(OSStatus status) {
    return status == -1 ? errSecCSSignatureFailed : status;
}

static OSStatus sign_cms(NSArray<NSData *> *code_directories, NSData *primary_cd, SecIdentityRef identity,
                         id signing_time, NSData **cms_out) {
    NSArray<NSData *> *sorted = [code_directories sortedArrayUsingComparator:^NSComparisonResult(NSData *a, NSData *b) {
        uint8_t ta = ((const CS_CodeDirectory *)a.bytes)->hashType;
        uint8_t tb = ((const CS_CodeDirectory *)b.bytes)->hashType;
        return ta < tb ? NSOrderedAscending : ta > tb ? NSOrderedDescending : NSOrderedSame;
    }];

    NSMutableArray<NSData *> *hash_list = [NSMutableArray arrayWithCapacity:sorted.count];
    NSMutableDictionary<NSNumber *, NSData *> *hash_dict = [NSMutableDictionary dictionaryWithCapacity:sorted.count];
    for (NSData *cd_data in sorted) {
        const CS_CodeDirectory *cd = cd_data.bytes;
        uint8_t digest[EVP_MAX_MD_SIZE];
        uint8_t digest_len = 0;
        int oid_tag = oid_tag_for_hash(cd->hashType);
        if (!oid_tag || !compute_digest(cd->hashType, cd_data.bytes, cd_data.length, digest, &digest_len)) {
            return errSecCSUnsupportedDigestAlgorithm;
        }
        NSData *full = [NSData dataWithBytes:digest length:digest_len];
        NSData *truncated = [NSData dataWithBytes:digest length:MIN(digest_len, (uint8_t)CS_CDHASH_LEN)];
        [hash_list addObject:truncated];
        hash_dict[@(oid_tag)] = full;
    }

    NSData *v1_plist = [NSPropertyListSerialization dataWithPropertyList:@{@"cdhashes" : hash_list}
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:nil];
    if (!v1_plist) {
        return errSecCSInternalError;
    }

    SecCmsMessageRef cmsg = SecCmsMessageCreate(nullptr);
    if (!cmsg) {
        return errSecAllocate;
    }
    OSStatus status = errSecInternalComponent;
    NSMutableData *encoded = nil;
    SecCmsEncoderRef encoder = nullptr;
    SecCmsSignedDataRef sigd = SecCmsSignedDataCreate(cmsg);
    if (!sigd) {
        goto cleanup;
    }
    status = cms_status(SecCmsContentInfoSetContentSignedData(cmsg, SecCmsMessageGetContentInfo(cmsg), sigd));
    if (status) {
        goto cleanup;
    }
    status = cms_status(SecCmsContentInfoSetContentData(cmsg, SecCmsSignedDataGetContentInfo(sigd), nullptr, true));
    if (status) {
        goto cleanup;
    }
    SecCmsSignerInfoRef signer_info = SecCmsSignerInfoCreate(cmsg, identity, CMS_OID_SHA256);
    if (!signer_info) {
        status = errSecCSSignatureFailed;
        goto cleanup;
    }
    status = cms_status(
        SecCmsSignerInfoIncludeCerts(signer_info, CMS_CERT_CHAIN_WITH_ROOT_OR_FAIL, CMS_CERT_USAGE_EMAIL_SIGNER));
    if (!status && signing_time != NSNull.null) {
        CFAbsoluteTime moment = [signing_time isKindOfClass:NSDate.class]
                                    ? [(NSDate *)signing_time timeIntervalSinceReferenceDate]
                                    : CFAbsoluteTimeGetCurrent();
        status = cms_status(SecCmsSignerInfoAddSigningTime(signer_info, moment));
    }
    if (!status) {
        status = cms_status(
            SecCmsSignerInfoAddAppleCodesigningHashAgilityV2(signer_info, (__bridge CFDictionaryRef)hash_dict));
    }
    if (!status) {
        status = cms_status(SecCmsSignerInfoAddAppleCodesigningHashAgility(signer_info, (__bridge CFDataRef)v1_plist));
    }
    if (!status) {
        status = cms_status(SecCmsSignedDataAddSignerInfo(sigd, signer_info));
    } else {
        SecCmsSignerInfoDestroy(signer_info);
    }
    if (status) {
        goto cleanup;
    }

    encoded = [NSMutableData data];
    status = cms_status(SecCmsEncoderCreate(cmsg, cms_output, (__bridge void *)encoded, nullptr, nullptr, nullptr,
                                            nullptr, nullptr, nullptr, nullptr, nullptr, &encoder));
    if (status) {
        goto cleanup;
    }
    status = cms_status(SecCmsEncoderUpdate(encoder, primary_cd.bytes, (CFIndex)primary_cd.length));
    if (status) {
        SecCmsEncoderDestroy(encoder);
        goto cleanup;
    }
    status = cms_status(SecCmsEncoderFinish(encoder));
    if (!status) {
        *cms_out = encoded;
    }

cleanup:
    SecCmsMessageDestroy(cmsg);
    return status;
}

static NSData *wrap_blob(uint32_t magic, NSData *payload) {
    CS_GenericBlob header = {htonl(magic), htonl((uint32_t)(sizeof(header) + payload.length))};
    NSMutableData *result = [NSMutableData dataWithBytes:&header length:sizeof(header)];
    [result appendData:payload];
    return result;
}

static NSData *build_superblob(uint32_t magic, NSDictionary<NSNumber *, NSData *> *entries) {
    NSArray<NSNumber *> *types = [entries.allKeys sortedArrayUsingSelector:@selector(compare:)];
    uint32_t count = (uint32_t)types.count;
    size_t offset = sizeof(CS_SuperBlob) + (size_t)count * sizeof(CS_BlobIndex);
    size_t total = offset;
    for (NSNumber *type in types) {
        total += entries[type].length;
    }
    NSMutableData *result = [NSMutableData dataWithLength:total];
    CS_SuperBlob *sb = result.mutableBytes;
    sb->magic = htonl(magic);
    sb->length = htonl((uint32_t)total);
    sb->count = htonl(count);
    for (uint32_t i = 0; i < count; i++) {
        NSNumber *type = types[i];
        NSData *entry = entries[type];
        sb->index[i].type = htonl(type.unsignedIntValue);
        sb->index[i].offset = htonl((uint32_t)offset);
        memcpy((uint8_t *)result.mutableBytes + offset, entry.bytes, entry.length);
        offset += entry.length;
    }
    return result;
}

static bool is_code_directory_slot(uint32_t slot) {
    return slot == CSSLOT_CODEDIRECTORY ||
           (slot >= CSSLOT_ALTERNATE_CODEDIRECTORIES && slot < CSSLOT_ALTERNATE_CODEDIRECTORY_LIMIT);
}

static OSStatus resolve_req_blob(RequirementPlan *plan, NSData *preserved_req, NSData *primary_cd, NSData **req_out,
                                 CFErrorRef *errors) {
    if (plan.blob) {
        *req_out = plan.blob;
        return errSecSuccess;
    }
    if (plan.input) {
        NSString *identifier = cd_identifier(primary_cd);
        if (!identifier) {
            return errSecCSSignatureInvalid;
        }
        return compile_requirements(plan.input, identifier, req_out, errors);
    }
    *req_out = preserved_req;
    return errSecSuccess;
}

static OSStatus patch_embedded_superblob(NSData *superblob_data, RequirementPlan *plan, NSData *preserved_req,
                                         id identity, id signing_time, NSData **out_blob, CFErrorRef *errors) {
    if (!valid_superblob(superblob_data, CSMAGIC_EMBEDDED_SIGNATURE)) {
        return errSecCSSignatureInvalid;
    }
    const CS_SuperBlob *sb = superblob_data.bytes;
    uint32_t count = ntohl(sb->count);
    NSMutableDictionary<NSNumber *, NSData *> *slots = [NSMutableDictionary dictionaryWithCapacity:count + 1];
    for (uint32_t i = 0; i < count; i++) {
        uint32_t type = ntohl(sb->index[i].type);
        uint32_t offset = ntohl(sb->index[i].offset);
        if (!offset) {
            continue;
        }
        const CS_GenericBlob *entry = (const CS_GenericBlob *)((const uint8_t *)superblob_data.bytes + offset);
        uint32_t length = ntohl(entry->length);
        slots[@(type)] = [superblob_data subdataWithRange:NSMakeRange(offset, length)];
    }
    NSData *primary_cd = slots[@(CSSLOT_CODEDIRECTORY)];
    if (!primary_cd) {
        return errSecCSSignatureInvalid;
    }
    NSData *req_blob = nil;
    OSStatus status = resolve_req_blob(plan, preserved_req, primary_cd, &req_blob, errors);
    if (status) {
        return status;
    }
    if (!req_blob) {
        *out_blob = superblob_data;
        return errSecSuccess;
    }

    NSMutableArray<NSData *> *updated_cds = [NSMutableArray array];
    for (NSNumber *key in [slots.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if (!is_code_directory_slot(key.unsignedIntValue)) {
            continue;
        }
        NSData *patched_cd = patch_code_directory(slots[key], req_blob);
        if (!patched_cd) {
            return errSecCSSignatureInvalid;
        }
        slots[key] = patched_cd;
        [updated_cds addObject:patched_cd];
    }
    slots[@(CSSLOT_REQUIREMENTS)] = req_blob;

    if (identity && identity != NSNull.null) {
        NSData *cms = nil;
        status = sign_cms(updated_cds, slots[@(CSSLOT_CODEDIRECTORY)], (__bridge SecIdentityRef)identity, signing_time,
                          &cms);
        if (status) {
            return status;
        }
        slots[@(CSSLOT_SIGNATURESLOT)] = wrap_blob(CSMAGIC_BLOBWRAPPER, cms);
    }

    *out_blob = build_superblob(CSMAGIC_EMBEDDED_SIGNATURE, slots);
    return errSecSuccess;
}

static OSStatus patch_detached(NSMutableData *detached, RequirementPlan *plan, NSDictionary *preserved, id identity,
                               id signing_time, CFErrorRef *errors) {
    if (detached.length < sizeof(CS_SuperBlob)) {
        return errSecCSSignatureInvalid;
    }
    uint32_t magic = ntohl(((const CS_SuperBlob *)detached.bytes)->magic);
    if (magic == CSMAGIC_EMBEDDED_SIGNATURE) {
        NSData *patched = nil;
        OSStatus status =
            patch_embedded_superblob(detached, plan, preserved[@"default"], identity, signing_time, &patched, errors);
        if (!status) {
            [detached setData:patched];
        }
        return status;
    }
    if (!valid_superblob(detached, CSMAGIC_DETACHED_SIGNATURE)) {
        return errSecCSSignatureInvalid;
    }
    const CS_SuperBlob *sb = detached.bytes;
    uint32_t count = ntohl(sb->count);
    NSMutableDictionary<NSNumber *, NSData *> *entries = [NSMutableDictionary dictionaryWithCapacity:count];
    for (uint32_t i = 0; i < count; i++) {
        uint32_t type = ntohl(sb->index[i].type);
        uint32_t offset = ntohl(sb->index[i].offset);
        if (!offset) {
            continue;
        }
        const CS_GenericBlob *entry = (const CS_GenericBlob *)((const uint8_t *)detached.bytes + offset);
        uint32_t length = ntohl(entry->length);
        NSData *entry_data = [detached subdataWithRange:NSMakeRange(offset, length)];
        if (type == 0) {
            entries[@(type)] = entry_data;
            continue;
        }
        NSData *req = preserved[@((cpu_type_t)type)] ?: preserved[@"default"];
        NSData *patched = nil;
        OSStatus status = patch_embedded_superblob(entry_data, plan, req, identity, signing_time, &patched, errors);
        if (status) {
            return status;
        }
        entries[@(type)] = patched;
    }
    [detached setData:build_superblob(CSMAGIC_DETACHED_SIGNATURE, entries)];
    return errSecSuccess;
}

static NSData *read_xattr(const char *path, const char *name) {
    ssize_t size = getxattr(path, name, nullptr, 0, 0, 0);
    if (size < 0) {
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)size];
    if (size && getxattr(path, name, data.mutableBytes, (size_t)size, 0, 0) != size) {
        return nil;
    }
    return data;
}

static OSStatus write_xattr(const char *path, const char *name, NSData *data) {
    if (setxattr(path, name, data.bytes, data.length, 0, 0) != 0) {
        return errno == ERANGE ? errSecCSCMSTooLarge : errno;
    }
    return errSecSuccess;
}

static OSStatus patch_components(NSData * (^read_component)(NSString *name),
                                 OSStatus (^write_component)(NSString *name, NSData *data), RequirementPlan *plan,
                                 NSData *preserved_req, id identity, id signing_time, CFErrorRef *errors) {
    NSData *primary_cd = read_component(@"CodeDirectory");
    if (!primary_cd) {
        return errSecCSSignatureInvalid;
    }
    NSData *req_blob = nil;
    OSStatus status = resolve_req_blob(plan, preserved_req, primary_cd, &req_blob, errors);
    if (status || !req_blob) {
        return status;
    }

    NSData *patched_primary = patch_code_directory(primary_cd, req_blob);
    if (!patched_primary) {
        return errSecCSSignatureInvalid;
    }
    NSMutableArray<NSData *> *updated_cds = [NSMutableArray arrayWithObject:patched_primary];
    status = write_component(@"CodeDirectory", patched_primary);
    if (status) {
        return status;
    }
    for (unsigned i = 1; i <= CSSLOT_ALTERNATE_CODEDIRECTORY_MAX; i++) {
        NSString *name = [NSString stringWithFormat:@"CodeRequirements-%u", i];
        NSData *alt_cd = read_component(name);
        if (!alt_cd) {
            continue;
        }
        NSData *patched_alt = patch_code_directory(alt_cd, req_blob);
        if (!patched_alt) {
            return errSecCSSignatureInvalid;
        }
        [updated_cds addObject:patched_alt];
        status = write_component(name, patched_alt);
        if (status) {
            return status;
        }
    }
    status = write_component(@"CodeRequirements", req_blob);
    if (status) {
        return status;
    }
    if (identity && identity != NSNull.null) {
        NSData *cms = nil;
        status = sign_cms(updated_cds, patched_primary, (__bridge SecIdentityRef)identity, signing_time, &cms);
        if (status) {
            return status;
        }
        status = write_component(@"CodeSignature", cms);
    }
    return status;
}

static OSStatus patch_macho_file(const char *exec_path, NSData *slices_data, RequirementPlan *plan,
                                 NSDictionary *preserved, id identity, id signing_time, CFErrorRef *errors) {
    struct stat st = {};
    bool restored_mode = false;
    int fd = open(exec_path, O_RDWR);
    if (fd < 0 && errno == EACCES && stat(exec_path, &st) == 0 && chmod(exec_path, st.st_mode | 0200) == 0) {
        restored_mode = true;
        fd = open(exec_path, O_RDWR);
    }
    if (fd < 0) {
        OSStatus err = errno;
        if (restored_mode) {
            chmod(exec_path, st.st_mode);
        }
        return err;
    }

    OSStatus status = errSecSuccess;
    const macho_slice *slices = slices_data.bytes;
    size_t count = slices_data.length / sizeof(macho_slice);
    for (size_t i = 0; i < count; i++) {
        if (!slices[i].has_sig || slices[i].sig_size < sizeof(CS_SuperBlob)) {
            status = errSecCSSignatureInvalid;
            break;
        }
        uint64_t sig_file_offset = slices[i].offset + slices[i].sig_offset;
        uint32_t sig_capacity = slices[i].sig_size;
        NSMutableData *raw = [NSMutableData dataWithLength:sig_capacity];
        if (!pread_all(fd, raw.mutableBytes, sig_capacity, sig_file_offset)) {
            status = errno ?: errSecCSInternalError;
            break;
        }
        const CS_SuperBlob *sb = raw.bytes;
        uint32_t sb_length = ntohl(sb->length);
        if (ntohl(sb->magic) != CSMAGIC_EMBEDDED_SIGNATURE || sb_length < sizeof(CS_SuperBlob) ||
            sb_length > sig_capacity) {
            status = errSecCSSignatureInvalid;
            break;
        }
        NSData *current = [raw subdataWithRange:NSMakeRange(0, sb_length)];
        NSData *req =
            preserved[slice_key(slices[i].cputype, slices[i].cpusubtype)] ?: preserved[@(slices[i].cputype)] ?: preserved[@"default"];
        NSData *patched = nil;
        status = patch_embedded_superblob(current, plan, req, identity, signing_time, &patched, errors);
        if (status) {
            break;
        }
        if (patched.length > sig_capacity) {
            status = errSecCSCMSTooLarge;
            break;
        }
        NSMutableData *padded = [NSMutableData dataWithLength:sig_capacity];
        memcpy(padded.mutableBytes, patched.bytes, patched.length);
        if (!pwrite_all(fd, padded.bytes, sig_capacity, sig_file_offset)) {
            status = errno ?: errSecCSInternalError;
            break;
        }
    }
    if (restored_mode) {
        fchmod(fd, st.st_mode);
    }
    close(fd);
    return status;
}

OSStatus embed_requirements(SecStaticCodeRef code, const char *path, RequirementPlan *plan, NSDictionary *preserved,
                            NSDictionary *parameters, NSMutableData *detached, CFErrorRef *errors) {
    id identity = parameters[KEY(kSecCodeSignerIdentity)];
    id signing_time = parameters[KEY(kSecCodeSignerSigningTime)];
    if (detached.length) {
        return patch_detached(detached, plan, preserved, identity, signing_time, errors);
    }

    CFDictionaryRef result = nullptr;
    OSStatus status = SecCodeCopySigningInformation(code, kSecCSInternalInformation, &result);
    if (status) {
        return status;
    }
    NSDictionary *info = CFBridgingRelease(result);
    NSURL *executable = info[KEY(kSecCodeInfoMainExecutable)];
    const char *exec_path = executable ? executable.fileSystemRepresentation : path;

    if (![parameters[@"no-macho"] boolValue]) {
        int fd = open(exec_path, O_RDONLY);
        if (fd >= 0) {
            NSMutableData *slices_data = [NSMutableData data];
            bool is_macho = enumerate_macho_slices(fd, slices_data);
            close(fd);
            if (is_macho) {
                return patch_macho_file(exec_path, slices_data, plan, preserved, identity, signing_time, errors);
            }
        }
    }

    if (getxattr(exec_path, "com.apple.cs.CodeDirectory", nullptr, 0, 0, 0) > 0) {
        return patch_components(
            ^NSData *(NSString *name) {
                return read_xattr(exec_path, [@"com.apple.cs." stringByAppendingString:name].UTF8String);
            },
            ^OSStatus(NSString *name, NSData *data) {
                return write_xattr(exec_path, [@"com.apple.cs." stringByAppendingString:name].UTF8String, data);
            },
            plan, preserved[@"default"], identity, signing_time, errors);
    }

    NSString *base = @(path);
    for (NSString *subpath in @[ @"Contents/_CodeSignature", @"_CodeSignature" ]) {
        NSString *meta_dir = [base stringByAppendingPathComponent:subpath];
        NSString *cd_file = [meta_dir stringByAppendingPathComponent:@"CodeDirectory"];
        if (access(cd_file.fileSystemRepresentation, R_OK) == 0) {
            return patch_components(
                ^NSData *(NSString *name) {
                    return [NSData dataWithContentsOfFile:[meta_dir stringByAppendingPathComponent:name]];
                },
                ^OSStatus(NSString *name, NSData *data) {
                    NSString *target = [meta_dir stringByAppendingPathComponent:name];
                    return [data writeToFile:target atomically:YES] ? errSecSuccess : (errno ?: errSecIO);
                },
                plan, preserved[@"default"], identity, signing_time, errors);
        }
    }
    return errSecCSInternalError;
}
