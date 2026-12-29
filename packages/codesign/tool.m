#import "tool.h"

#define CORE_ENTITLEMENTS_I_KNOW_WHAT_IM_DOING
#include <CoreEntitlements/CoreEntitlementsPriv.h>
#include <ctype.h>

extern const CERuntime_t CECRuntime;
extern CEError_t CESerializeCFDictionary(CERuntime_t runtime, CFDictionaryRef dictionary, CFDataRef *data);
extern bool CEContextIsAccelerated(CEQueryContext_t context) __attribute__((weak_import));
extern __typeof__(CEValidateWithOptions) CEValidateWithOptions __attribute__((weak_import));

NSURL *file_url(const char *path) {
    return CFBridgingRelease(
        CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8 *)path, strlen(path), false));
}

NSData *read_data(const char *path) {
    FILE *file = strcmp(path, "-") == 0 ? stdin : fopen(path, "rb");
    if (!file) {
        err(1, "%s", path);
    }
    NSMutableData *data = [NSMutableData data];
    uint8_t bytes[16384];
    size_t size;
    while ((size = fread(bytes, 1, sizeof(bytes), file))) {
        [data appendBytes:bytes length:size];
    }
    if (ferror(file) || (file != stdin && fclose(file) != 0)) {
        err(1, "%s", path);
    }
    return data;
}

void write_data(const char *path, NSData *data) {
    FILE *file = strcmp(path, "-") == 0 ? stdout : fopen(path, "wb");
    if (!file || fwrite(data.bytes, 1, data.length, file) != data.length ||
        (file == stdout ? fflush(file) : fclose(file)) != 0) {
        err(1, "%s", path);
    }
}

NSString *status_message(OSStatus status) {
    if (status > 0) {
        return @(strerror(status > errSecErrnoBase ? status - errSecErrnoBase : status));
    }
    return CFBridgingRelease(SecCopyErrorMessageString(status, nullptr))
               ?: [NSString stringWithFormat:@"OSStatus %d", status];
}

static void check(CEError_t error) {
    if (!CE_OK(error)) {
        errx(EX_DATAERR, "%s", CEGetErrorString(error));
    }
}

NSData *serialize_der(NSDictionary *dictionary) {
    CFDataRef data;
    check(CESerializeCFDictionary(CECRuntime, (__bridge CFDictionaryRef)dictionary, &data));
    return CFBridgingRelease(data);
}

static CEQueryOperation_t operation(const char *arg) {
    if (isdigit((unsigned char)*arg)) {
        char *end;
        long index = strtol(arg, &end, 10);
        if (*end == 0) {
            return CESelectIndex(index);
        }
    }
    if (*arg == '?') {
        return CEMatchBool(true);
    }
    if (*arg == '=') {
        return CEMatchDynamicString((const uint8_t *)arg + 1, strlen(arg + 1));
    }
    return CESelectDictValueDynamic((const uint8_t *)arg, strlen(arg));
}

static void indent(FILE *file, int depth) {
    for (int i = 0; i < depth; i++) {
        fputc('\t', file);
    }
}

