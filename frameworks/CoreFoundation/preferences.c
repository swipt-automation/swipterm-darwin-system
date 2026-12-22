#include "corefoundation.h"

#include <crt_externs.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#define GLOBAL_DOMAIN ".GlobalPreferences"
#define ARGUMENT_DOMAIN "NSArgumentDomain"
#define REGISTRATION_DOMAIN "NSRegistrationDomain"
#define BY_HOST_SUFFIX ".00000000-0000-0000-0000-000000000000.plist"

// MARK: - Files

static bool preference_path(const char *home, const char *domain, bool by_host, char path[PATH_MAX]) {
    const char *format =
        by_host ? "%s/Library/Preferences/ByHost/%s" BY_HOST_SUFFIX : "%s/Library/Preferences/%s.plist";
    return snprintf(path, PATH_MAX, format, home, domain) < PATH_MAX;
}

static CFStringRef domain_name(CFStringRef application) {
    if (application == nullptr || CFEqual(application, kCFPreferencesCurrentApplication)) {
        return current_application();
    }
    if (CFEqual(application, kCFPreferencesAnyApplication) || CFEqual(application, CFSTR("NSGlobalDomain"))) {
        return CFSTR(GLOBAL_DOMAIN);
    }
    return CFRetain(application);
}

static bool any_user(CFStringRef user) {
    return user != nullptr && CFEqual(user, kCFPreferencesAnyUser);
}

static bool current_host(CFStringRef host) {
    return host != nullptr && CFEqual(host, kCFPreferencesCurrentHost);
}

typedef struct {
    char home[PATH_MAX];
} preference_search;

static bool domain_file(preference_search *search, CFStringRef domain, bool all_users, bool by_host,
                        char path[PATH_MAX]) {
    char name[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation(domain, name, sizeof(name))) {
        return false;
    }
    size_t length = strlen(name);
    bool plist = length > 6 && strcmp(name + length - 6, ".plist") == 0;
    if (name[0] == '/') {
        return snprintf(path, PATH_MAX, "%s%s", name, plist ? "" : ".plist") < PATH_MAX;
    }
    if (!all_users && search->home[0] == '\0' && !guest_home(search->home)) {
        return false;
    }
    return preference_path(all_users ? "" : search->home, name, by_host, path);
}

static CFMutableDictionaryRef empty_values(void) {
    return CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static pthread_mutex_t preferences_lock = PTHREAD_MUTEX_INITIALIZER;
static CFMutableDictionaryRef suites;
static CFMutableDictionaryRef volatile_domains;

static CFDictionaryRef file_read(const char *path, struct stat *version) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0 || fstat(fd, version) != 0 || version->st_size <= 0) {
        if (fd >= 0) {
            close(fd);
        }
        return nullptr;
    }
    CFMutableDataRef data = CFDataCreateMutable(nullptr, 0);
    CFDataSetLength(data, (CFIndex)version->st_size);
    ssize_t total = 0;
    while (total < version->st_size) {
        ssize_t count = read(fd, CFDataGetMutableBytePtr(data) + total, (size_t)(version->st_size - total));
        if (count <= 0) {
            break;
        }
        total += count;
    }
    close(fd);
    CFDataSetLength(data, (CFIndex)total);
    CFPropertyListRef values = CFPropertyListCreateWithData(nullptr, data, kCFPropertyListImmutable, nullptr, nullptr);
    CFRelease(data);
    if (values != nullptr && CFGetTypeID(values) == CFDictionaryGetTypeID()) {
        return values;
    }
    if (values != nullptr) {
        CFRelease(values);
    }
    return nullptr;
}

static void make_directories(char *path) {
    for (char *slash = strchr(path + 1, '/'); slash != nullptr; slash = strchr(slash + 1, '/')) {
        *slash = '\0';
        mkdir(path, 0755);
        *slash = '/';
    }
}

