#include <CoreFoundation/CoreFoundation.h>
#include <getopt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *const usage =
    "Usage: sw_vers [--help|--productName|--productVersion|--productVersionExtra|--buildVersion]";

typedef enum {
    SHOW_ALL,
    SHOW_NAME,
    SHOW_VERSION,
    SHOW_EXTRA,
    SHOW_BUILD,
    SHOW_BUILD_ID,
    SHOW_XBS_VERSION,
    SHOW_RELEASE_TYPE,
} selection;

typedef struct {
    char *name;
    char *version;
    char *extra;
    char *build;
    char *release_type;
    char *build_id;
} system_version;

static CFDictionaryRef load_plist(const char *path, char **error) {
    CFStringRef string = CFStringCreateWithCString(kCFAllocatorDefault, path, kCFStringEncodingUTF8);
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, string, kCFURLPOSIXPathStyle, false);
    CFRelease(string);
    CFReadStreamRef stream = CFReadStreamCreateWithFile(kCFAllocatorDefault, url);
    CFRelease(url);
    CFPropertyListRef list = nullptr;
    CFErrorRef failure = nullptr;
    if (!CFReadStreamOpen(stream)) {
        *error = strdup("Could not load plist from disk");
    } else {
        list =
            CFPropertyListCreateWithStream(kCFAllocatorDefault, stream, 0, kCFPropertyListImmutable, nullptr, &failure);
        CFReadStreamClose(stream);
        if (list == nullptr) {
            CFStringRef description = failure == nullptr ? nullptr : CFErrorCopyDescription(failure);
            char text[1024];
            *error = strdup(description != nullptr &&
                                    CFStringGetCString(description, text, sizeof(text), kCFStringEncodingUTF8)
                                ? text
                                : "Unknown error");
            if (description != nullptr) {
                CFRelease(description);
            }
            if (failure != nullptr) {
                CFRelease(failure);
            }
        }
    }
    CFRelease(stream);
    if (list != nullptr && CFGetTypeID(list) != CFDictionaryGetTypeID()) {
        CFRelease(list);
        list = nullptr;
        *error = strdup("Unknown error");
    }
    return list;
}

static char *copy_value(CFDictionaryRef dictionary, CFStringRef key) {
    CFTypeRef value;
    if (!CFDictionaryGetValueIfPresent(dictionary, key, &value) || CFGetTypeID(value) != CFStringGetTypeID()) {
        return nullptr;
    }
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8) + 1;
    char *text = malloc((size_t)size);
    if (!CFStringGetCString(value, text, size, kCFStringEncodingUTF8)) {
        free(text);
        return nullptr;
    }
    return text;
}

static void put(const char *value) {
    if (value != nullptr) {
        puts(value);
    }
}

int main(int argc, char **argv) {
    static const struct option options[] = {
        {"productName", no_argument, nullptr, 'n'},
        {"ProductName", no_argument, nullptr, 'n'},
        {"productname", no_argument, nullptr, 'n'},
        {"productVersion", no_argument, nullptr, 'v'},
        {"ProductVersion", no_argument, nullptr, 'v'},
        {"productversion", no_argument, nullptr, 'v'},
        {"productVersionExtra", no_argument, nullptr, 'e'},
        {"ProductVersionExtra", no_argument, nullptr, 'e'},
        {"productversionextra", no_argument, nullptr, 'e'},
        {"buildVersion", no_argument, nullptr, 'b'},
        {"BuildVersion", no_argument, nullptr, 'b'},
        {"buildversion", no_argument, nullptr, 'b'},
        {"XBSVersion", no_argument, nullptr, 'x'},
        {"xbsversion", no_argument, nullptr, 'x'},
        {"releaseType", no_argument, nullptr, 'r'},
        {"ReleaseType", no_argument, nullptr, 'r'},
        {"releasetype", no_argument, nullptr, 'r'},
        {"buildID", no_argument, nullptr, 'i'},
        {"BuildID", no_argument, nullptr, 'i'},
        {"buildid", no_argument, nullptr, 'i'},
        {"plist", required_argument, nullptr, 'P'},
        {"help", no_argument, nullptr, 'h'},
        {},
    };
    selection selected = SHOW_ALL;
    char *path = nullptr;
    int option;
    while ((option = getopt_long_only(argc, argv, "nvebxriP:h", options, nullptr)) != -1) {
        switch (option) {
        case 'n':
            selected = SHOW_NAME;
            break;
        case 'v':
            selected = SHOW_VERSION;
            break;
        case 'e':
            selected = SHOW_EXTRA;
            break;
        case 'b':
            selected = SHOW_BUILD;
            break;
        case 'i':
            selected = SHOW_BUILD_ID;
            break;
        case 'x':
            selected = SHOW_XBS_VERSION;
            break;
        case 'r':
            selected = SHOW_RELEASE_TYPE;
            break;
        case 'P':
            path = strdup(optarg);
            break;
        case 'h':
            puts(usage);
            exit(0);
        default:
            puts(usage);
            exit(1);
        }
    }
    CFDictionaryRef dictionary;
    if (path != nullptr) {
        char *error = nullptr;
        dictionary = load_plist(path, &error);
        if (dictionary == nullptr) {
            fprintf(stderr, "**** ERROR **** Unable to load system version from path '%s': %s\n", path, error);
            exit(1);
        }
    } else {
        char *error = nullptr;
        dictionary = load_plist("/System/Library/CoreServices/SystemVersion.plist", &error);
        if (dictionary == nullptr) {
            fputs("**** ERROR **** Unknown error loading system version plist: missing or malformed\n", stderr);
            exit(1);
        }
    }
    system_version version = {
        .name = copy_value(dictionary, CFSTR("ProductName")),
        .version = copy_value(dictionary, CFSTR("ProductVersion")),
        .extra = copy_value(dictionary, CFSTR("ProductVersionExtra")),
        .build = copy_value(dictionary, CFSTR("ProductBuildVersion")),
        .release_type = copy_value(dictionary, CFSTR("ReleaseType")),
        .build_id = copy_value(dictionary, CFSTR("BuildID")),
    };
    CFRelease(dictionary);
    switch (selected) {
    case SHOW_ALL:
        printf("ProductName:\t\t%s\n", version.name);
        printf("ProductVersion:\t\t%s\n", version.version);
        if (version.extra != nullptr) {
            printf("ProductVersionExtra:\t%s\n", version.extra);
        }
        printf("BuildVersion:\t\t%s\n", version.build);
        if (version.release_type != nullptr) {
            printf("ReleaseType:\t\t%s\n", version.release_type);
        }
        break;
    case SHOW_NAME:
        put(version.name);
        break;
    case SHOW_VERSION:
        put(version.version);
        break;
    case SHOW_EXTRA:
        put(version.extra);
        break;
    case SHOW_BUILD:
        put(version.build);
        break;
    case SHOW_BUILD_ID:
        put(version.build_id);
        break;
    case SHOW_XBS_VERSION:
        break;
    case SHOW_RELEASE_TYPE:
        put(version.release_type);
        break;
    }
    exit(0);
}
