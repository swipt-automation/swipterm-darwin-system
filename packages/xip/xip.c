#include <archive.h>
#include <archive_entry.h>
#include <err.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <Security/Security.h>
#include <xar.h>
#include "payload.h"

extern CFArrayRef SecTrustGetAppleAnchors(void);
extern SecPolicyRef SecPolicyCreateAppleSWUpdateSigning(void);

static bool verifySignature(xar_t archive) {
    xar_signature_t sig = xar_signature_first(archive);
    if (!sig || !xar_signature_type(sig) || strcmp(xar_signature_type(sig), "RSA") != 0) {
        return false;
    }
    CFMutableArrayRef certificates = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    for (int i = 0; i < xar_signature_get_x509certificate_count(sig); ++i) {
        const uint8_t *bytes;
        uint32_t length;
        if (xar_signature_get_x509certificate_data(sig, i, &bytes, &length) != 0) {
            return false;
        }
        CFDataRef data = CFDataCreate(NULL, bytes, length);
        SecCertificateRef cert = SecCertificateCreateWithData(NULL, data);
        CFRelease(data);
        if (!cert) {
            return false;
        }
        CFArrayAppendValue(certificates, cert);
        CFRelease(cert);
    }
    SecPolicyRef policy = SecPolicyCreateAppleSWUpdateSigning();
    SecTrustRef trust = NULL;
    if (!policy || SecTrustCreateWithCertificates(certificates, policy, &trust) ||
        SecTrustSetAnchorCertificates(trust, SecTrustGetAppleAnchors()) || !SecTrustEvaluateWithError(trust, NULL)) {
        return false;
    }
    SecKeyRef key = SecTrustCopyKey(trust);
    CFRelease(certificates);
    CFRelease(policy);
    CFRelease(trust);
    size_t digestSize;
    void *digest = xar_get_toc_checksum(archive, &digestSize);
    uint8_t *signature = NULL;
    uint32_t signatureSize = 0;
    if (!key || !digest || xar_signature_copy_signed_data(sig, NULL, NULL, &signature, &signatureSize, NULL)) {
        return false;
    }
    SecKeyAlgorithm alg;
    switch (xar_get_toc_checksum_type(archive)) {
    case XAR_CKSUM_SHA1:
        alg = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA1;
        break;
    case XAR_CKSUM_SHA256:
        alg = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256;
        break;
    case XAR_CKSUM_SHA512:
        alg = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA512;
        break;
    default:
        return false;
    }
    CFDataRef hash = CFDataCreateWithBytesNoCopy(NULL, digest, digestSize, kCFAllocatorMalloc);
    CFDataRef signedHash = CFDataCreateWithBytesNoCopy(NULL, signature, signatureSize, kCFAllocatorMalloc);
    bool verified = SecKeyVerifySignature(key, alg, hash, signedHash, NULL);
    CFRelease(hash);
    CFRelease(signedHash);
    CFRelease(key);
    return verified;
}

static la_ssize_t readPayload(struct archive *reader, void *payload, const void **bytes) {
    ssize_t size = payload_next(payload, bytes);
    if (size < 0) {
        archive_set_error(reader, EINVAL, "Damaged archive payload");
    }
    return size;
}