static bool file_write(const char *path, CFDictionaryRef values) {
    CFDataRef data = CFPropertyListCreateData(nullptr, values, kCFPropertyListBinaryFormat_v1_0, 0, nullptr);
    if (data == nullptr) {
        return false;
    }
    char temporary[PATH_MAX];
    snprintf(temporary, sizeof(temporary), "%s.XXXXXX", path);
    int fd = mkstemp(temporary);
    bool written = fd >= 0 && write(fd, CFDataGetBytePtr(data), (size_t)CFDataGetLength(data)) == CFDataGetLength(data);
    if (fd >= 0) {
        fchmod(fd, 0600);
        written = close(fd) == 0 && written;
    }
    CFRelease(data);
    if (written && rename(temporary, path) == 0) {
        return true;
    }
    if (fd >= 0) {
        unlink(temporary);
    }
    return false;
}

static void value_set(CFMutableDictionaryRef values, CFStringRef key, CFPropertyListRef value) {
    if (value == nullptr) {
        CFDictionaryRemoveValue(values, key);
        return;
    }
    CFPropertyListRef copy = CFPropertyListCreateDeepCopy(nullptr, value, kCFPropertyListMutableContainers);
    CFDictionarySetValue(values, key, copy != nullptr ? copy : value);
    if (copy != nullptr) {
        CFRelease(copy);
    }
}

static void dictionary_merge(CFMutableDictionaryRef target, CFDictionaryRef source) {
    if (source == nullptr) {
        return;
    }
    CFIndex count = CFDictionaryGetCount(source);
    if (count <= 0) {
        return;
    }
    const void **keys = malloc(sizeof(void *) * (size_t)count * 2);
    const void **objects = keys + count;
    CFDictionaryGetKeysAndValues(source, keys, objects);
    for (CFIndex index = 0; index < count; ++index) {
        value_set(target, keys[index], objects[index]);
    }
    free(keys);
}

static bool domain_change(CFStringRef application, CFStringRef user, CFStringRef host, CFDictionaryRef set,
                          CFArrayRef removed) {
    CFStringRef domain = domain_name(application);
    char path[PATH_MAX];
    bool found = domain_file(&(preference_search){}, domain, any_user(user), current_host(host), path);
    CFRelease(domain);
    if (!found) {
        return false;
    }
    char directory[PATH_MAX];
    strlcpy(directory, path, sizeof(directory));
    make_directories(directory);
    *strrchr(directory, '/') = '\0';
    int lock = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (lock < 0 || flock(lock, LOCK_EX) != 0) {
        if (lock >= 0) {
            close(lock);
        }
        return false;
    }
    struct stat version;
    CFDictionaryRef previous = file_read(path, &version);
    CFMutableDictionaryRef values =
        previous == nullptr ? empty_values() : CFDictionaryCreateMutableCopy(nullptr, 0, previous);
    if (previous != nullptr) {
        CFRelease(previous);
    }
    dictionary_merge(values, set);
    for (CFIndex index = 0; removed != nullptr && index < CFArrayGetCount(removed); ++index) {
        CFDictionaryRemoveValue(values, CFArrayGetValueAtIndex(removed, index));
    }
    bool written = file_write(path, values);
    close(lock);
    CFRelease(values);
    return written;
}

typedef struct {
    dev_t device;
    uint32_t generation;
    ino_t inode;
    off_t size;
    struct timespec modified;
    struct timespec changed;
} file_version;

static file_version version_of(const struct stat *info) {
    return (file_version){info->st_dev,  info->st_gen,       info->st_ino,
                          info->st_size, info->st_mtimespec, info->st_ctimespec};
}

