#import "store.h"
#include <errno.h>
#include <grp.h>
#include <pwd.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>

extern char **environ;

static NSString *const systemDatabase = @"/var/db/auth.db";

static NSString *authorizationDatabase(void) {
    return geteuid() ? [storeDirectory(false) stringByAppendingPathComponent:@"authorization.plist"] : systemDatabase;
}

static NSDictionary *ruleFor(NSString *name) {
    NSDictionary *rule = decodeStore(storeRead(systemDatabase))[name];
    if (rule) {
        return rule;
    }
    if ([name isEqual:@kAuthorizationRightExecute] || [name hasPrefix:@"system."] || [name hasPrefix:@"com.apple."]) {
        return @{@"class" : @"rule", @"rule" : @kAuthorizationRuleAuthenticateAsAdmin};
    }
    return geteuid() ? decodeStore(storeRead(authorizationDatabase()))[name] : nil;
}

SEC OSStatus AuthorizationRightGet(const char *name, CFDictionaryRef *out) {
    NSDictionary *rule = ruleFor(@(name));
    if (!rule) {
        return errAuthorizationDenied;
    }
    if (out) {
        *out = CopyRef(CFDictionaryRef, rule);
    }
    return 0;
}

static OSStatus updateRight(AuthorizationRef auth, NSString *name, NSDictionary *rule) {
    if (!auth) {
        return errAuthorizationInvalidRef;
    }
    if (!name.length || [name hasSuffix:@"."] || [name isEqual:@kAuthorizationRightExecute]) {
        return errAuthorizationDenied;
    }
    if (geteuid() && ([name hasPrefix:@"system."] || [name hasPrefix:@"com.apple."] ||
                      decodeStore(storeRead(systemDatabase))[name])) {
        return errAuthorizationDenied;
    }
    NSString *database = authorizationDatabase();
    return storeLocked(database, ^OSStatus {
        NSMutableDictionary *rules = decodeStore(storeRead(database)) ?: [NSMutableDictionary dictionary];
        if (!rule && !rules[name]) {
            return errAuthorizationDenied;
        }
        rules[name] = rule;
        OSStatus status = storeWrite(database, encodeStore(rules));
        if (!status && !geteuid() && chmod(database.fileSystemRepresentation, 0644)) {
            return errAuthorizationInternal;
        }
        return status;
    });
}

SEC OSStatus AuthorizationRightSet(AuthorizationRef auth, const char *name, CFTypeRef definition,
                                   CFStringRef description, CFBundleRef bundle, CFStringRef table) {
    NSMutableDictionary *rule;
    if (CFGetTypeID(definition) == CFDictionaryGetTypeID()) {
        rule = [Obj(definition) mutableCopy];
    } else if (CFGetTypeID(definition) == CFStringGetTypeID()) {
        rule = [@{@"class" : @"rule", @"rule" : Obj(definition)} mutableCopy];
    } else {
        return errAuthorizationInvalidSet;
    }
    if (description) {
        rule[@"comment"] = bundle
                               ? CFBridgingRelease(CFBundleCopyLocalizedString(bundle, description, description, table))
                               : Obj(description);
    }
    return updateRight(auth, @(name), rule);
}

SEC OSStatus AuthorizationRightRemove(AuthorizationRef auth, const char *name) {
    return updateRight(auth, @(name), nil);
}

static OSStatus runTool(char *const argv[], NSData *input, FILE **communication, bool waitForExit) {
    int sockets[2] = {-1, -1};
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) {
        return errAuthorizationInternal;
    }
    int error = 0;
    if (input || communication) {
        error = socketpair(AF_UNIX, SOCK_STREAM, 0, sockets);
        if (!error) {
            error = posix_spawn_file_actions_addclose(&actions, sockets[0]);
        }
        if (!error) {
            error = posix_spawn_file_actions_adddup2(&actions, sockets[1], STDIN_FILENO);
        }
        if (!error && communication) {
            error = posix_spawn_file_actions_adddup2(&actions, sockets[1], STDOUT_FILENO);
        }
        if (!error) {
            error = posix_spawn_file_actions_addclose(&actions, sockets[1]);
        }
    }
    pid_t pid;
    if (!error) {
        error = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    }
    posix_spawn_file_actions_destroy(&actions);
    if (sockets[1] >= 0) {
        close(sockets[1]);
    }
    if (error) {
        if (sockets[0] >= 0) {
            close(sockets[0]);
        }
        return errAuthorizationToolExecuteFailure;
    }
    if (!waitForExit) {
        if (communication) {
            *communication = fdopen(sockets[0], "r+");
            if (!*communication) {
                close(sockets[0]);
                return errAuthorizationToolEnvironmentError;
            }
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        });
        return 0;
    }
    if (input) {
        int on = 1;
        setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
        if (write(sockets[0], input.bytes, input.length) == (ssize_t)input.length) {
            (void)write(sockets[0], "\n", 1);
        }
        close(sockets[0]);
    }
    int exitStatus;
    while (waitpid(pid, &exitStatus, 0) < 0) {
        if (errno != EINTR) {
            return errAuthorizationInternal;
        }
    }
    return WIFEXITED(exitStatus) && !WEXITSTATUS(exitStatus) ? 0 : errAuthorizationDenied;
}

