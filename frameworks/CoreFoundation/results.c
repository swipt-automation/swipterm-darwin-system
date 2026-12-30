#include "corefoundation.h"

#include <stdlib.h>
#include <string.h>

static CFURLRef translated_url(CFURLRef url) {
    if (!file_url(url) || CFURLIsFileReferenceURL(url)) {
        return nullptr;
    }
    CFURLRef base = CFURLGetBaseURL(url);
    if (base != nullptr) {
        CFURLRef guest = translated_url(base);
        if (guest == nullptr) {
            return nullptr;
        }
        CFURLRef result = CFURLCreateWithString(CFGetAllocator(url), CFURLGetString(url), guest);
        CFRelease(guest);
        return result;
    }
    char path[PATH_MAX], guest[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, false, (UInt8 *)path, sizeof(path)) || path[0] != '/' ||
        !swipterm_path_to_guest(path, guest) || strcmp(path, guest) == 0) {
        return nullptr;
    }
    CFURLRef result = path_url(CFGetAllocator(url), guest, CFURLHasDirectoryPath(url));
    CFStringRef string = CFURLGetString(url);
    if (result == nullptr ||
        (CFStringHasPrefix(string, CFSTR("file:///")) && CFStringFind(string, CFSTR("?"), 0).location == kCFNotFound &&
         CFStringFind(string, CFSTR("#"), 0).location == kCFNotFound)) {
        return result;
    }
    CFStringRef before = CFURLCopyPath(url);
    CFStringRef after = CFURLCopyPath(result);
    CFMutableStringRef copy = CFStringCreateMutableCopy(nullptr, 0, string);
    CFRange range = CFStringFind(string, before, 0);
    if (range.location != kCFNotFound) {
        CFStringReplace(copy, range, after);
        CFRelease(result);
        result = CFURLCreateWithString(CFGetAllocator(url), copy, nullptr);
    }
    CFRelease(copy);
    CFRelease(after);
    CFRelease(before);
    return result;
}

static CFStringRef translated_string(CFStringRef text, bool message) {
    if (CFStringHasPrefix(text, CFSTR("file:"))) {
        CFURLRef url = CFURLCreateWithString(nullptr, text, nullptr);
        if (url != nullptr) {
            CFURLRef guest = translated_url(url);
            CFRelease(url);
            if (guest != nullptr) {
                CFStringRef result = CFRetain(CFURLGetString(guest));
                CFRelease(guest);
                return result;
            }
        }
    }
    if (!message) {
        char path[PATH_MAX], guest[PATH_MAX];
        if (CFStringHasPrefix(text, CFSTR("/")) && CFStringGetFileSystemRepresentation(text, path, sizeof(path)) &&
            swipterm_path_to_guest(path, guest) && strcmp(path, guest) != 0) {
            return CFStringCreateWithFileSystemRepresentation(nullptr, guest);
        }
        return nullptr;
    }
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(text), kCFStringEncodingUTF8) + 1;
    char *bytes = malloc((size_t)size);
    CFMutableStringRef result = nullptr;
    if (CFStringGetCString(text, bytes, size, kCFStringEncodingUTF8)) {
        char *start = bytes;
        for (char *path = strchr(start, '/'); path != nullptr;) {
            size_t length = strcspn(path, "\"'\n");
            char host[PATH_MAX], guest[PATH_MAX];
            if (length >= sizeof(host)) {
                length = sizeof(host) - 1;
            }
            memcpy(host, path, length);
            host[length] = '\0';
            if (!swipterm_path_to_guest(host, guest) || strcmp(host, guest) == 0) {
                path = strchr(path + 1, '/');
                continue;
            }
            if (result == nullptr) {
                result = CFStringCreateMutable(nullptr, 0);
            }
            *path = '\0';
            CFStringAppendCString(result, start, kCFStringEncodingUTF8);
            CFStringAppendCString(result, guest, kCFStringEncodingUTF8);
            start = path + length;
            path = strchr(start, '/');
        }
        if (result != nullptr) {
            CFStringAppendCString(result, start, kCFStringEncodingUTF8);
        }
    }
    free(bytes);
    return result;
}

static CFTypeRef translated_value(CFTypeRef value, bool message);

typedef struct {
    CFDictionaryRef source;
    CFMutableDictionaryRef copy;
    bool message;
} dictionary_context;

static void translate_entry(const void *key, const void *value, void *context) {
    dictionary_context *dictionary = context;
    CFTypeRef translated = translated_value(value, dictionary->message);
    if (translated != nullptr) {
        if (dictionary->copy == nullptr) {
            dictionary->copy = CFDictionaryCreateMutableCopy(nullptr, 0, dictionary->source);
        }
        CFDictionarySetValue(dictionary->copy, key, translated);
        CFRelease(translated);
    }
}

static CFTypeRef translated_value(CFTypeRef value, bool message) {
    CFTypeID type = CFGetTypeID(value);
    if (type == CFURLGetTypeID()) {
        return translated_url(value);
    }
    if (type == CFStringGetTypeID()) {
        return translated_string(value, message);
    }
    if (type == CFArrayGetTypeID()) {
        CFMutableArrayRef copy = nullptr;
        for (CFIndex index = 0, count = CFArrayGetCount(value); index < count; ++index) {
            CFTypeRef item = translated_value(CFArrayGetValueAtIndex(value, index), message);
            if (item != nullptr) {
                if (copy == nullptr) {
                    copy = CFArrayCreateMutableCopy(nullptr, 0, value);
                }
                CFArraySetValueAtIndex(copy, index, item);
                CFRelease(item);
            }
        }
        return copy;
    }
    if (type == CFDictionaryGetTypeID()) {
        dictionary_context dictionary = {.source = value, .message = message};
        CFDictionaryApplyFunction(value, translate_entry, &dictionary);
        return dictionary.copy;
    }
    if (type == CFErrorGetTypeID()) {
        CFErrorRef error = (CFErrorRef)value;
        CFDictionaryRef info = CFErrorCopyUserInfo(error);
        CFDictionaryRef guest = translated_value(info, true);
        CFRelease(info);
        if (guest != nullptr) {
            CFErrorRef copy =
                CFErrorCreate(CFGetAllocator(error), CFErrorGetDomain(error), CFErrorGetCode(error), guest);
            CFRelease(guest);
            return copy;
        }
    }
    return nullptr;
}

CFTypeRef guest_result(CFTypeRef result) {
    if (result == nullptr) {
        return nullptr;
    }
    CFTypeRef translated = translated_value(result, false);
    if (translated == nullptr) {
        return result;
    }
    CFRelease(result);
    return translated;
}