static CFDictionaryRef domain_values(preference_search *search, CFStringRef domain, bool all_users, bool by_host) {
    char path[PATH_MAX];
    struct stat info;
    if (!domain_file(search, domain, all_users, by_host, path) || stat(path, &info) != 0 || info.st_size <= 0) {
        return empty_values();
    }
    bool readable = (info.st_mode & 0444) == 0444 || (info.st_uid == geteuid() && (info.st_mode & S_IRUSR) != 0);
    if (!S_ISREG(info.st_mode) || !readable) {
        return file_read(path, &info) ?: empty_values();
    }
    static CFMutableDictionaryRef files;
    CFStringRef name = CFStringCreateWithFileSystemRepresentation(nullptr, path);
    file_version version = version_of(&info);
    pthread_mutex_lock(&preferences_lock);
    if (files == nullptr) {
        files = empty_values();
    }
    CFArrayRef entry = CFDictionaryGetValue(files, name);
    if (entry != nullptr &&
        memcmp(CFDataGetBytePtr(CFArrayGetValueAtIndex(entry, 0)), &version, sizeof(version)) == 0) {
        CFDictionaryRef values = CFRetain(CFArrayGetValueAtIndex(entry, 1));
        pthread_mutex_unlock(&preferences_lock);
        CFRelease(name);
        return values;
    }
    pthread_mutex_unlock(&preferences_lock);
    CFDictionaryRef values = file_read(path, &info);
    if (values != nullptr) {
        version = version_of(&info);
        CFDataRef stamp = CFDataCreate(nullptr, (const UInt8 *)&version, sizeof(version));
        const void *pair[] = {stamp, values};
        entry = CFArrayCreate(nullptr, pair, 2, &kCFTypeArrayCallBacks);
        pthread_mutex_lock(&preferences_lock);
        CFDictionarySetValue(files, name, entry);
        pthread_mutex_unlock(&preferences_lock);
        CFRelease(entry);
        CFRelease(stamp);
    }
    CFRelease(name);
    return values ?: empty_values();
}

// MARK: - Volatile & Suites

static CFDictionaryRef parse_arguments(void) {
    CFMutableDictionaryRef result = empty_values();
    int count = *_NSGetArgc();
    char **values = *_NSGetArgv();
    for (int index = 1; index + 1 < count; ++index) {
        const char *argument = values[index];
        const char *raw = values[index + 1];
        if (argument[0] != '-' || argument[1] == '\0' || argument[1] == '-' || raw[0] == '-') {
            continue;
        }
        ++index;
        CFStringRef key = CFStringCreateWithCString(nullptr, argument + 1, kCFStringEncodingUTF8);
        if (key == nullptr) {
            continue;
        }
        const char *trimmed = raw;
        while (isspace((unsigned char)*trimmed)) {
            ++trimmed;
        }
        CFPropertyListRef value = nullptr;
        if (*trimmed == '"' || *trimmed == '(' || *trimmed == '<' || *trimmed == '[' || *trimmed == '{') {
            CFDataRef data = CFDataCreate(nullptr, (const UInt8 *)raw, (CFIndex)strlen(raw));
            value = CFPropertyListCreateWithData(nullptr, data, kCFPropertyListImmutable, nullptr, nullptr);
            CFRelease(data);
        }
        if (value == nullptr) {
            value = CFStringCreateWithCString(nullptr, raw, kCFStringEncodingUTF8);
        }
        if (value != nullptr) {
            CFDictionarySetValue(result, key, value);
            CFRelease(value);
        }
        CFRelease(key);
    }
    return result;
}

static CFMutableDictionaryRef volatile_domains_locked(void) {
    if (volatile_domains == nullptr) {
        volatile_domains = empty_values();
        CFDictionaryRef arguments = parse_arguments();
        CFDictionarySetValue(volatile_domains, CFSTR(ARGUMENT_DOMAIN), arguments);
        CFRelease(arguments);
        CFMutableDictionaryRef registration = empty_values();
        CFDictionarySetValue(volatile_domains, CFSTR(REGISTRATION_DOMAIN), registration);
        CFRelease(registration);
    }
    return volatile_domains;
}