static void expand(xar_t archive, xar_file_t content) {
    const char *checksum, *size;
    if (xar_prop_get(content, "data/archived-checksum", &checksum) || !checksum ||
        xar_prop_get(content, "data/size", &size) || !size) {
        errx(1, "Archive payload has no checksum");
    }
    __block xar_stream stream;
    if (xar_extract_tostream_init(archive, content, &stream) != XAR_STREAM_OK) {
        errx(1, "Cannot open archive payload");
    }
    payload *payload = payload_open(strtoull(size, NULL, 10), ^(void *bytes, size_t count) {
        stream.next_out = bytes;
        stream.avail_out = (unsigned int)count;
        while (stream.avail_out) {
            if (xar_extract_tostream(&stream) != XAR_STREAM_OK) {
                return false;
            }
        }
        return true;
    });
    if (!payload) {
        errx(1, "Damaged archive payload");
    }
    struct archive *reader = archive_read_new();
    archive_read_support_filter_gzip(reader);
    archive_read_support_format_cpio(reader);
    if (archive_read_open(reader, payload, NULL, readPayload, NULL) != ARCHIVE_OK) {
        errx(1, "%s", archive_error_string(reader));
    }
    int flags = ARCHIVE_EXTRACT_TIME | ARCHIVE_EXTRACT_SECURE_SYMLINKS | ARCHIVE_EXTRACT_SECURE_NODOTDOT |
                ARCHIVE_EXTRACT_SECURE_NOABSOLUTEPATHS;
    struct archive_entry *entry;
    int status;
    while ((status = archive_read_next_header(reader, &entry)) == ARCHIVE_OK) {
        // XIP repeats the data for each hard link, including links to read-only files.
        if (archive_entry_hardlink(entry)) {
            archive_entry_set_size(entry, 0);
        }
        if (archive_read_extract(reader, entry, flags) != ARCHIVE_OK) {
            errx(1, "%s: %s", archive_entry_pathname(entry), archive_error_string(reader));
        }
    }
    if (status != ARCHIVE_EOF) {
        errx(1, "%s", archive_error_string(reader));
    }
    if (archive_read_free(reader) != ARCHIVE_OK) {
        errx(1, "Archive extraction failed");
    }
    // The checksum covers what follows the last file as well.
    const void *rest;
    while (payload_next(payload, &rest) > 0) {}
    payload_close(payload);
    if (xar_extract_tostream_end(&stream) != XAR_STREAM_OK) {
        errx(1, "File verification failed");
    }
}

static void checkSpace(xar_t archive, xar_file_t metadata) {
    char *bytes;
    size_t length;
    if (xar_verify(archive, metadata) || xar_extract_tobuffersz(archive, metadata, &bytes, &length)) {
        errx(1, "Cannot read archive metadata");
    }
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, (UInt8 *)bytes, (CFIndex)length, kCFAllocatorMalloc);
    CFPropertyListRef plist = CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL);
    CFRelease(data);
    CFNumberRef size = plist && CFGetTypeID(plist) == CFDictionaryGetTypeID()
                           ? CFDictionaryGetValue(plist, CFSTR("UncompressedSize"))
                           : NULL;
    int64_t required;
    struct statfs volume;
    if (size && CFNumberGetValue(size, kCFNumberSInt64Type, &required) && statfs(".", &volume) == 0 &&
        (uint64_t)required > volume.f_bavail * volume.f_bsize) {
        errx(1, "Not enough free space: %lld bytes needed", required);
    }
    if (plist) {
        CFRelease(plist);
    }
}

static xar_file_t findFile(xar_t archive, const char *name) {
    xar_iter_t iter = xar_iter_new();
    xar_file_t file;
    for (file = xar_file_first(archive, iter); file; file = xar_file_next(iter)) {
        char *path = xar_get_path(file);
        bool found = path && !strcmp(path, name);
        free(path);
        if (found) {
            break;
        }
    }
    xar_iter_free(iter);
    return file;
}

int main(int argc, char **argv) {
    if (argc != 3 || strcmp(argv[1], "--expand")) {
        errx(1, "Usage: xip --expand <input-file>");
    }
    xar_t archive = xar_open(argv[2], READ);
    if (!archive) {
        errx(1, "Cannot open %s", argv[2]);
    }
    if (!verifySignature(archive)) {
        errx(1, "Archive signature is not trusted");
    }
    xar_file_t metadata = findFile(archive, "Metadata");
    if (metadata) {
        checkSpace(archive, metadata);
    }
    xar_file_t content = findFile(archive, "Content");
    if (!content) {
        errx(1, "Missing archive payload");
    }
    expand(archive, content);
    xar_close(archive);
    return 0;
}
