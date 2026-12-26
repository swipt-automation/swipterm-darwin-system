#import <Foundation/Foundation.h>

#include "swipterm.h"

#include <dirent.h>
#include <errno.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sysexits.h>
#include <unistd.h>

extern const char *xpc_strerror(int error);
extern xpc_object_t xpc_create_from_plist(const void *bytes, size_t length) XPC_RETURNS_RETAINED;

// Error numbers of launchd.
enum {
    NO_DOMAIN = 112,
    NO_SERVICE = 113,
    UNSUPPORTED_ACTION = 125,
    MULTIPLE_ERRORS = 133,
};

enum { SYSTEM = -1 };

typedef struct {
    int64_t uid;
    bool gui;
    // The service within the domain, or NULL.
    const char *service;
} target;

typedef struct command {
    const char *name;
    int (*run)(const struct command *command, int argc, char **argv);
    const char *arguments;
    const char *summary;
} command;

static const command commands[];

static int usage(const command *command) {
    fprintf(stderr, "Usage: launchctl %s %s\n", command->name, command->arguments);
    return EX_USAGE;
}

static int unrecognized_target(const command *command) {
    fprintf(stderr, "Unrecognized target specifier.\n");
    int status = usage(command);
    fprintf(stderr, "<service-target> takes a form of <domain-target>/<service-id>.\n"
                    "Please refer to `man launchctl` for explanation of the <domain-target> specifiers.\n");
    return status;
}

// MARK: - Requests

static bool parse_target(const char *specifier, target *out) {
    *out = (target){.uid = SYSTEM};
    size_t length = strcspn(specifier, "/");
    const char *rest = specifier + length + (specifier[length] == '/');
    if (length != strlen("system") || strncmp(specifier, "system", length)) {
        out->gui = length == strlen("gui") && !strncmp(specifier, "gui", length);
        if (!out->gui && (length != strlen("user") || strncmp(specifier, "user", length))) {
            return false;
        }
        char *end;
        out->uid = strtoll(rest, &end, 10);
        if (end == rest || out->uid < 0 || (*end && *end != '/')) {
            return false;
        }
        rest = end + (*end == '/');
    }
    out->service = *rest ? rest : NULL;
    return true;
}

// The domain that subcommands without a target use.
static target own_domain(const char *service) {
    uid_t uid = geteuid();
    return (target){.uid = uid ? (int64_t)uid : SYSTEM, .gui = uid != 0, .service = service};
}

static NSString *domain_name(target target) {
    return target.uid == SYSTEM ? @"system"
                                : [NSString stringWithFormat:@"%s/%lld", target.gui ? "gui" : "user", target.uid];
}

static NSString *domain_title(target target) {
    return target.uid == SYSTEM ? @"domain for system"
           : target.gui         ? [NSString stringWithFormat:@"domain for user gui: %lld", target.uid]
                                : [NSString stringWithFormat:@"domain for uid: %lld", target.uid];
}

static xpc_object_t create_request(const char *verb, target target) {
    xpc_object_t request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "launchd", verb);
    xpc_dictionary_set_int64(request, "domain", target.uid);
    if (target.service) {
        xpc_dictionary_set_string(request, "label", target.service);
    }
    return request;
}

static xpc_object_t query(const char *verb, target target) {
    return swipterm_launchd_request(create_request(verb, target));
}

static int perform(xpc_object_t request) {
    return swipterm_launchd_request(request) ? 0 : errno;
}

static int fail(const char *action, int error) {
    fprintf(stderr, "%s failed: %d: %s\n", action, error, xpc_strerror(error));
    return error;
}

static int not_found(target target, int error) {
    if (error == NO_DOMAIN) {
        fprintf(stderr, "Could not find %s\n", domain_title(target).UTF8String);
    } else if (error == NO_SERVICE) {
        fprintf(stderr, "Could not find service \"%s\" in %s\n", target.service, domain_title(target).UTF8String);
    } else {
        return 0;
    }
    return error;
}

// Reports the error of a request for one service.
static int finish(target target, const char *action, int error) {
    return error ? not_found(target, error) ?: fail(action, error) : 0;
}

// MARK: - Property lists