static CFDictionaryRef volatile_copy(CFStringRef name) {
    if (name == nullptr) {
        return nullptr;
    }
    pthread_mutex_lock(&preferences_lock);
    CFDictionaryRef domain = CFDictionaryGetValue(volatile_domains_locked(), name);
    CFDictionaryRef copy = domain == nullptr ? nullptr : CFDictionaryCreateCopy(nullptr, domain);
    pthread_mutex_unlock(&preferences_lock);
    return copy;
}

static CFPropertyListRef volatile_value(CFStringRef name, CFStringRef key) {
    pthread_mutex_lock(&preferences_lock);
    CFDictionaryRef domain = CFDictionaryGetValue(volatile_domains_locked(), name);
    CFPropertyListRef value = domain == nullptr ? nullptr : CFDictionaryGetValue(domain, key);
    if (value != nullptr) {
        CFRetain(value);
    }
    pthread_mutex_unlock(&preferences_lock);
    return value;
}

static CFArrayRef suites_of(CFStringRef domain) {
    pthread_mutex_lock(&preferences_lock);
    CFArrayRef list = suites == nullptr ? nullptr : CFDictionaryGetValue(suites, domain);
    list =
        list != nullptr ? CFArrayCreateCopy(nullptr, list) : CFArrayCreate(nullptr, nullptr, 0, &kCFTypeArrayCallBacks);
    pthread_mutex_unlock(&preferences_lock);
    return list;
}

static const bool search_places[][2] = {{false, false}, {false, true}, {true, false}};

static CFPropertyListRef search_domain(preference_search *search, CFStringRef domain, CFStringRef key) {
    for (size_t index = 0; index < sizeof(search_places) / sizeof(search_places[0]); ++index) {
        CFDictionaryRef values = domain_values(search, domain, search_places[index][0], search_places[index][1]);
        CFPropertyListRef value = CFDictionaryGetValue(values, key);
        if (value != nullptr) {
            CFRetain(value);
        }
        CFRelease(values);
        if (value != nullptr) {
            return value;
        }
    }
    return nullptr;
}

static void merge_domain(preference_search *search, CFMutableDictionaryRef target, CFStringRef domain) {
    for (size_t index = sizeof(search_places) / sizeof(search_places[0]); index-- > 0;) {
        CFDictionaryRef values = domain_values(search, domain, search_places[index][0], search_places[index][1]);
        dictionary_merge(target, values);
        CFRelease(values);
    }
}

// MARK: - Interface

EXPORT CFPropertyListRef CFPreferencesCopyAppValue(CFStringRef key, CFStringRef application) {
    if (key == nullptr) {
        return nullptr;
    }
    CFStringRef domain = domain_name(application);
    CFStringRef current = current_application();
    bool is_current = CFEqual(domain, current);
    CFRelease(current);

    CFPropertyListRef value = is_current ? volatile_value(CFSTR(ARGUMENT_DOMAIN), key) : nullptr;
    preference_search search = {};
    if (value == nullptr) {
        value = search_domain(&search, domain, key);
    }
    CFArrayRef domain_suites = suites_of(domain);
    for (CFIndex index = 0; value == nullptr && index < CFArrayGetCount(domain_suites); ++index) {
        value = search_domain(&search, CFArrayGetValueAtIndex(domain_suites, index), key);
    }
    CFRelease(domain_suites);
    if (value == nullptr && !CFEqual(domain, CFSTR(GLOBAL_DOMAIN))) {
        value = search_domain(&search, CFSTR(GLOBAL_DOMAIN), key);
    }
    if (value == nullptr) {
        value = volatile_value(CFSTR(REGISTRATION_DOMAIN), key);
    }
    CFRelease(domain);
    return value;
}

