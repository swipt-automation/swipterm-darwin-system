#import "tool.h"

#include <System/sys/codesign.h>
#include <getopt.h>

static const char usage[] = "usage: derq query [-prx] [-i input] [-o output] [-f der|xml] [statement ...]\n"
                            "       derq macho [-x] -i input [-o output]\n"
                            "       derq csops [-x] -p pid [-o output]\n"
                            "  -p, --pretty  print the query result to stderr\n"
                            "  -r, --raw     start at the outer DER object\n"
                            "  -x, --xml     output XML instead of DER\n"
                            "Statements select a key or zero-based index, or match ? (true) or =text.\n";

static NSData *macho_entitlements(const char *path, bool xml) {
    SecStaticCodeRef code;
    NSURL *url = file_url(path);
    if (!url) {
        err(EX_NOINPUT, "%s", path);
    }
    OSStatus status = SecStaticCodeCreateWithPath((__bridge CFURLRef)url, 0, &code);
    if (status) {
        errx(EX_NOINPUT, "%s: %s", path, status_message(status).UTF8String);
    }
    NSData *blob = CFBridgingRelease(
        SecCodeCopyComponent((SecCodeRef)code, xml ? CSSLOT_ENTITLEMENTS : CSSLOT_DER_ENTITLEMENTS, nullptr));
    CFRelease(code);
    if (!blob) {
        errx(EX_DATAERR, "%s: no entitlements", path);
    }
    return blob;
}

static NSData *process_entitlements(pid_t pid, bool xml) {
    unsigned op = xml ? CS_OPS_ENTITLEMENTS_BLOB : CS_OPS_DER_ENTITLEMENTS_BLOB;
    CS_GenericBlob header = {};
    if (csops(pid, op, &header, sizeof(header)) < 0 && errno != ERANGE) {
        err(EX_NOINPUT, "csops");
    }
    size_t size = ntohl(header.length);
    if (!size) {
        errx(EX_DATAERR, "%d: no entitlements", pid);
    }
    NSMutableData *blob = [NSMutableData dataWithLength:size];
    if (csops(pid, op, blob.mutableBytes, size) < 0) {
        err(EX_NOINPUT, "csops");
    }
    return blob;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            fputs(usage, stderr);
            return EX_USAGE;
        }
        const char *command = argv[1];
        if (!strcmp(command, "help") || !strcmp(command, "--help")) {
            fputs(usage, stdout);
            return 0;
        }
        bool query = !strcmp(command, "query");
        bool macho = !strcmp(command, "macho");
        bool process = !strcmp(command, "csops");
        if (!query && !macho && !process) {
            fputs(usage, stderr);
            return EX_USAGE;
        }
        argc--;
        argv++;
        const struct option options[] = {
            {"input", required_argument, nullptr, 'i'},
            {"output", required_argument, nullptr, 'o'},
            {"format", required_argument, nullptr, 'f'},
            {"pretty", no_argument, nullptr, 'p'},
            {"pid", required_argument, nullptr, 'p'},
            {"raw", no_argument, nullptr, 'r'},
            {"xml", no_argument, nullptr, 'x'},
            {"help", no_argument, nullptr, 'h'},
            {},
        };
        const char *input = query ? "-" : nullptr;
        const char *output = "-";
        bool from_xml = false, xml = false, raw = false, pretty = false;
        pid_t pid = -1;
        int option;
        while ((option = getopt_long(argc, argv, process ? "p:o:xh" : "i:o:f:prxh", options, nullptr)) != -1) {
            switch (option) {
            case 'i':
                input = optarg;
                break;
            case 'o':
                output = optarg;
                break;
            case 'p':
                if (process && optarg) {
                    char *end;
                    long value = strtol(optarg, &end, 10);
                    if (*end || value <= 0 || value > INT_MAX) {
                        errx(EX_USAGE, "invalid pid: %s", optarg);
                    }
                    pid = (pid_t)value;
                } else {
                    pretty = true;
                }
                break;
            case 'f':
                from_xml = !strcmp(optarg, "xml");
                if (!from_xml && strcmp(optarg, "der")) {
                    errx(EX_USAGE, "invalid format: %s", optarg);
                }
                break;
            case 'r':
                raw = true;
                break;
            case 'x':
                xml = true;
                break;
            case 'h':
                fputs(usage, stdout);
                return 0;
            default:
                fputs(usage, stderr);
                return EX_USAGE;
            }
        }
        if (process ? pid < 0 : !input) {
            fputs(usage, stderr);
            return EX_USAGE;
        }
        NSData *data;
        if (macho) {
            data = macho_entitlements(input, xml);
        } else if (process) {
            data = process_entitlements(pid, xml);
        } else {
            data = read_data(input);
            if (!data.length) {
                errx(EX_DATAERR, "%s: empty input", input);
            }
            if (from_xml) {
                id value = [NSPropertyListSerialization propertyListWithData:data
                                                                     options:0
                                                                      format:nullptr
                                                                       error:nullptr];
                if (![value isKindOfClass:NSDictionary.class]) {
                    errx(EX_DATAERR, "%s: expected a property list dictionary", input);
                }
                data = serialize_der(value);
            }
            data = query_der(data, raw, argv + optind, pretty ? stderr : nullptr, xml);
        }
        write_data(output, data);
    }
    return 0;
}