static xpc_object_t read_plist(const char *path) {
    NSError *error;
    NSData *data = [NSData dataWithContentsOfFile:@(path) options:0 error:&error];
    if (!data) {
        NSError *cause = error.userInfo[NSUnderlyingErrorKey];
        errno = [cause.domain isEqual:NSPOSIXErrorDomain] ? (int)cause.code : EIO;
        return nil;
    }
    xpc_object_t plist = xpc_create_from_plist(data.bytes, data.length);
    if (!plist || xpc_get_type(plist) != XPC_TYPE_DICTIONARY || !xpc_dictionary_get_string(plist, "Label")) {
        errno = EINVAL;
        return nil;
    }
    return plist;
}

// Calls `use` with every property list that the paths name, which may be directories of them.
static int each_plist(const char *action, char **paths, int (^use)(const char *path, xpc_object_t plist)) {
    int result = 0;
    int failures = 0;
    for (; *paths; ++paths) {
        NSMutableArray<NSString *> *files = [NSMutableArray array];
        char resolved[PATH_MAX];
        NSString *path = realpath(*paths, resolved) ? @(resolved) : @(*paths);
        struct stat info;
        if (stat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)) {
            for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil]) {
                if ([name.pathExtension isEqual:@"plist"]) {
                    [files addObject:[path stringByAppendingPathComponent:name]];
                }
            }
        } else {
            [files addObject:path];
        }
        for (NSString *file in files) {
            xpc_object_t plist = read_plist(file.fileSystemRepresentation);
            int error = plist ? use(file.fileSystemRepresentation, plist) : errno;
            if (error) {
                if (files.count > 1 || paths[1] || failures) {
                    fprintf(stderr, "%s: ", file.fileSystemRepresentation);
                }
                result = fail(action, error);
                ++failures;
            }
        }
    }
    return failures > 1 ? MULTIPLE_ERRORS : result;
}

static int bootstrap(target domain, const char *path, xpc_object_t plist, bool force) {
    xpc_object_t request = create_request("bootstrap", domain);
    xpc_dictionary_set_value(request, "definition", plist);
    xpc_dictionary_set_bool(request, "force", force);
    if (path) {
        xpc_dictionary_set_string(request, "path", path);
    }
    int error = perform(request);
    return error == EEXIST ? EALREADY : error;
}

static int bootout(target target, bool wait) {
    xpc_object_t request = create_request("bootout", target);
    xpc_dictionary_set_bool(request, "wait", wait);
    int error = perform(request);
    return error == NO_SERVICE ? ESRCH : error;
}

// MARK: - Services

static int run_bootstrap(const command *command, int argc, char **argv) {
    target domain;
    if (argc < 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &domain) || domain.service) {
        return unrecognized_target(command);
    }
    return each_plist("Bootstrap", argv + 2,
                      ^(const char *path, xpc_object_t plist) { return bootstrap(domain, path, plist, false); });
}

static int run_bootout(const command *command, int argc, char **argv) {
    target target;
    if (argc < 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &target)) {
        return unrecognized_target(command);
    }
    if (target.service || argc == 2) {
        int error = target.service ? bootout(target, true) : UNSUPPORTED_ACTION;
        return error ? fail("Boot-out", error) : 0;
    }
    return each_plist("Boot-out", argv + 2, ^(const char *path, xpc_object_t plist) {
        (void)path;
        __typeof__(target) service = target;
        service.service = xpc_dictionary_get_string(plist, "Label");
        return bootout(service, true);
    });
}

static int run_enable(const command *command, int argc, char **argv) {
    target target;
    if (argc != 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &target) || !target.service) {
        return unrecognized_target(command);
    }
    int error = perform(create_request(command->name, target));
    return finish(target, !strcmp(command->name, "enable") ? "Enable" : "Disable", error);
}

static int run_kickstart(const command *command, int argc, char **argv) {
    bool restart = false, print = false;
    for (int option; (option = getopt(argc, argv, "kps")) != -1;) {
        switch (option) {
        case 'k':
            restart = true;
            break;
        case 'p':
            print = true;
            break;
        case 's':
            return fail("Kickstart", ENOTSUP);
        default:
            return usage(command);
        }
    }
    target target;
    if (argc - optind != 1) {
        return usage(command);
    }
    if (!parse_target(argv[optind], &target) || !target.service) {
        return unrecognized_target(command);
    }
    xpc_object_t request = create_request("kickstart", target);
    xpc_dictionary_set_bool(request, "kill", restart);
    xpc_object_t reply = swipterm_launchd_request(request);
    int64_t pid = reply ? xpc_dictionary_get_int64(reply, "pid") : 0;
    if (!pid) {
        return finish(target, "Kickstart", reply ? EIO : errno);
    }
    if (print) {
        printf("service spawned with pid: %lld\n", pid);
    }
    return 0;
}