EXPORT CFDictionaryRef _CFPrefsCopyAppDictionary(CFStringRef application) {
    CFStringRef domain = domain_name(application);
    CFStringRef current = current_application();
    bool is_current = CFEqual(domain, current);
    CFRelease(current);

    CFMutableDictionaryRef result = empty_values();
    CFDictionaryRef registration = volatile_copy(CFSTR(REGISTRATION_DOMAIN));
    dictionary_merge(result, registration);
    if (registration != nullptr) {
        CFRelease(registration);
    }

    preference_search search = {};
    if (!CFEqual(domain, CFSTR(GLOBAL_DOMAIN))) {
        merge_domain(&search, result, CFSTR(GLOBAL_DOMAIN));
    }
    CFArrayRef domain_suites = suites_of(domain);
    for (CFIndex index = CFArrayGetCount(domain_suites); index-- > 0;) {
        merge_domain(&search, result, CFArrayGetValueAtIndex(domain_suites, index));
    }
    CFRelease(domain_suites);
    merge_domain(&search, result, domain);
    CFRelease(domain);

    if (is_current) {
        CFDictionaryRef arguments = volatile_copy(CFSTR(ARGUMENT_DOMAIN));
        dictionary_merge(result, arguments);
        if (arguments != nullptr) {
            CFRelease(arguments);
        }
    }
    return result;
}

EXPORT void _CFXPreferencesRegisterDefaultValues(CFDictionaryRef defaults) {
    if (defaults == nullptr) {
        return;
    }
    pthread_mutex_lock(&preferences_lock);
    CFMutableDictionaryRef domains = volatile_domains_locked();
    CFDictionaryRef previous = CFDictionaryGetValue(domains, CFSTR(REGISTRATION_DOMAIN));
    CFMutableDictionaryRef registration =
        previous == nullptr ? empty_values() : CFDictionaryCreateMutableCopy(nullptr, 0, previous);
    dictionary_merge(registration, defaults);
    CFDictionarySetValue(domains, CFSTR(REGISTRATION_DOMAIN), registration);
    CFRelease(registration);
    pthread_mutex_unlock(&preferences_lock);
}

EXPORT CFArrayRef _CFXPreferencesCopyVolatileSourceNames(void) {
    pthread_mutex_lock(&preferences_lock);
    CFMutableDictionaryRef domains = volatile_domains_locked();
    CFIndex count = CFDictionaryGetCount(domains);
    const void **keys = count > 0 ? malloc(sizeof(void *) * (size_t)count) : nullptr;
    if (count > 0) {
        CFDictionaryGetKeysAndValues(domains, keys, nullptr);
    }
    CFArrayRef names = CFArrayCreate(nullptr, keys, count, &kCFTypeArrayCallBacks);
    free(keys);
    pthread_mutex_unlock(&preferences_lock);
    return names;
}

EXPORT CFDictionaryRef _CFXPreferencesCopyDictionaryForNamedVolatileSource(CFStringRef name) {
    return volatile_copy(name);
}

EXPORT void _CFXPreferencesReplaceValuesInNamedVolatileSource(CFStringRef name, CFDictionaryRef values) {
    if (name == nullptr) {
        return;
    }
    CFMutableDictionaryRef copy = empty_values();
    dictionary_merge(copy, values);
    pthread_mutex_lock(&preferences_lock);
    CFDictionarySetValue(volatile_domains_locked(), name, copy);
    pthread_mutex_unlock(&preferences_lock);
    CFRelease(copy);
}

EXPORT void _CFXPreferencesRemoveNamedVolatileSource(CFStringRef name) {
    if (name == nullptr || CFEqual(name, CFSTR(ARGUMENT_DOMAIN)) || CFEqual(name, CFSTR(REGISTRATION_DOMAIN))) {
        return;
    }
    pthread_mutex_lock(&preferences_lock);
    CFDictionaryRemoveValue(volatile_domains_locked(), name);
    pthread_mutex_unlock(&preferences_lock);
}

