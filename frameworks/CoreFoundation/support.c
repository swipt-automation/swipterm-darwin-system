#include "corefoundation.h"

#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// CoreFoundation caches the name for its log prefix separately from libSystem's getprogname().
const char **_CFGetProgname(void);

__attribute__((constructor)) static void process_init(void) {
    typeof(&_CFGetProgname) progname = HOST(_CFGetProgname);
    if (progname != nullptr) {
        *progname() = getprogname();
    }
}

// MARK: - Paths

static bool c_string(CFStringRef string, char buffer[PATH_MAX]) {
    return string != nullptr && CFStringGetFileSystemRepresentation(string, buffer, PATH_MAX);
}

CFStringRef host_string(CFStringRef path, bool follow) {
    char guest[PATH_MAX], host[PATH_MAX];
    if (!c_string(path, guest)) {
        return nullptr;
    }
    const char *translated = host_cpath(guest, follow, host);
    if (translated == nullptr) {
        return nullptr;
    }
    return strcmp(guest, translated) == 0 ? CFRetain(path)
                                          : CFStringCreateWithFileSystemRepresentation(nullptr, translated);
}

CFStringRef guest_string(CFStringRef host) {
    char path[PATH_MAX], guest[PATH_MAX];
    if (!c_string(host, path) || path[0] != '/') {
        return host == nullptr ? nullptr : CFRetain(host);
    }
    swipterm_path_to_guest(path, guest);
    if (strcmp(path, guest) == 0) {
        return CFRetain(host);
    }
    return CFStringCreateWithFileSystemRepresentation(nullptr, guest);
}

CFURLRef host_url(const char *path, bool directory) {
    char host[PATH_MAX];
    const char *translated = host_cpath(path, true, host);
    if (translated == nullptr) {
        return nullptr;
    }
    return HOST(CFURLCreateFromFileSystemRepresentation)(nullptr, (const UInt8 *)translated,
                                                         (CFIndex)strlen(translated), directory);
}

bool in_container(const char *host) {
    char guest[PATH_MAX];
    return swipterm_path_to_guest(host, guest);
}

// MARK: - Users

static bool current_home(const struct passwd *entry, char home[PATH_MAX]) {
    const char *fixed = getenv("CFFIXED_USER_HOME");
    if (fixed != nullptr && fixed[0] == '/') {
        return strlcpy(home, fixed, PATH_MAX) < PATH_MAX;
    }
    if (entry == nullptr) {
        entry = getpwuid(geteuid());
    }
    if (entry != nullptr && entry->pw_dir != nullptr && entry->pw_dir[0] != '\0') {
        return strlcpy(home, entry->pw_dir, PATH_MAX) < PATH_MAX;
    }
    const char *variable = getenv("HOME");
    return variable != nullptr && variable[0] != '\0' && strlcpy(home, variable, PATH_MAX) < PATH_MAX;
}

bool guest_home(char home[PATH_MAX]) {
    return current_home(nullptr, home);
}

bool user_home(const char *name, char home[PATH_MAX]) {
    struct passwd *current = name == nullptr ? nullptr : getpwuid(geteuid());
    if (name == nullptr || (current != nullptr && current->pw_name != nullptr && strcmp(name, current->pw_name) == 0)) {
        return current_home(current, home);
    }
    struct passwd *entry = getpwnam(name);
    return entry != nullptr && entry->pw_dir != nullptr && strlcpy(home, entry->pw_dir, PATH_MAX) < PATH_MAX;
}

EXPORT CFURLRef CFCopyHomeDirectoryURL(void) {
    char home[PATH_MAX];
    return guest_home(home) ? host_url(home, true) : nullptr;
}

EXPORT CFURLRef CFCopyHomeDirectoryURLForUser(CFStringRef name) {
    char user[256], home[PATH_MAX];
    if (name != nullptr && !CFStringGetCString(name, user, sizeof(user), kCFStringEncodingUTF8)) {
        return nullptr;
    }
    return user_home(name == nullptr ? nullptr : user, home) ? host_url(home, true) : nullptr;
}
