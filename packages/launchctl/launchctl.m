#import <Foundation/Foundation.h>

#include "swipterm.h"

#include <bootstrap.h>
#include <dirent.h>
#include <errno.h>
#include <getopt.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach_error.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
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

static int requires_root(const command *command) {
    fprintf(stderr, "This subcommand requires root privileges: %s\n", command->name);
    return EXIT_FAILURE;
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
        errno = 0;
        out->uid = strtoll(rest, &end, 10);
        if (errno || end == rest || out->uid < 0 || out->uid >= UINT32_MAX || (*end && *end != '/')) {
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
    NSError *error = nil;
    NSString *file = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
    NSData *data = [NSData dataWithContentsOfFile:file options:0 error:&error];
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
    if (argc == 2) {
        // A request about a domain creates it.
        return query("jobs", domain) ? 0 : fail("Bootstrap", errno);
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
    if (target.service) {
        if (argc > 2) {
            return usage(command);
        }
        int error = bootout(target, true);
        return error ? fail("Boot-out", error) : 0;
    }
    if (argc == 2) {
        return fail("Boot-out", UNSUPPORTED_ACTION);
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

// Returns the process, or 0 with errno.
static int64_t kickstart(target target, bool restart, bool suspended) {
    xpc_object_t request = create_request("kickstart", target);
    xpc_dictionary_set_bool(request, "kill", restart);
    xpc_dictionary_set_bool(request, "suspended", suspended);
    xpc_object_t reply = swipterm_launchd_request(request);
    int64_t pid = reply ? xpc_dictionary_get_int64(reply, "pid") : 0;
    if (reply && !pid) {
        errno = EIO;
    }
    return pid;
}

static int run_kickstart(const command *command, int argc, char **argv) {
    bool restart = false, print = false, suspended = false;
    for (int option; (option = getopt(argc, argv, "kps")) != -1;) {
        switch (option) {
        case 'k':
            restart = true;
            break;
        case 'p':
            print = true;
            break;
        case 's':
            suspended = true;
            break;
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
    int64_t pid = kickstart(target, restart, suspended);
    if (!pid) {
        return finish(target, "Kickstart", errno);
    }
    if (print) {
        printf("service spawned with pid: %lld\n", pid);
    }
    return 0;
}

static int run_attach(const command *command, int argc, char **argv) {
    bool restart = false, start = false;
    for (int option; (option = getopt(argc, argv, "ksx")) != -1;) {
        switch (option) {
        case 'k':
        // Without a trampoline, a suspended service is at its first instruction.
        case 'x':
            restart = true;
            break;
        case 's':
            start = true;
            break;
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
    xpc_object_t job = query("job", target);
    if (!job) {
        return finish(target, "Attach", errno);
    }
    int64_t pid = xpc_dictionary_get_int64(job, "pid");
    if (restart || (start && !pid)) {
        pid = kickstart(target, restart, true);
        if (!pid) {
            return finish(target, "Attach", errno);
        }
    } else if (!pid) {
        return fail("Attach", ESRCH);
    }
    execlp("lldb", "lldb", "-p", @(pid).stringValue.UTF8String, NULL);
    return fail("Attach", errno);
}

typedef NS_ENUM(int, DebugOption) {
    DebugProgram = 256,
    DebugSuspended,
    DebugGuardMalloc,
    DebugStackLogging,
    DebugNanoAllocator,
    DebugLibraries,
    DebugIntrospectionLibraries,
    DebugZombies,
    DebugInput,
    DebugOutput,
    DebugError,
    DebugEnvironment,
};

static int run_debug(const command *command, int argc, char **argv) {
    static const struct option options[] = {
        {"program", required_argument, NULL, DebugProgram},
        {"start-suspended", no_argument, NULL, DebugSuspended},
        {"guard-malloc", no_argument, NULL, DebugGuardMalloc},
        {"malloc-stack-logging", no_argument, NULL, DebugStackLogging},
        {"malloc-nano-allocator", no_argument, NULL, DebugNanoAllocator},
        {"debug-libraries", no_argument, NULL, DebugLibraries},
        {"introspection-libraries", no_argument, NULL, DebugIntrospectionLibraries},
        {"NSZombie", no_argument, NULL, DebugZombies},
        {"stdin", no_argument, NULL, DebugInput},
        {"stdout", no_argument, NULL, DebugOutput},
        {"stderr", no_argument, NULL, DebugError},
        {"environment", no_argument, NULL, DebugEnvironment},
        {},
    };
    if (geteuid()) {
        return requires_root(command);
    }
    target target;
    if (argc < 2) {
        return usage(command);
    }
    if (!parse_target(argv[1], &target) || !target.service) {
        return unrecognized_target(command);
    }
    xpc_object_t overrides = xpc_dictionary_create_empty(), environment = xpc_dictionary_create_empty();
    // The options follow the target.
    --argc, ++argv;
    for (int option; (option = getopt_long(argc, argv, "+", options, NULL)) != -1;) {
        switch (option) {
        case DebugProgram:
            xpc_dictionary_set_string(overrides, "Program", optarg);
            break;
        case DebugSuspended:
            xpc_dictionary_set_bool(overrides, "WaitForDebugger", true);
            break;
        case DebugGuardMalloc:
            xpc_dictionary_set_string(environment, "DYLD_INSERT_LIBRARIES", "/usr/lib/libgmalloc.dylib");
            break;
        case DebugStackLogging:
            xpc_dictionary_set_string(environment, "MallocStackLogging", "1");
            break;
        case DebugNanoAllocator:
            xpc_dictionary_set_string(environment, "MallocNanoZone", "1");
            break;
        case DebugLibraries:
            xpc_dictionary_set_string(environment, "DYLD_IMAGE_SUFFIX", "_debug");
            break;
        case DebugIntrospectionLibraries:
            xpc_dictionary_set_string(environment, "DYLD_LIBRARY_PATH", "/usr/lib/system/introspection");
            break;
        case DebugZombies:
            xpc_dictionary_set_string(environment, "NSZombieEnabled", "YES");
            break;
        case DebugInput:
        case DebugOutput:
        case DebugError: {
            static const char *const keys[] = {"StandardInPath", "StandardOutPath", "StandardErrorPath"};
            int descriptor = option - DebugInput;
            char resolved[PATH_MAX];
            const char *path = NULL;
            if (optind < argc && strncmp(argv[optind], "--", 2)) {
                const char *name = argv[optind++];
                if (descriptor != STDIN_FILENO) {
                    int file = open(name, O_RDWR | O_CREAT | O_NOCTTY, 0666);
                    if (file >= 0) {
                        close(file);
                    }
                }
                path = realpath(name, resolved);
                if (!path) {
                    return fail("Debug", errno);
                }
            } else if (!(path = ttyname(descriptor))) {
                return fail("Debug", errno);
            }
            xpc_dictionary_set_string(overrides, keys[descriptor], path);
            break;
        }
        case DebugEnvironment:
            for (; optind < argc && strncmp(argv[optind], "--", 2); ++optind) {
                char *value = strchr(argv[optind], '=');
                if (!value) {
                    return usage(command);
                }
                *value = '\0';
                xpc_dictionary_set_string(environment, argv[optind], value + 1);
            }
            break;
        default:
            return usage(command);
        }
    }
    if (optind < argc) {
        xpc_object_t arguments = xpc_array_create_empty();
        for (; optind < argc; ++optind) {
            xpc_array_set_string(arguments, XPC_ARRAY_APPEND, argv[optind]);
        }
        xpc_dictionary_set_value(overrides, "ProgramArguments", arguments);
    }
    if (xpc_dictionary_get_count(environment)) {
        xpc_dictionary_set_value(overrides, "EnvironmentVariables", environment);
    }
    xpc_object_t request = create_request("debug", target);
    xpc_dictionary_set_value(request, "overrides", overrides);
    return finish(target, "Debug", perform(request));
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
    if (!options || xpc_get_type(options) != XPC_TYPE_DICTIONARY) {
        return;
    }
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
    const char *program = xpc_dictionary_get_string(plist, "Program");
    if (!program && count) {
        program = xpc_array_get_string(arguments, 0);
    }
    print_indented(1, "program = %s\n", program ?: "(none)");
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
        print_indented(1, "immediate reason = %s\n", xpc_dictionary_get_string(job, "reason") ?: "(unknown)");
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
        int error = errno;
        fprintf(stderr, "Bad request.\n");
        return finish(domain, "Print", error);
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
    printf("%s\n",
           xpc_dictionary_get_int64(job, "pid") ? (xpc_dictionary_get_string(job, "reason") ?: "(unknown)") : "(not running)");
    return 0;
}

// MARK: - Legacy subcommands

static bool belongs_to_session(xpc_object_t plist, const char *session) {
    xpc_object_t types = xpc_dictionary_get_value(plist, "LimitLoadToSessionType");
    if (types && xpc_get_type(types) == XPC_TYPE_ARRAY) {
        for (size_t i = 0; i < xpc_array_get_count(types); ++i) {
            if (!strcmp(xpc_array_get_string(types, i) ?: "", session)) {
                return true;
            }
        }
        return false;
    }
    return !strcmp(types ? xpc_string_get_string_ptr(types) ?: "" : "Aqua", session);
}

static int run_load(const command *command, int argc, char **argv) {
    bool loading = !strcmp(command->name, "load");
    bool persistent = false, force = false;
    const char *session = NULL, *search = NULL;
    for (int option; (option = getopt(argc, argv, "wFS:D:")) != -1;) {
        switch (option) {
        case 'w':
            persistent = true;
            break;
        case 'F':
            force = true;
            break;
        case 'S':
            session = optarg;
            break;
        case 'D':
            search = optarg;
            break;
        default:
            return usage(command);
        }
    }
    char *folders[4] = {};
    if (search) {
        // Sessions have agents, and only users have agents of their own.
        const char *kind = session || geteuid() ? "LaunchAgents" : "LaunchDaemons";
        const struct {
            const char *name;
            NSString *library;
        } places[] = {
            {"system", @"/System/Library"},
            {"local", @"/Library"},
            {"user", [NSHomeDirectory() stringByAppendingPathComponent:@"Library"]},
        };
        size_t count = 0;
        bool matched = false;
        for (size_t i = 0; i < sizeof(places) / sizeof(*places); ++i) {
            bool agents = strcmp(places[i].name, "user") || !strcmp(kind, "LaunchAgents");
            if (agents && (!strcmp(search, places[i].name) || !strcmp(search, "all"))) {
                matched = true;
                const char *folder = [places[i].library stringByAppendingPathComponent:@(kind)].fileSystemRepresentation;
                struct stat info;
                if (stat(folder, &info) == 0 && S_ISDIR(info.st_mode)) {
                    folders[count++] = (char *)folder;
                }
            }
        }
        if (!matched) {
            return usage(command);
        }
    }
    if (optind == argc && !search) {
        return usage(command);
    }
    int (^use)(const char *, xpc_object_t) = ^(const char *path, xpc_object_t plist) {
        if (session && !belongs_to_session(plist, session)) {
            return 0;
        }
        target service = own_domain(xpc_dictionary_get_string(plist, "Label"));
        int error = persistent ? perform(create_request(loading ? "enable" : "disable", service)) : 0;
        return error ?: loading ? bootstrap(own_domain(NULL), path, plist, force) : bootout(service, true);
    };
    const char *action = loading ? "Load" : "Unload";
    each_plist(action, folders, use);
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
    } else if (type == XPC_TYPE_UINT64) {
        printf("%llu;\n", xpc_uint64_get_value(value));
    } else if (type == XPC_TYPE_DOUBLE) {
        printf("%f;\n", xpc_double_get_value(value));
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
    xpc_object_t demand = xpc_dictionary_get_value(plist, "OnDemand");
    bool on_demand = (!demand || xpc_get_type(demand) != XPC_TYPE_BOOL || xpc_bool_get_value(demand)) &&
                     (!alive || xpc_get_type(alive) != XPC_TYPE_BOOL || !xpc_bool_get_value(alive));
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
    print_value(1, "OnDemand", xpc_bool_create(on_demand));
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
    char *end;
    errno = 0;
    target domain = {.uid = strtoll(argv[1], &end, 10), .gui = true};
    int denied = errno || end == argv[1] || *end || domain.uid < 0 || domain.uid >= UINT32_MAX ||
                         (geteuid() && domain.uid != geteuid())
                     ? EPERM
                 : domain.uid && !query("jobs", domain) ? errno
                                                        : 0;
    if (denied) {
        fprintf(stderr, "Failed to get user context: %d: %s\n", denied, xpc_strerror(denied));
        return denied;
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
    const char *kind = argc == 3 ? argv[1] : "";
    bool posix = !strcmp(kind, "posix"), mach = !strcmp(kind, "mach"), bootstrap = !strcmp(kind, "bootstrap");
    int error = (int)strtol(argv[posix || mach || bootstrap ? 2 : 1], NULL, 0);
    if (mach) {
        printf("0x%x: %s\nsystem = 0x%x\nsubsystem = 0x%x\ncode = 0x%x\n", error, mach_error_string(error),
               err_get_system(error), err_get_sub(error), err_get_code(error));
        return 0;
    }
    printf("%d: %s\n", error,
           posix       ? strerror(error)
           : bootstrap ? bootstrap_strerror(error)
                       : xpc_strerror(error));
    return 0;
}

static int run_variant(const command *command, int argc, char **argv) {
    (void)command, (void)argc, (void)argv;
    printf("RELEASE\n");
    return 0;
}

// MARK: - Limits

static void print_limit(const char *name, xpc_object_t limit) {
    if (!limit || xpc_array_get_count(limit) < 2) {
        return;
    }
    printf("\t%-11s", name);
    for (size_t i = 0; i < 2; ++i) {
        rlim_t value = (rlim_t)xpc_array_get_int64(limit, i);
        printf(" %-14s", value == RLIM_INFINITY ? "unlimited" : @(value).stringValue.UTF8String);
    }
    printf("\n");
}

static bool parse_limit(const char *text, int64_t *value) {
    if (!strcmp(text, "unlimited")) {
        *value = (int64_t)RLIM_INFINITY;
        return true;
    }
    char *end;
    errno = 0;
    *value = strtoll(text, &end, 0);
    return !errno && end != text && !*end && *value >= 0;
}

static int run_limit(const command *command, int argc, char **argv) {
    static const char *const names[] = {"cpu",     "filesize", "data",    "stack",   "core",
                                        "rss",     "memlock",  "maxproc", "maxfiles"};
    enum { COUNT = sizeof(names) / sizeof(*names) };
    if (argc > 4) {
        return usage(command);
    }
    size_t selected = 0;
    while (argc > 1 && selected < COUNT && strcmp(names[selected], argv[1])) {
        ++selected;
    }
    if (selected == COUNT) {
        fprintf(stderr, "%s is not a valid limit name.\n", argv[1]);
        return usage(command);
    }
    xpc_object_t request = create_request("limits", (target){.uid = SYSTEM});
    if (argc > 2) {
        int64_t soft, hard;
        if (!parse_limit(argv[2], &soft) || !parse_limit(argv[argc - 1], &hard)) {
            return usage(command);
        }
        xpc_object_t limit = xpc_array_create_empty(), limits = xpc_dictionary_create_empty();
        xpc_array_set_int64(limit, XPC_ARRAY_APPEND, soft);
        xpc_array_set_int64(limit, XPC_ARRAY_APPEND, hard);
        xpc_dictionary_set_value(limits, argv[1], limit);
        xpc_dictionary_set_value(request, "limits", limits);
        int error = perform(request);
        if (error) {
            fprintf(stderr, "Could not set resource limits: %d: %s\n", error, xpc_strerror(error));
        }
        return error;
    }
    xpc_object_t reply = swipterm_launchd_request(request);
    if (!reply) {
        return fail("Limit", errno);
    }
    xpc_object_t limits = xpc_dictionary_get_dictionary(reply, "limits");
    for (size_t i = 0; i < COUNT; ++i) {
        if (argc == 1 || i == selected) {
            print_limit(names[i], xpc_dictionary_get_array(limits, names[i]));
        }
    }
    return 0;
}

static int run_config(const command *command, int argc, char **argv) {
    if (geteuid()) {
        return requires_root(command);
    }
    if (argc != 4) {
        return usage(command);
    }
    target domain;
    if (!strcmp(argv[1], "system")) {
        domain = (target){.uid = SYSTEM};
    } else if (!strcmp(argv[1], "user")) {
        // The configuration is the same for all users.
        domain = (target){.uid = 0};
    } else {
        return usage(command);
    }
    bool mask = !strcmp(argv[2], "umask");
    if (mask) {
        char *end;
        unsigned long value = strtoul(argv[3], &end, 8);
        if (end == argv[3] || *end || value > ACCESSPERMS) {
            return usage(command);
        }
    } else if (strcmp(argv[2], "path")) {
        return usage(command);
    }
    xpc_object_t request = create_request("config", domain);
    xpc_dictionary_set_string(request, "parameter", argv[2]);
    xpc_dictionary_set_string(request, "value", argv[3]);
    int error = perform(request);
    if (error) {
        return fail("Configuration", error);
    }
    printf("Configuration applied. You must reboot for changes to take effect.\n");
    return 0;
}

// MARK: - Embedded property lists

typedef struct {
    uint64_t offset;
    uint64_t size;
} range;

static bool contains(NSData *file, uint64_t offset, uint64_t size) {
    return offset <= file.length && size <= file.length - offset;
}

// Finds the image for this architecture, or the first one.
static bool find_image(NSData *file, range *image) {
    *image = (range){.size = file.length};
    const struct fat_header *fat = file.bytes;
    if (!contains(file, 0, sizeof(*fat)) ||
        (OSSwapBigToHostInt32(fat->magic) != FAT_MAGIC && OSSwapBigToHostInt32(fat->magic) != FAT_MAGIC_64)) {
        return true;
    }
    bool wide = OSSwapBigToHostInt32(fat->magic) == FAT_MAGIC_64, found = false;
    size_t size = wide ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
    for (uint32_t i = 0; i < OSSwapBigToHostInt32(fat->nfat_arch); ++i) {
        uint64_t position = sizeof(*fat) + (uint64_t)i * size;
        if (!contains(file, position, size)) {
            break;
        }
        const void *entry = (const char *)file.bytes + position;
        const struct fat_arch *arch = entry;
        const struct fat_arch_64 *arch64 = entry;
        range slice = {
            .offset = wide ? OSSwapBigToHostInt64(arch64->offset) : OSSwapBigToHostInt32(arch->offset),
            .size = wide ? OSSwapBigToHostInt64(arch64->size) : OSSwapBigToHostInt32(arch->size),
        };
        bool native = OSSwapBigToHostInt32((uint32_t)arch->cputype) == CPU_TYPE_ARM64;
        if (contains(file, slice.offset, slice.size) && (!found || native)) {
            *image = slice;
            found = true;
            if (native) {
                break;
            }
        }
    }
    return found;
}

static NSData *find_section(NSData *image, bool wide, const char *segment, const char *section) {
    if (strlen(segment) > 16 || strlen(section) > 16) {
        return nil;
    }
    const struct mach_header *header = image.bytes;
    uint64_t offset = wide ? sizeof(struct mach_header_64) : sizeof(*header);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const struct load_command *command = (const void *)((const char *)image.bytes + offset);
        if (!contains(image, offset, sizeof(*command)) || command->cmdsize < sizeof(*command) ||
            !contains(image, offset, command->cmdsize)) {
            break;
        }
        size_t fixed = wide ? sizeof(struct segment_command_64) : sizeof(struct segment_command);
        size_t size = wide ? sizeof(struct section_64) : sizeof(struct section);
        if (command->cmd == (wide ? LC_SEGMENT_64 : LC_SEGMENT) && command->cmdsize >= fixed) {
            uint32_t count = wide ? ((const struct segment_command_64 *)command)->nsects
                                  : ((const struct segment_command *)command)->nsects;
            for (uint32_t j = 0; j < count && fixed + (uint64_t)(j + 1) * size <= command->cmdsize; ++j) {
                const void *entry = (const char *)command + fixed + j * size;
                const struct section *narrow = entry;
                const struct section_64 *found = entry;
                if (strncmp(narrow->segname, segment, sizeof(narrow->segname)) ||
                    strncmp(narrow->sectname, section, sizeof(narrow->sectname))) {
                    continue;
                }
                range content = {
                    .offset = wide ? found->offset : narrow->offset,
                    .size = wide ? found->size : narrow->size,
                };
                return contains(image, content.offset, content.size)
                           ? [image subdataWithRange:NSMakeRange(content.offset, content.size)]
                           : nil;
            }
        }
        offset += command->cmdsize;
    }
    return nil;
}

static int run_plist(const command *command, int argc, char **argv) {
    char *segment = "__TEXT", *section = "__info_plist";
    if (argc != 2 && argc != 3) {
        return usage(command);
    }
    if (argc == 3) {
        section = argv[1];
        segment = strsep(&section, ",");
        if (!section) {
            return usage(command);
        }
    }
    int descriptor = open(argv[argc - 1], O_RDONLY);
    if (descriptor < 0) {
        fprintf(stderr, "open(): %d: %s\n", errno, strerror(errno));
        return 0;
    }
    struct stat info;
    if (fstat(descriptor, &info) != 0 || !S_ISREG(info.st_mode)) {
        close(descriptor);
        fprintf(stderr, "mmap(): %d: %s\n", EINVAL, strerror(EINVAL));
        return 0;
    }
    NSError *readError = nil;
    NSData *file = [[[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES]
        readDataToEndOfFileAndReturnError:&readError];
    if (!file) {
        fprintf(stderr, "File is not a valid Mach-O or fat file.\n");
        return 0;
    }
    range slice;
    NSData *image = find_image(file, &slice) ? [file subdataWithRange:NSMakeRange(slice.offset, slice.size)] : nil;
    const struct mach_header *header = image.bytes;
    bool wide = image.length >= sizeof(struct mach_header_64) && header->magic == MH_MAGIC_64;
    if (!wide && (image.length < sizeof(*header) || header->magic != MH_MAGIC)) {
        fprintf(stderr, "File is not a valid Mach-O or fat file.\n");
        return 0;
    }
    NSData *data = find_section(image, wide, segment, section);
    xpc_object_t plist = data ? xpc_create_from_plist(data.bytes, data.length) : nil;
    if (!plist) {
        fprintf(stderr, "%s-bit Mach-O does not have a %s,%s or is invalid.\n\n", wide ? "64" : "32", segment, section);
        return 0;
    }
    print_value(0, NULL, plist);
    return 0;
}

static int run_help(const command *command, int argc, char **argv);

static const command commands[] = {
    {"bootstrap", run_bootstrap, "<domain-target> [service-path, service-path2, ...]", "Loads services into a domain."},
    {"bootout", run_bootout, "<domain-target> [service-path1, service-path2, ...] | <service-target>",
     "Removes a service from a domain."},
    {"enable", run_enable, "<service-target>", "Enables an existing service."},
    {"disable", run_enable, "<service-target>", "Disables an existing service."},
    {"kickstart", run_kickstart, "[-kps] <service-target>", "Forces an existing service to start."},
    {"attach", run_attach, "[-k] [-s] [-x] <service-target>", "Attaches the debugger to a service."},
    {"debug", run_debug,
     "<service-target> [--program <program-path>] [--start-suspended] [--guard-malloc] [--malloc-stack-logging] "
     "[--malloc-nano-allocator] [--debug-libraries] [--introspection-libraries] [--NSZombie] [--stdin [path]] "
     "[--stdout [path]] [--stderr [path]] [--environment VARIABLE0=value0 VARIABLE1=value1 ...] -- "
     "[argv0 argv1 ...]",
     "Configures the next invocation of a service for debugging."},
    {"kill", run_kill, "<signal-number|signal-name> <service-target>", "Sends a signal to the service instance."},
    {"blame", run_blame, "<service-target>", "Prints the reason a service is running."},
    {"print", run_print, "<domain-target> | <service-target>", "Prints a description of a domain or service."},
    {"print-disabled", run_print_disabled, "<domain-specifier>", "Prints which services are disabled."},
    {"plist", run_plist, "[segment,section] <path>",
     "Prints a property list embedded in a binary (targets the Info.plist by default)."},
    {"limit", run_limit, "[<limit-name> [<both-limits> | <soft-limit> <hard-limit>]",
     "Reads or modifies the resource limits of services."},
    {"config", run_config, "<system|user> <parameter> <value>", "Modifies persistent configuration of domains."},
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
    {"variant", run_variant, "", "Prints the launchd variant."},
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