static OSStatus authenticate(const AuthorizationEnvironment *environment, AuthorizationFlags flags) {
    if (!geteuid()) {
        return 0;
    }
    NSData *input;
    if (environment) {
        for (UInt32 i = 0; i < environment->count; i++) {
            AuthorizationItem field = environment->items[i];
            if (!strcmp(field.name, kAuthorizationEnvironmentUsername)) {
                struct passwd *pw = getpwuid(geteuid());
                if (!pw || strlen(pw->pw_name) != field.valueLength ||
                    memcmp(field.value, pw->pw_name, field.valueLength)) {
                    return errAuthorizationDenied;
                }
            }
            if (!strcmp(field.name, kAuthorizationEnvironmentPassword)) {
                input = [NSData dataWithBytes:field.value length:field.valueLength];
            }
        }
    }
    bool prompt = flags & kAuthorizationFlagInteractionAllowed;
    char *args[] = {"/usr/bin/sudo", "-v", input ? "-S" : prompt ? NULL : "-n", NULL};
    OSStatus status = runTool(args, input, NULL, true);
    return status && !prompt && !input ? errAuthorizationInteractionNotAllowed : status;
}

static OSStatus checkRule(NSString *name, const AuthorizationEnvironment *env, AuthorizationFlags flags, int depth) {
    if (depth > 16) {
        return errAuthorizationDenied;
    }
    NSDictionary *definition = ruleFor(name);
    NSString *kind = definition[@"class"];
    if ([kind isEqual:@"allow"]) {
        return 0;
    }
    if ([kind isEqual:@"deny"]) {
        return errAuthorizationDenied;
    }
    id rule = definition[@"rule"];
    if ([rule isKindOfClass:NSArray.class]) {
        NSUInteger needed = [definition[@"k-of-n"] unsignedIntegerValue] ?: [rule count];
        for (id child in rule) {
            if (!checkRule(child, env, flags, depth + 1) && --needed == 0) {
                return 0;
            }
        }
        return errAuthorizationDenied;
    }
    if ([rule isEqual:@"allow"]) {
        return 0;
    }
    if ([rule isEqual:@"deny"]) {
        return errAuthorizationDenied;
    }
    if ([rule isEqual:@"is-admin"]) {
        struct group *group = getgrnam("admin");
        gid_t groups[NGROUPS_MAX];
        int count = getgroups(NGROUPS_MAX, groups);
        if (!geteuid()) {
            return 0;
        }
        for (int i = 0; group && i < count; i++) {
            if (groups[i] == group->gr_gid) {
                return 0;
            }
        }
        return errAuthorizationDenied;
    }
    if (rule && ![rule isEqual:@kAuthorizationRuleAuthenticateAsAdmin] &&
        ![rule isEqual:@kAuthorizationRuleAuthenticateAsSessionUser]) {
        return checkRule(rule, env, flags, depth + 1);
    }
    return authenticate(env, flags);
}

SEC OSStatus AuthorizationFreeItemSet(AuthorizationItemSet *set) {
    for (UInt32 i = 0; i < set->count; i++) {
        free((void *)set->items[i].name);
        free(set->items[i].value);
    }
    free(set->items);
    free(set);
    return 0;
}

SEC OSStatus AuthorizationCopyRights(AuthorizationRef auth, const AuthorizationRights *rights,
                                     const AuthorizationEnvironment *environment, AuthorizationFlags flags,
                                     AuthorizationRights **out) {
    if (!auth) {
        return errAuthorizationInvalidRef;
    }
    if (out) {
        *out = NULL;
    }
    if (!rights->count || !rights->items) {
        return errAuthorizationInvalidSet;
    }
    AuthorizationRights *result = calloc(1, sizeof(*result));
    if (!result) {
        return errAuthorizationInternal;
    }
    result->items = calloc(rights->count, sizeof(*result->items));
    if (!result->items) {
        free(result);
        return errAuthorizationInternal;
    }
    NSMutableDictionary *session = Obj(auth);
    OSStatus status = 0;
    @synchronized(session) {
        for (UInt32 i = 0; i < rights->count; i++) {
            AuthorizationItem item = rights->items[i];
            NSString *name = @(item.name);
            NSDate *until = session[@"grants"][name];
            status = 0;
            if (until.timeIntervalSinceNow <= 0) {
                status = flags & kAuthorizationFlagExtendRights ? checkRule(name, environment, flags, 0)
                                                                : errAuthorizationDenied;
                if (status) {
                    if (flags & kAuthorizationFlagPartialRights) {
                        continue;
                    }
                    break;
                }
                session[@"grants"][name] = [NSDate dateWithTimeIntervalSinceNow:300];
            }
            item.name = strdup(item.name);
            if (item.valueLength) {
                void *value = malloc(item.valueLength);
                if (!value) {
                    free((void *)item.name);
                    status = errAuthorizationInternal;
                    break;
                }
                item.value = memcpy(value, item.value, item.valueLength);
            } else {
                item.value = NULL;
            }
            result->items[result->count++] = item;
        }
    }
    if ((flags & kAuthorizationFlagPartialRights) && result->count) {
        status = 0;
    }
    if (!status && out) {
        *out = result;
    } else {
        AuthorizationFreeItemSet(result);
    }
    return status;
}