static int signal_number(const char *name) {
    char *end;
    long number = strtol(name, &end, 10);
    if (end != name && !*end) {
        return number > 0 && number < NSIG ? (int)number : 0;
    }
    name += strncasecmp(name, "SIG", 3) ? 0 : 3;
    for (int i = 1; i < NSIG; ++i) {
        if (!strcasecmp(sys_signame[i], name)) {
            return i;
        }
    }
    return 0;
}

static int run_kill(const command *command, int argc, char **argv) {
    target target;
    if (argc != 3) {
        return usage(command);
    }
    int number = signal_number(argv[1]);
    if (!number) {
        fprintf(stderr, "Invalid signal.\n");
        return usage(command);
    }
    if (!parse_target(argv[2], &target) || !target.service) {
        return unrecognized_target(command);
    }
    xpc_object_t request = create_request("kill", target);
    xpc_dictionary_set_int64(request, "signal", number);
    int error = perform(request);
    if (error == ESRCH) {
        fprintf(stderr, "No process to signal.\n");
        return error;
    }
    return finish(target, "Kill", error);
}

// MARK: - Descriptions

static void print_indented(int level, const char *format, ...) __printflike(2, 3);

static void print_indented(int level, const char *format, ...) {
    for (int i = 0; i < level; ++i) {
        putchar('\t');
    }
    va_list arguments;
    va_start(arguments, format);
    vprintf(format, arguments);
    va_end(arguments);
}

static const char *exit_description(int status) {
    static char description[64];
    static const char *const names[] = {"USAGE",       "DATAERR",  "NOINPUT",  "NOUSER", "NOHOST",
                                        "UNAVAILABLE", "SOFTWARE", "OSERR",    "OSFILE", "CANTCREAT",
                                        "IOERR",       "TEMPFAIL", "PROTOCOL", "NOPERM", "CONFIG"};
    if (WIFSIGNALED(status)) {
        snprintf(description, sizeof(description), "%d: %s", -WTERMSIG(status), strsignal(WTERMSIG(status)));
    } else if (WEXITSTATUS(status) >= EX__BASE && WEXITSTATUS(status) <= EX__MAX) {
        snprintf(description, sizeof(description), "%d: EX_%s", WEXITSTATUS(status),
                 names[WEXITSTATUS(status) - EX__BASE]);
    } else {
        snprintf(description, sizeof(description), "%d", WEXITSTATUS(status));
    }
    return description;
}

static void print_environment(int level, const char *title, xpc_object_t environment, const char *label) {
    if (!label && (!environment || !xpc_dictionary_get_count(environment))) {
        return;
    }
    print_indented(level, "%s = {\n", title);
    if (environment) {
        xpc_dictionary_apply(environment, ^bool(const char *key, xpc_object_t value) {
            if (xpc_get_type(value) == XPC_TYPE_STRING) {
                print_indented(level + 1, "%s => %s\n", key, xpc_string_get_string_ptr(value));
            }
            return true;
        });
    }
    if (label) {
        print_indented(level + 1, "XPC_SERVICE_NAME => %s\n", label);
    }
    print_indented(level, "}\n\n");
}

static void print_socket(const char *name, xpc_object_t options) {
    print_indented(2, "\"%s\" = {\n", name);
    print_indented(3, "type = %s\n", xpc_dictionary_get_string(options, "SockType") ?: "stream");

    static const struct {
        const char *key;
        const char *title;
    } fields[] = {
        {"SockNodeName", "node name"},
        {"SockServiceName", "service name"},
        {"SockPathName", "path"},
        {"SecureSocketWithKey", "secure key"},
    };

    for (size_t i = 0; i < sizeof(fields) / sizeof(*fields); ++i) {
        xpc_object_t value = xpc_dictionary_get_value(options, fields[i].key);
        if (value && xpc_get_type(value) == XPC_TYPE_STRING) {
            print_indented(3, "%s = %s\n", fields[i].title, xpc_string_get_string_ptr(value));
        } else if (value) {
            print_indented(3, "%s = %lld\n", fields[i].title, xpc_int64_get_value(value));
        }
    }
    print_indented(2, "}\n");
}