static void print_value(FILE *file, der_vm_context_t context, int depth) {
    CEType_t type = der_vm_CEType_from_context(context, nullptr);
    indent(file, depth);
    switch (type) {
    case kCETypeDictionary:
    case kCETypeSequence:
        fputs(type == kCETypeDictionary ? "[Dict]\n" : "[Array]\n", file);
        for (size_t i = 0;; i++) {
            der_vm_context_t item = der_vm_execute(context, CESelectIndex(i));
            if (!der_vm_context_is_valid(item)) {
                break;
            }
            if (type == kCETypeDictionary) {
                CEBuffer key = der_vm_string_from_context(der_vm_execute(item, CESelectKey()));
                indent(file, depth + 1);
                fprintf(file, "[Key] %.*s\n", (int)key.length, key.data);
                indent(file, depth + 1);
                fputs("[Value]\n", file);
                print_value(file, der_vm_execute(item, CESelectValue()), depth + 2);
            } else {
                print_value(file, item, depth + 1);
            }
        }
        break;
    case kCETypeString: {
        CEBuffer string = der_vm_string_from_context(context);
        fprintf(file, "[String] %.*s\n", (int)string.length, string.data);
        break;
    }
    case kCETypeBool:
        fprintf(file, "[Bool] %s\n", der_vm_bool_from_context(context) ? "true" : "false");
        break;
    case kCETypeInteger:
        fprintf(file, "[Int] %lld\n", der_vm_integer_from_context(context));
        break;
    case kCETypeData: {
        CEBuffer data = der_vm_buffer_from_context(context);
        fputs("[Data] ", file);
        for (size_t i = 0; i < data.length; i++) {
            fprintf(file, "%02x", data.data[i]);
        }
        fputc('\n', file);
        break;
    }
    default:
        errx(EX_DATAERR, "unknown DER type");
    }
}

void print_constraint(NSData *data, int depth) {
    const uint8_t *bytes = data.bytes;
    struct CEQueryContext context = {};
    CEValidationResult result;
    CEValidationOptions options = {.allow_data_elements = true};
    if (CEValidateWithOptions) {
        check(CEValidateWithOptions(CECRuntime, &options, &result, bytes, bytes + data.length));
    } else {
        check(CEValidate(CECRuntime, &result, bytes, bytes + data.length));
    }
    check(CEAcquireUnmanagedContext(CECRuntime, result, &context));
    print_value(stdout, context.der_context, depth);
}

NSData *query_der(NSData *data, bool raw, char **statements, FILE *pretty, bool xml) {
    const uint8_t *bytes = data.bytes;
    struct CEQueryContext context = {};
    if (raw) {
        context.der_context = der_vm_context_create(CECRuntime, CCDER_CONTEXT_SPECIFIC | CCDER_CONSTRUCTED_SEQUENCE,
                                                    false, bytes, bytes + data.length);
    } else {
        CEValidationResult result;
        check(CEValidate(CECRuntime, &result, bytes, bytes + data.length));
        check(CEAcquireUnmanagedContext(CECRuntime, result, &context));
    }
    for (; statements && *statements; statements++) {
        context.der_context = der_vm_execute(context.der_context, operation(*statements));
        if (!der_vm_context_is_valid(context.der_context)) {
            errx(EX_DATAERR, "query failed at %s", *statements);
        }
    }
    if (pretty && der_vm_CEType_from_context(context.der_context, nullptr) != kCETypeUnknown) {
        print_value(pretty, context.der_context, 0);
    }
    if (xml) {
        size_t count;
        check(CESizeDeserialization(&context, &count));
        NSMutableData *storage = [NSMutableData dataWithLength:count * sizeof(CESerializedElement_t)];
        CESerializedElement_t *elements = storage.mutableBytes;
        check(CEDeserialize(&context, elements, count));
        size_t size;
        check(CESizeXMLSerialization(elements, count, &size));
        NSMutableData *output = [NSMutableData dataWithLength:size];
        uint8_t *start = output.mutableBytes;
        check(CESerializeXML(CECRuntime, elements, count, start, start + size));
        if (size && !start[size - 1]) {
            output.length--;
        }
        return output;
    }
    // CoreEntitlements added the lookup index before the DER cursor in iOS 17.
    size_t offset = offsetof(der_vm_context_t, ccstate);
    if (!CEContextIsAccelerated) {
        offset -= sizeof(struct CEAccelerationContext);
    }
    ccder_read_blob cursor;
    memcpy(&cursor, (const uint8_t *)&context.der_context + offset, sizeof(cursor));
    if (cursor.der < bytes || cursor.der_end < cursor.der || cursor.der_end > bytes + data.length) {
        errx(EX_DATAERR, "invalid DER range");
    }
    return [data subdataWithRange:NSMakeRange(cursor.der - bytes, cursor.der_end - cursor.der)];
}