static bool number_value(CFPropertyListRef value, double *number, bool *boolean) {
    if (value == nullptr) {
        return false;
    }
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        *boolean = CFBooleanGetValue(value);
        *number = *boolean;
        return true;
    }
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberDoubleType, number);
        *boolean = *number != 0;
        return true;
    }
    if (CFGetTypeID(value) != CFStringGetTypeID()) {
        return false;
    }
    char text[64];
    if (!CFStringGetCString(value, text, sizeof(text), kCFStringEncodingUTF8)) {
        return false;
    }
    *number = strtod(text, nullptr);
    *boolean = strcasecmp(text, "yes") == 0 || strcasecmp(text, "true") == 0 || strtol(text, nullptr, 10) != 0;
    return true;
}

EXPORT Boolean CFPreferencesGetAppBooleanValue(CFStringRef key, CFStringRef application, Boolean *valid) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(key, application);
    double number = 0;
    bool boolean = false;
    bool ok = number_value(value, &number, &boolean);
    if (value != nullptr) {
        CFRelease(value);
    }
    if (valid != nullptr) {
        *valid = ok;
    }
    return ok && boolean;
}

EXPORT CFIndex CFPreferencesGetAppIntegerValue(CFStringRef key, CFStringRef application, Boolean *valid) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(key, application);
    double number = 0;
    bool boolean = false;
    bool ok = number_value(value, &number, &boolean);
    if (value != nullptr) {
        CFRelease(value);
    }
    if (valid != nullptr) {
        *valid = ok;
    }
    return ok ? (CFIndex)number : 0;
}