static void print_field(xpc_object_t plist, const char *key, const char *title) {
    const char *value = xpc_dictionary_get_string(plist, key);
    if (value) {
        print_indented(1, "%s = %s\n", title, value);
    }
}

static void print_service(target target, xpc_object_t job) {
    xpc_object_t plist = xpc_dictionary_get_dictionary(job, "definition");
    int64_t pid = xpc_dictionary_get_int64(job, "pid");
    const char *path = xpc_dictionary_get_string(job, "path");
    printf("%s/%s = {\n", domain_name(target).UTF8String, target.service);
    print_indented(1, "active count = %d\n", pid ? 1 : 0);
    print_indented(1, "path = %s\n", path ?: "(submitted by a process)");
    print_indented(1, "type = %s\n", !path ? "Submitted" : target.uid == SYSTEM ? "LaunchDaemon" : "LaunchAgent");
    const char *manager = xpc_dictionary_get_string(job, "manager");
    if (manager) {
        print_indented(1, "managed_by = %s\n", manager);
    }
    print_indented(1, "state = %s\n\n", pid ? "running" : "not running");

    xpc_object_t arguments = xpc_dictionary_get_array(plist, "ProgramArguments");
    size_t count = arguments ? xpc_array_get_count(arguments) : 0;
    print_indented(1, "program = %s\n",
                   xpc_dictionary_get_string(plist, "Program") ?: xpc_array_get_string(arguments, 0));
    if (count) {
        print_indented(1, "arguments = {\n");
        for (size_t i = 0; i < count; ++i) {
            print_indented(2, "%s\n", xpc_array_get_string(arguments, i));
        }
        print_indented(1, "}\n\n");
    }
    print_field(plist, "WorkingDirectory", "working directory");
    print_field(plist, "StandardInPath", "stdin path");
    print_field(plist, "StandardOutPath", "stdout path");
    print_field(plist, "StandardErrorPath", "stderr path");
    print_environment(1, "inherited environment", xpc_dictionary_get_dictionary(job, "environment"), NULL);
    print_indented(1, "default environment = {\n\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin\n\t}\n\n");
    print_environment(1, "environment", xpc_dictionary_get_dictionary(plist, "EnvironmentVariables"), target.service);

    print_indented(1, "domain = %s\n", domain_name(target).UTF8String);
    print_field(plist, "UserName", "username");
    print_field(plist, "GroupName", "group");
    print_indented(1, "minimum runtime = %lld\n", xpc_dictionary_get_int64(job, "throttle"));
    print_indented(1, "exit timeout = %lld\n", xpc_dictionary_get_int64(job, "timeout"));
    print_indented(1, "runs = %lld\n", xpc_dictionary_get_int64(job, "runs"));
    if (pid) {
        print_indented(1, "pid = %lld\n", pid);
        print_indented(1, "immediate reason = %s\n", xpc_dictionary_get_string(job, "reason"));
    }
    bool exited = xpc_dictionary_get_value(job, "status") != nil;
    int status = (int)xpc_dictionary_get_int64(job, "status");
    print_indented(1, "last exit code = %s\n", exited ? exit_description(status) : "(never exited)");

    int64_t interval = xpc_dictionary_get_int64(plist, "StartInterval");
    if (interval) {
        print_indented(1, "run interval = %lld seconds\n", interval);
    }
    xpc_object_t endpoints = xpc_dictionary_get_dictionary(plist, "MachServices");
    if (endpoints) {
        print_indented(0, "\n\tendpoints = {\n");
        xpc_dictionary_apply(endpoints, ^bool(const char *name, xpc_object_t value) {
            (void)value;
            print_indented(2, "\"%s\"\n", name);
            return true;
        });
        print_indented(1, "}\n");
    }
    xpc_object_t sockets = xpc_dictionary_get_dictionary(plist, "Sockets");
    if (sockets) {
        print_indented(0, "\n\tsockets = {\n");
        xpc_dictionary_apply(sockets, ^bool(const char *name, xpc_object_t value) {
            if (xpc_get_type(value) == XPC_TYPE_ARRAY) {
                for (size_t i = 0; i < xpc_array_get_count(value); ++i) {
                    print_socket(name, xpc_array_get_value(value, i));
                }
            } else {
                print_socket(name, value);
            }
            return true;
        });
        print_indented(1, "}\n");
    }
    printf("}\n");
}