SEC OSStatus AuthorizationCreate(const AuthorizationRights *rights, const AuthorizationEnvironment *environment,
                                 AuthorizationFlags flags, AuthorizationRef *out) {
    NSMutableDictionary *state = [@{@"grants" : [NSMutableDictionary dictionary]} mutableCopy];
    AuthorizationRef ref = Ref(AuthorizationRef, state);
    OSStatus status = rights && rights->count ? AuthorizationCopyRights(ref, rights, environment, flags, NULL) : 0;
    if (out) {
        *out = status ? NULL : CopyRef(AuthorizationRef, state);
    }
    return status;
}

static NSString *externalPath(const AuthorizationExternalForm *form) {
    NSData *token = [NSData dataWithBytes:form length:sizeof(*form)];
    return [storeDirectory(false) stringByAppendingFormat:@"/.authorization-%@", digestString(token)];
}

SEC OSStatus AuthorizationMakeExternalForm(AuthorizationRef auth, AuthorizationExternalForm *form) {
    arc4random_buf(form, sizeof(*form));
    NSString *path = externalPath(form);
    NSMutableDictionary *session = Obj(auth);
    session[@"expires"] = [NSDate dateWithTimeIntervalSinceNow:300];
    session[@"external"] = path;
    return storeWrite(path, encodeStore(session)) ? errAuthorizationExternalizeNotAllowed : 0;
}

SEC OSStatus AuthorizationCreateFromExternalForm(const AuthorizationExternalForm *form, AuthorizationRef *out) {
    NSString *path = externalPath(form);
    NSMutableDictionary *session = decodeStore(storeRead(path));
    if (!session || ![session[@"external"] isEqual:path] || ![session[@"expires"] isKindOfClass:NSDate.class] ||
        ![session[@"grants"] isKindOfClass:NSMutableDictionary.class]) {
        return errAuthorizationInvalidRef;
    }
    if ([session[@"expires"] timeIntervalSinceNow] <= 0) {
        unlink(path.fileSystemRepresentation);
        return errAuthorizationInvalidRef;
    }
    *out = CopyRef(AuthorizationRef, session);
    return 0;
}

SEC OSStatus AuthorizationFree(AuthorizationRef auth, AuthorizationFlags flags) {
    if (!auth) {
        return errAuthorizationInvalidRef;
    }
    NSDictionary *session = CFBridgingRelease(auth);
    if ((flags & kAuthorizationFlagDestroyRights) && session[@"external"]) {
        unlink([session[@"external"] fileSystemRepresentation]);
    }
    return 0;
}

SEC OSStatus AuthorizationExecuteWithPrivileges(AuthorizationRef auth, const char *tool, AuthorizationFlags flags,
                                                char *const arguments[], FILE **pipe) {
    if (flags) {
        return errAuthorizationInvalidFlags;
    }
    if (tool[0] != '/') {
        return errAuthorizationToolExecuteFailure;
    }
    AuthorizationItem right = {kAuthorizationRightExecute, 0, NULL, 0};
    AuthorizationRights rights = {1, &right};
    OSStatus status = AuthorizationCopyRights(
        auth, &rights, NULL, kAuthorizationFlagExtendRights | kAuthorizationFlagInteractionAllowed, NULL);
    if (status) {
        return status;
    }
    size_t count = 0;
    if (arguments) {
        while (arguments[count]) {
            count++;
        }
    }
    char **argv = calloc(count + 5, sizeof(char *));
    if (!argv) {
        return errAuthorizationInternal;
    }
    argv[0] = "/usr/bin/sudo";
    argv[1] = "-n";
    argv[2] = "--";
    argv[3] = (char *)tool;
    if (count) {
        memcpy(argv + 4, arguments, count * sizeof(char *));
    }
    status = runTool(argv, nil, pipe, false);
    free(argv);
    return status;
}