EXPORT void CFPreferencesSetAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef application) {
    CFPreferencesSetValue(key, value, application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

EXPORT void CFPreferencesAddSuitePreferencesToApp(CFStringRef application, CFStringRef suite) {
    if (suite == nullptr) {
        return;
    }
    CFStringRef domain = domain_name(application);
    pthread_mutex_lock(&preferences_lock);
    if (suites == nullptr) {
        suites = empty_values();
    }
    CFMutableArrayRef list = (CFMutableArrayRef)CFDictionaryGetValue(suites, domain);
    if (list == nullptr) {
        list = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
        CFDictionarySetValue(suites, domain, list);
        CFRelease(list);
    }
    if (!CFArrayContainsValue(list, CFRangeMake(0, CFArrayGetCount(list)), suite)) {
        CFArrayAppendValue(list, suite);
    }
    pthread_mutex_unlock(&preferences_lock);
    CFRelease(domain);
}

EXPORT void CFPreferencesRemoveSuitePreferencesFromApp(CFStringRef application, CFStringRef suite) {
    if (suite == nullptr) {
        return;
    }
    CFStringRef domain = domain_name(application);
    pthread_mutex_lock(&preferences_lock);
    CFMutableArrayRef list = suites == nullptr ? nullptr : (CFMutableArrayRef)CFDictionaryGetValue(suites, domain);
    CFIndex index =
        list == nullptr ? kCFNotFound : CFArrayGetFirstIndexOfValue(list, CFRangeMake(0, CFArrayGetCount(list)), suite);
    if (index != kCFNotFound) {
        CFArrayRemoveValueAtIndex(list, index);
    }
    pthread_mutex_unlock(&preferences_lock);
    CFRelease(domain);
}

EXPORT Boolean CFPreferencesAppSynchronize(CFStringRef application) {
    (void)application;
    return true;
}

EXPORT Boolean CFPreferencesAppValueIsForced(CFStringRef key, CFStringRef application) {
    (void)key, (void)application;
    return false;
}

EXPORT CFPropertyListRef CFPreferencesCopyValue(CFStringRef key, CFStringRef application, CFStringRef user,
                                                CFStringRef host) {
    if (key == nullptr) {
        return nullptr;
    }
    CFStringRef domain = domain_name(application);
    CFDictionaryRef values = domain_values(&(preference_search){}, domain, any_user(user), current_host(host));
    CFRelease(domain);
    CFPropertyListRef value = CFDictionaryGetValue(values, key);
    if (value != nullptr) {
        CFRetain(value);
    }
    CFRelease(values);
    return value;
}

EXPORT CFDictionaryRef CFPreferencesCopyMultiple(CFArrayRef keys, CFStringRef application, CFStringRef user,
                                                 CFStringRef host) {
    CFStringRef domain = domain_name(application);
    CFDictionaryRef values = domain_values(&(preference_search){}, domain, any_user(user), current_host(host));
    CFRelease(domain);
    if (keys == nullptr) {
        return values;
    }
    CFMutableDictionaryRef selected = empty_values();
    for (CFIndex index = 0; index < CFArrayGetCount(keys); ++index) {
        CFStringRef key = CFArrayGetValueAtIndex(keys, index);
        CFPropertyListRef value = CFDictionaryGetValue(values, key);
        if (value != nullptr) {
            CFDictionarySetValue(selected, key, value);
        }
    }
    CFRelease(values);
    return selected;
}

EXPORT void CFPreferencesSetValue(CFStringRef key, CFPropertyListRef value, CFStringRef application, CFStringRef user,
                                  CFStringRef host) {
    if (key == nullptr) {
        return;
    }
    if (value == nullptr) {
        CFArrayRef removed = CFArrayCreate(nullptr, (const void **)&key, 1, &kCFTypeArrayCallBacks);
        domain_change(application, user, host, nullptr, removed);
        CFRelease(removed);
        return;
    }
    CFDictionaryRef set = CFDictionaryCreate(nullptr, (const void **)&key, &value, 1, &kCFTypeDictionaryKeyCallBacks,
                                             &kCFTypeDictionaryValueCallBacks);
    domain_change(application, user, host, set, nullptr);
    CFRelease(set);
}

EXPORT void CFPreferencesSetMultiple(CFDictionaryRef values, CFArrayRef removed, CFStringRef application,
                                     CFStringRef user, CFStringRef host) {
    domain_change(application, user, host, values, removed);
}

EXPORT Boolean CFPreferencesSynchronize(CFStringRef application, CFStringRef user, CFStringRef host) {
    (void)application, (void)user, (void)host;
    return true;
}

EXPORT CFArrayRef CFPreferencesCopyKeyList(CFStringRef application, CFStringRef user, CFStringRef host) {
    CFDictionaryRef values = CFPreferencesCopyMultiple(nullptr, application, user, host);
    CFIndex count = CFDictionaryGetCount(values);
    CFArrayRef list = nullptr;
    if (count > 0) {
        const void **keys = malloc(sizeof(void *) * (size_t)count);
        CFDictionaryGetKeysAndValues(values, keys, nullptr);
        list = CFArrayCreate(nullptr, keys, count, &kCFTypeArrayCallBacks);
        free(keys);
    }
    CFRelease(values);
    return list;
}

EXPORT CFArrayRef CFPreferencesCopyApplicationList(CFStringRef user, CFStringRef host) {
    char home[PATH_MAX] = "";
    if (!any_user(user) && !guest_home(home)) {
        return CFArrayCreate(nullptr, nullptr, 0, &kCFTypeArrayCallBacks);
    }
    bool by_host = current_host(host);
    char directory[PATH_MAX];
    const char *format = by_host ? "%s/Library/Preferences/ByHost" : "%s/Library/Preferences";
    if (snprintf(directory, sizeof(directory), format, any_user(user) ? "" : home) >= (int)sizeof(directory)) {
        return CFArrayCreate(nullptr, nullptr, 0, &kCFTypeArrayCallBacks);
    }
    CFMutableArrayRef names = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    DIR *listing = opendir(directory);
    if (listing == nullptr) {
        return names;
    }
    const char *global = by_host ? GLOBAL_DOMAIN BY_HOST_SUFFIX : GLOBAL_DOMAIN ".plist";
    const char *suffix = by_host ? BY_HOST_SUFFIX : ".plist";
    size_t suffix_length = strlen(suffix);
    for (struct dirent *entry = readdir(listing); entry != nullptr; entry = readdir(listing)) {
        if (strcmp(entry->d_name, global) == 0) {
            CFArrayAppendValue(names, kCFPreferencesAnyApplication);
            continue;
        }
        size_t length = strlen(entry->d_name);
        if (entry->d_name[0] == '.' || length <= suffix_length ||
            strcmp(entry->d_name + length - suffix_length, suffix) != 0) {
            continue;
        }
        CFStringRef domain = CFStringCreateWithBytes(nullptr, (const UInt8 *)entry->d_name,
                                                     (CFIndex)(length - suffix_length), kCFStringEncodingUTF8, false);
        if (domain != nullptr) {
            CFArrayAppendValue(names, domain);
            CFRelease(domain);
        }
    }
    closedir(listing);
    return names;
}

// MARK: - Bundle languages

void _CFBundleSetDefaultLocalization(CFStringRef localization);
void _CFBundleFlushLanguageCachesAfterEUIDChange(void);

static CFArrayRef user_languages;

// A null preference list ignores the main bundle, even when the process uses a different language for resources.
EXPORT CFArrayRef CFBundleCopyLocalizationsForPreferences(CFArrayRef available, CFArrayRef preferences) {
    return HOST(CFBundleCopyLocalizationsForPreferences)(available, preferences ?: user_languages);
}

static CFArrayRef copy_main_languages(void) {
    CFBundleRef bundle = CFBundleGetMainBundle();
    if (bundle &&
        CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("CFBundleAllowMixedLocalizations")) == kCFBooleanTrue) {
        return CFRetain(user_languages);
    }

    CFArrayRef available = bundle ? CFBundleCopyBundleLocalizations(bundle) : nullptr;
    CFStringRef development = bundle ? CFBundleGetDevelopmentRegion(bundle) : nullptr;
    CFMutableArrayRef preferences = CFArrayCreateMutableCopy(nullptr, 0, user_languages);
    if (development) {
        CFArrayAppendValue(preferences, development);
    }
    CFArrayRef result = CFBundleCopyLocalizationsForPreferences(available, preferences);
    CFRelease(preferences);
    if (available) {
        CFRelease(available);
    }
    return result;
}

__attribute__((constructor)) static void initialize_localizations(void) {
    CFStringRef key = CFSTR("AppleLanguages");
    CFArrayRef requested = CFPreferencesCopyAppValue(key, kCFPreferencesCurrentApplication);
    if (requested && (CFGetTypeID(requested) != CFArrayGetTypeID() || !CFArrayGetCount(requested))) {
        CFRelease(requested);
        requested = nullptr;
    }
    user_languages = requested ?: CFLocaleCopyPreferredLanguages();

    // CoreFoundation can cache the runner's main bundle before main(). Prime its language search list through
    // the volatile argument domain, then restore the user's language preferences for locale APIs.
    CFArrayRef selected = copy_main_languages();
    CFStringRef domain = CFSTR(ARGUMENT_DOMAIN);
    CFDictionaryRef saved = HOST(_CFXPreferencesCopyDictionaryForNamedVolatileSource)(domain) ?: empty_values();
    CFMutableDictionaryRef arguments = CFDictionaryCreateMutableCopy(nullptr, 0, saved);
    CFDictionarySetValue(arguments, key, selected);
    HOST(_CFXPreferencesReplaceValuesInNamedVolatileSource)(domain, arguments);
    _CFBundleSetDefaultLocalization(CFArrayGetValueAtIndex(selected, 0));
    _CFBundleFlushLanguageCachesAfterEUIDChange();
    CFRelease(CFBundleCopyPreferredLocalizationsFromArray(selected));

    if (requested) {
        CFDictionarySetValue(arguments, key, requested);
    }
    HOST(_CFXPreferencesReplaceValuesInNamedVolatileSource)(domain, requested ? arguments : saved);
    CFRelease(arguments);
    CFRelease(saved);
    CFRelease(selected);
}