static void print_disabled(xpc_object_t disabled) {
    print_indented(1, "disabled services = {\n");
    xpc_dictionary_apply(disabled, ^bool(const char *label, xpc_object_t value) {
        print_indented(2, "\"%s\" => %s\n", label, xpc_bool_get_value(value) ? "disabled" : "enabled");
        return true;
    });
    print_indented(1, "}\n");
}

static NSString *exit_code(xpc_object_t job, NSString *unknown) {
    if (!xpc_dictionary_get_value(job, "status")) {
        return unknown;
    }
    int status = (int)xpc_dictionary_get_int64(job, "status");
    return @(WIFSIGNALED(status) ? -WTERMSIG(status) : WEXITSTATUS(status)).stringValue;
}

static int print_domain(target domain) {
    xpc_object_t reply = query("jobs", domain);
    if (!reply) {
        fprintf(stderr, "Bad request.\n");
        return finish(domain, "Print", errno);
    }
    xpc_object_t jobs = xpc_dictionary_get_array(reply, "jobs");
    size_t count = xpc_array_get_count(jobs);
    int active = 0;
    for (size_t i = 0; i < count; ++i) {
        active += xpc_dictionary_get_int64(xpc_array_get_value(jobs, i), "pid") != 0;
    }
    printf("%s = {\n", domain_name(domain).UTF8String);
    print_indented(1, "type = %s\n", domain.uid == SYSTEM ? "system" : domain.gui ? "login" : "user");
    print_indented(1, "service count = %zu\n", count);
    print_indented(1, "active service count = %d\n\n", active);
    xpc_object_t environment = query("environment", domain);
    if (environment) {
        print_environment(1, "environment", xpc_dictionary_get_dictionary(environment, "environment"), NULL);
    }
    print_indented(1, "services = {\n");
    for (size_t i = 0; i < count; ++i) {
        xpc_object_t job = xpc_array_get_value(jobs, i);
        print_indented(2, "%8lld %6s \t%s\n", xpc_dictionary_get_int64(job, "pid"), exit_code(job, @"-").UTF8String,
                       xpc_dictionary_get_string(job, "label"));
    }
    print_indented(1, "}\n\n");
    xpc_object_t disabled = query("disabled", domain);
    if (disabled) {
        print_disabled(xpc_dictionary_get_dictionary(disabled, "disabled"));
    }
    printf("}\n");
    return 0;
}

static int run_print(const command *command, int argc, char **argv) {
    target target;
    if (argc != 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &target)) {
        return unrecognized_target(command);
    }
    if (!target.service) {
        return print_domain(target);
    }
    xpc_object_t job = query("job", target);
    if (!job) {
        int error = errno;
        fprintf(stderr, "Bad request.\n");
        return finish(target, "Print", error);
    }
    print_service(target, job);
    return 0;
}

static int run_print_disabled(const command *command, int argc, char **argv) {
    target target;
    if (argc != 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &target) || target.service) {
        return unrecognized_target(command);
    }
    xpc_object_t reply = query("disabled", target);
    if (!reply) {
        return finish(target, "Print", errno);
    }
    print_disabled(xpc_dictionary_get_dictionary(reply, "disabled"));
    return 0;
}

static int run_blame(const command *command, int argc, char **argv) {
    target target;
    if (argc != 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &target) || !target.service) {
        return unrecognized_target(command);
    }
    xpc_object_t job = query("job", target);
    if (!job) {
        return finish(target, "Blame", errno);
    }
    printf("%s\n", xpc_dictionary_get_int64(job, "pid") ? xpc_dictionary_get_string(job, "reason") : "(not running)");
    return 0;
}

// MARK: - Legacy subcommands

