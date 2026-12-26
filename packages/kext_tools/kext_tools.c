#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/kext/KextManager.h>
#include <getopt.h>
#include <libkern/OSKextLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sysexits.h>
#include <unistd.h>

static const char *describe(OSReturn code) {
    switch (code) {
    case kOSKextReturnNotFound:
        return "not found";
    case kOSKextReturnNotPrivileged:
        return "must be running as root";
    default:
        return "kernel extensions cannot be loaded in a container";
    }
}

static int usage(const char *name) {
    fprintf(stderr,
            "No kernel extensions specified; name kernel extension bundles\n"
            "    following options, or use -bundle-id (-b).\n"
            "usage: %s [options] [--] [kext] ...\n",
            name);
    return EX_USAGE;
}

static OSReturn apply(bool load, bool identifier, const char *name) {
    CFStringRef string = CFStringCreateWithFileSystemRepresentation(nullptr, name);
    OSReturn code = kOSKextReturnInvalidArgument;
    if (string != nullptr && identifier) {
        code = load ? KextManagerLoadKextWithIdentifier(string, nullptr) : KextManagerUnloadKextWithIdentifier(string);
    } else if (string != nullptr) {
        CFURLRef url = CFURLCreateWithFileSystemPath(nullptr, string, kCFURLPOSIXPathStyle, true);
        CFBundleRef bundle = load ? nullptr : CFBundleCreate(nullptr, url);
        CFStringRef bundle_identifier = bundle == nullptr ? nullptr : CFBundleGetIdentifier(bundle);
        if (load) {
            code = KextManagerLoadKextWithURL(url, nullptr);
        } else {
            code = bundle_identifier == nullptr ? kOSKextReturnNotFound
                                                : KextManagerUnloadKextWithIdentifier(bundle_identifier);
        }
        if (bundle != nullptr) {
            CFRelease(bundle);
        }
        CFRelease(url);
    }
    if (string != nullptr) {
        CFRelease(string);
    }
    if (code != kOSReturnSuccess) {
        fprintf(stderr, "Failed to %s %s: %s.\n", load ? "load" : "unload", name, describe(code));
    }
    return code;
}

static int change(int argc, char **argv, bool load) {
    // kextload and kextunload take different options; those that only tune how a kext is loaded have no effect here.
    static const struct option options[] = {
        {"bundle-id", required_argument, nullptr, 'b'},
        {"class-name", required_argument, nullptr, 'c'},
        {"dependency", required_argument, nullptr, 'd'},
        {"help", no_argument, nullptr, 'h'},
        {"module-id", required_argument, nullptr, 'm'},
        {"personalities-only", no_argument, nullptr, 'p'},
        {"quiet", no_argument, nullptr, 'q'},
        {"repository", required_argument, nullptr, 'r'},
        {"terminate", required_argument, nullptr, 't'},
        {"verbose", optional_argument, nullptr, 'v'},
        {},
    };
    int status = 0;
    bool named = false;
    int option;
    while ((option = getopt_long_only(argc, argv, load ? "b:d:hqr:tv::" : "b:c:hm:pqv::", options, nullptr)) != -1) {
        switch (option) {
        case 'b':
        case 'm':
            named = true;
            status = apply(load, true, optarg) == kOSReturnSuccess ? status : EX_OSERR;
            break;
        case 'h':
            printf("usage: %s [options] [--] [kext] ...\n", getprogname());
            return 0;
        case '?':
            return EX_USAGE;
        }
    }
    for (; optind < argc; ++optind) {
        named = true;
        status = apply(load, false, argv[optind]) == kOSReturnSuccess ? status : EX_OSERR;
    }
    return named ? status : usage(getprogname());
}

static int list(int argc, char **argv) {
    static const struct option options[] = {
        {"arch", no_argument, nullptr, 'a'},
        {"bundle-id", required_argument, nullptr, 'b'},
        {"no-kernel", no_argument, nullptr, 'k'},
        {"list-only", no_argument, nullptr, 'l'},
        {},
    };
    bool header = true;
    int option;
    while ((option = getopt_long_only(argc, argv, "ab:kl", options, nullptr)) != -1) {
        if (option == '?') {
            return EX_USAGE;
        }
        header = header && option != 'l';
    }
    if (header) {
        puts("Index Refs Address            Size       Wired      Name (Version) UUID <Linked Against>");
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *name = getprogname();
    if (strcmp(name, "kextstat") == 0) {
        return list(argc, argv);
    }
    return change(argc, argv, strcmp(name, "kextunload") != 0);
}