static int run_load(const command *command, int argc, char **argv) {
    bool loading = !strcmp(command->name, "load");
    bool persistent = false, force = false;
    NSString *folder = nil;
    for (int option; (option = getopt(argc, argv, "wFS:D:")) != -1;) {
        switch (option) {
        case 'w':
            persistent = true;
            break;
        case 'F':
            force = true;
            break;
        case 'S':
            break;
        case 'D': {
            NSString *kind = geteuid() ? @"LaunchAgents" : @"LaunchDaemons";
            NSString *library = !strcmp(optarg, "system")  ? @"/System/Library"
                                : !strcmp(optarg, "local") ? @"/Library"
                                : !strcmp(optarg, "user")
                                    ? [NSHomeDirectory() stringByAppendingPathComponent:@"Library"]
                                    : nil;
            if (!library) {
                return usage(command);
            }
            folder = [library stringByAppendingPathComponent:kind];
            break;
        }
        default:
            return usage(command);
        }
    }
    char *folders[] = {(char *)folder.fileSystemRepresentation, NULL};
    if (optind == argc && !folder) {
        return usage(command);
    }
    int (^use)(const char *, xpc_object_t) = ^(const char *path, xpc_object_t plist) {
        target service = own_domain(xpc_dictionary_get_string(plist, "Label"));
        int error = persistent ? perform(create_request(loading ? "enable" : "disable", service)) : 0;
        return error ?: loading ? bootstrap(own_domain(NULL), path, plist, force) : bootout(service, true);
    };
    const char *action = loading ? "Load" : "Unload";
    if (folder) {
        each_plist(action, folders, use);
    }
    each_plist(action, argv + optind, use);
    // Failures do not change the status of these two.
    return 0;
}

static void print_value(int level, const char *key, xpc_object_t value) {
    if (key) {
        print_indented(level, "\"%s\" = ", key);
    } else {
        print_indented(level, "%s", "");
    }
    xpc_type_t type = xpc_get_type(value);
    if (type == XPC_TYPE_STRING) {
        printf("\"%s\";\n", xpc_string_get_string_ptr(value));
    } else if (type == XPC_TYPE_BOOL) {
        printf("%s;\n", xpc_bool_get_value(value) ? "true" : "false");
    } else if (type == XPC_TYPE_INT64) {
        printf("%lld;\n", xpc_int64_get_value(value));
    } else if (type == XPC_TYPE_ARRAY) {
        printf("(\n");
        for (size_t i = 0; i < xpc_array_get_count(value); ++i) {
            print_value(level + 1, NULL, xpc_array_get_value(value, i));
        }
        print_indented(level, ");\n");
    } else if (type == XPC_TYPE_DICTIONARY) {
        printf("{\n");
        xpc_dictionary_apply(value, ^bool(const char *name, xpc_object_t item) {
            print_value(level + 1, name, item);
            return true;
        });
        print_indented(level, "};\n");
    } else {
        printf("...;\n");
    }
}

static int list_service(const char *label) {
    xpc_object_t job = query("job", own_domain(label));
    if (!job) {
        fprintf(stderr, "Could not find service \"%s\" in domain for port\n", label);
        return NO_SERVICE;
    }
    xpc_object_t plist = xpc_dictionary_get_dictionary(job, "definition");
    xpc_object_t alive = xpc_dictionary_get_value(plist, "KeepAlive");
    printf("{\n");
    static const char *const before[] = {"StandardOutPath", "StandardErrorPath", "LimitLoadToSessionType",
                                         "MachServices"};
    static const char *const after[] = {"Program", "ProgramArguments"};
    for (size_t i = 0; i < sizeof(before) / sizeof(*before); ++i) {
        xpc_object_t value = xpc_dictionary_get_value(plist, before[i]);
        if (value) {
            print_value(1, before[i], value);
        }
    }
    print_value(1, "Label", xpc_string_create(label));
    print_value(1, "OnDemand",
                xpc_bool_create(!alive || xpc_get_type(alive) != XPC_TYPE_BOOL || !xpc_bool_get_value(alive)));
    print_value(1, "LastExitStatus", xpc_int64_create(xpc_dictionary_get_int64(job, "status")));
    xpc_object_t pid = xpc_dictionary_get_value(job, "pid");
    if (pid) {
        print_value(1, "PID", pid);
    }
    for (size_t i = 0; i < sizeof(after) / sizeof(*after); ++i) {
        xpc_object_t value = xpc_dictionary_get_value(plist, after[i]);
        if (value) {
            print_value(1, after[i], value);
        }
    }
    printf("};\n");
    return 0;
}

static int run_list(const command *command, int argc, char **argv) {
    (void)command;
    if (argc > 1) {
        return list_service(argv[1]);
    }
    xpc_object_t reply = query("jobs", own_domain(NULL));
    if (!reply) {
        return fail("List", errno);
    }
    xpc_object_t jobs = xpc_dictionary_get_array(reply, "jobs");
    printf("PID\tStatus\tLabel\n");
    for (size_t i = 0; i < xpc_array_get_count(jobs); ++i) {
        xpc_object_t job = xpc_array_get_value(jobs, i);
        int64_t pid = xpc_dictionary_get_int64(job, "pid");
        printf("%s\t%s\t%s\n", pid ? @(pid).stringValue.UTF8String : "-", exit_code(job, @"0").UTF8String,
               xpc_dictionary_get_string(job, "label"));
    }
    return 0;
}

static int run_start(const command *command, int argc, char **argv) {
    if (argc != 2) {
        return usage(command);
    }
    int error = perform(create_request(!strcmp(command->name, "start") ? "kickstart" : "stop", own_domain(argv[1])));
    return error == NO_SERVICE ? ESRCH : error;
}

static int run_remove(const command *command, int argc, char **argv) {
    return argc == 2 ? bootout(own_domain(argv[1]), false) : usage(command);
}

static int run_submit(const command *command, int argc, char **argv) {
    const char *label = NULL;
    xpc_object_t plist = xpc_dictionary_create_empty();
    for (int option; (option = getopt(argc, argv, "l:p:o:e:")) != -1;) {
        switch (option) {
        case 'l':
            label = optarg;
            break;
        case 'p':
            xpc_dictionary_set_string(plist, "Program", optarg);
            break;
        case 'o':
            xpc_dictionary_set_string(plist, "StandardOutPath", optarg);
            break;
        case 'e':
            xpc_dictionary_set_string(plist, "StandardErrorPath", optarg);
            break;
        default:
            return usage(command);
        }
    }
    if (!label || optind == argc) {
        return usage(command);
    }
    xpc_object_t arguments = xpc_array_create_empty();
    for (; optind < argc; ++optind) {
        xpc_array_set_string(arguments, XPC_ARRAY_APPEND, argv[optind]);
    }
    xpc_dictionary_set_string(plist, "Label", label);
    xpc_dictionary_set_value(plist, "ProgramArguments", arguments);
    xpc_dictionary_set_bool(plist, "KeepAlive", true);
    int error = bootstrap(own_domain(NULL), NULL, plist, false);
    return error ? fail("Submit", error) : 0;
}

// MARK: - Environment

static int run_setenv(const command *command, int argc, char **argv) {
    bool set = !strcmp(command->name, "setenv");
    if (argc < 2 || (set && argc % 2 == 0)) {
        return usage(command);
    }
    xpc_object_t variables = xpc_dictionary_create_empty();
    for (int i = 1; i < argc; i += set ? 2 : 1) {
        xpc_dictionary_set_value(variables, argv[i], set ? xpc_string_create(argv[i + 1]) : xpc_null_create());
    }
    xpc_object_t request = create_request("setenv", own_domain(NULL));
    xpc_dictionary_set_value(request, "variables", variables);
    int error = perform(request);
    return error ? fail(set ? "Set-environment" : "Unset-environment", error) : 0;
}

static int run_getenv(const command *command, int argc, char **argv) {
    if (argc != 2) {
        return usage(command);
    }
    xpc_object_t reply = query("environment", own_domain(NULL));
    if (!reply) {
        return fail("Get-environment", errno);
    }
    const char *value = xpc_dictionary_get_string(xpc_dictionary_get_dictionary(reply, "environment"), argv[1]);
    if (value) {
        printf("%s\n", value);
    }
    return 0;
}

static int run_asuser(const command *command, int argc, char **argv) {
    if (argc < 3) {
        return usage(command);
    }
    execvp(argv[2], argv + 2);
    int error = errno;
    fprintf(stderr, "Could not execute %s: %s\n", argv[2], strerror(error));
    return error;
}

static int run_managername(const command *command, int argc, char **argv) {
    (void)command, (void)argc, (void)argv;
    printf("%s\n", geteuid() ? "Aqua" : "System");
    return 0;
}

static int run_manageruid(const command *command, int argc, char **argv) {
    (void)command, (void)argc, (void)argv;
    printf("%u\n", geteuid());
    return 0;
}

static int run_managerpid(const command *command, int argc, char **argv) {
    (void)command, (void)argc, (void)argv;
    printf("1\n");
    return 0;
}

static int run_error(const command *command, int argc, char **argv) {
    if (argc != 2 && argc != 3) {
        return usage(command);
    }
    int error = (int)strtol(argv[argc - 1], NULL, 0);
    printf("%d: %s\n", error, xpc_strerror(error));
    return 0;
}

static int run_help(const command *command, int argc, char **argv);

static const command commands[] = {
    {"bootstrap", run_bootstrap, "<domain-target> [service-path, service-path2, ...]", "Loads services into a domain."},
    {"bootout", run_bootout, "<domain-target> [service-path1, service-path2, ...] | <service-target>",
     "Removes a service from a domain."},
    {"enable", run_enable, "<service-target>", "Enables an existing service."},
    {"disable", run_enable, "<service-target>", "Disables an existing service."},
    {"kickstart", run_kickstart, "[-kp] <service-target>", "Forces an existing service to start."},
    {"kill", run_kill, "<signal-number|signal-name> <service-target>", "Sends a signal to the service instance."},
    {"blame", run_blame, "<service-target>", "Prints the reason a service is running."},
    {"print", run_print, "<domain-target> | <service-target>", "Prints a description of a domain or service."},
    {"print-disabled", run_print_disabled, "<domain-specifier>", "Prints which services are disabled."},
    {"load", run_load, "[-wF] [-S <session>] [-D <domain>] <service-path, service-path2, ...>",
     "Loads services from property lists."},
    {"unload", run_load, "[-wF] [-S <session>] [-D <domain>] <service-path, service-path2, ...>",
     "Unloads the services of property lists."},
    {"remove", run_remove, "<service-name>", "Unloads the specified service name."},
    {"list", run_list, "[service-name]", "Lists information about services."},
    {"start", run_start, "<service-name>", "Starts the specified service."},
    {"stop", run_start, "<service-name>", "Stops the specified service if it is running."},
    {"setenv", run_setenv, "<<key> <value>, ...>", "Sets environment variables for all services within the domain."},
    {"unsetenv", run_setenv, "<key, ...>", "Unsets environment variables for all services within the domain."},
    {"getenv", run_getenv, "<key>", "Gets the value of an environment variable from within launchd."},
    {"asuser", run_asuser, "<uid> <program> [...]", "Executes a program in the context of a given user."},
    {"submit", run_submit,
     "-l <label> [-p <program>] [-o <stdout-path>] [-e <stderr-path>] -- <command> [arg0, arg1, ...]",
     "Submits a job from the command line."},
    {"managerpid", run_managerpid, "", "Prints the process identifier of the launchd that manages this domain."},
    {"manageruid", run_manageruid, "", "Prints the user identifier of the current domain."},
    {"managername", run_managername, "", "Prints the name of the current domain."},
    {"error", run_error, "[posix|mach|bootstrap] <code>", "Prints a description of an error."},
    {"help", run_help, "[subcommand]", "Prints the usage for a given subcommand."},
};

static void print_commands(FILE *output) {
    fprintf(output, "Usage: launchctl <subcommand> ... | help [subcommand]\n\nSubcommands:\n");
    for (size_t i = 0; i < sizeof(commands) / sizeof(*commands); ++i) {
        fprintf(output, "\t%-15s %s\n", commands[i].name, commands[i].summary);
    }
}

static const command *find_command(const char *name) {
    for (size_t i = 0; i < sizeof(commands) / sizeof(*commands); ++i) {
        if (!strcmp(commands[i].name, name)) {
            return &commands[i];
        }
    }
    return NULL;
}

static int run_help(const command *command, int argc, char **argv) {
    (void)command;
    const struct command *subject = argc > 1 ? find_command(argv[1]) : NULL;
    if (subject) {
        printf("Usage: launchctl %s %s\n", subject->name, subject->arguments);
    } else {
        print_commands(stdout);
    }
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const command *command = argc > 1 ? find_command(argv[1]) : NULL;
        if (!command) {
            if (argc > 1) {
                fprintf(stderr, "Unrecognized subcommand: %s\n", argv[1]);
            }
            print_commands(stderr);
            return EXIT_FAILURE;
        }
        return command->run(command, argc - 1, argv + 1);
    }
}
