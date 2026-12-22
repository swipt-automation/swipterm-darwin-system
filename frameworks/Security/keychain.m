#import "store.h"
#include <errno.h>
#include <openssl/evp.h>
#include <openssl/crypto.h>
#include <readpassphrase.h>
#include <stdatomic.h>
#include <sys/stat.h>

static _Atomic SecPreferencesDomain currentDomain;
static _Atomic bool interactive = true;
static NSMutableDictionary *callbacks;

SEC CFTypeID SecKeychainGetTypeID(void) {
    return CFStringGetTypeID();
}

SEC OSStatus SecKeychainSetUserInteractionAllowed(Boolean state) {
    interactive = state;
    return 0;
}

SEC OSStatus SecKeychainGetUserInteractionAllowed(Boolean *state) {
    *state = interactive;
    return 0;
}

NSData *readPassword(const char *prompt) {
    if (!interactive) {
        return nil;
    }
    char buffer[4096];
    if (!readpassphrase(prompt, buffer, sizeof(buffer), RPP_REQUIRE_TTY)) {
        return nil;
    }
    NSData *password = [NSData dataWithBytes:buffer length:strlen(buffer)];
    OPENSSL_cleanse(buffer, sizeof(buffer));
    return password;
}

SEC OSStatus SecKeychainAddCallback(SecKeychainCallback callback, SecKeychainEventMask mask, void *context) {
    @synchronized(NSProcessInfo.class) {
        if (!callbacks) {
            callbacks = [NSMutableDictionary dictionary];
        }
        callbacks[[NSValue valueWithPointer:callback]] = ^(SecKeychainEvent event, SecKeychainCallbackInfo *info) {
            if (mask & (1u << event)) {
                callback(event, info, context);
            }
        };
    }
    return 0;
}

SEC OSStatus SecKeychainRemoveCallback(SecKeychainCallback callback) {
    @synchronized(NSProcessInfo.class) {
        [callbacks removeObjectForKey:[NSValue valueWithPointer:callback]];
    }
    return 0;
}

void keychainEvent(SecKeychainEvent event, NSString *path, NSDictionary *item) {
    NSArray *listeners;
    @synchronized(NSProcessInfo.class) {
        listeners = callbacks.allValues;
    }
    SecKeychainCallbackInfo info = {1, Ref(SecKeychainItemRef, item), Ref(SecKeychainRef, path), getpid()};
    for (void (^listener)(SecKeychainEvent, SecKeychainCallbackInfo *) in listeners) {
        listener(event, &info);
    }
}

static NSData *deriveKey(NSData *password, NSData *salt) {
    if (!password || password.length > INT_MAX || salt.length != 16) {
        return nil;
    }
    NSMutableData *key = [NSMutableData dataWithLength:32];
    return PKCS5_PBKDF2_HMAC(password.bytes ?: "", (int)password.length, salt.bytes, (int)salt.length, 600000,
                             EVP_sha256(), 32, key.mutableBytes)
               ? key
               : nil;
}

static NSData *cryptDatabase(bool encrypt, NSData *key, NSData *nonce, NSData *data, NSData *salt) {
    if (key.length != 32 || nonce.length != 12 || !data || salt.length != 16) {
        return nil;
    }
    EVP_AEAD_CTX *ctx = EVP_AEAD_CTX_new();
    if (!ctx || !EVP_AEAD_CTX_init(ctx, EVP_aead_aes_256_gcm(), key.bytes, key.length, 16, NULL)) {
        EVP_AEAD_CTX_free(ctx);
        return nil;
    }
    NSMutableData *result = [NSMutableData dataWithLength:data.length + 16];
    size_t length = 0;
    int ok = (encrypt ? EVP_AEAD_CTX_seal : EVP_AEAD_CTX_open)(ctx, result.mutableBytes, &length, result.length,
                                                               nonce.bytes, nonce.length, data.bytes, data.length,
                                                               salt.bytes, salt.length);
    EVP_AEAD_CTX_free(ctx);
    result.length = length;
    return ok ? result : nil;
}

static NSString *sessionPath(NSData *salt) {
    if (![salt isKindOfClass:NSData.class] || salt.length != 16) {
        return nil;
    }
    NSString *directory = [storeDirectory(false) stringByAppendingPathComponent:@".sessions"];
    if (!directory || (mkdir(directory.fileSystemRepresentation, 0700) && errno != EEXIST)) {
        return nil;
    }
    struct stat st;
    if (lstat(directory.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() ||
        (st.st_mode & 0077)) {
        return nil;
    }
    return [directory stringByAppendingPathComponent:digestString(salt)];
}

static OSStatus saveDatabase(NSString *path, NSDictionary *db, NSData *key, NSData *salt) {
    NSData *nonce = randomBytes(12);
    NSData *payload = cryptDatabase(true, key, nonce, encodeStore(db), salt);
    if (!payload) {
        return errSecInternalComponent;
    }
    return storeWrite(path, encodeStore(@{@"version" : @1, @"salt" : salt, @"nonce" : nonce, @"payload" : payload}));
}

static OSStatus cacheKey(NSData *key, NSData *salt, NSDictionary *db) {
    NSMutableDictionary *session = [@{@"key" : key} mutableCopy];
    if ([db[@"timed"] boolValue]) {
        session[@"expires"] = [NSDate dateWithTimeIntervalSinceNow:[db[@"interval"] doubleValue]];
    }
    if ([db[@"sleep"] boolValue]) {
        session[@"sleepOffset"] = @(clock_gettime_nsec_np(CLOCK_MONOTONIC) - clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    }
    return storeWrite(sessionPath(salt), encodeStore(session));
}

static OSStatus createDatabase(NSString *path, NSData *password, id access) {
    NSData *salt = randomBytes(16);
    NSData *key = deriveKey(password, salt);
    if (!key) {
        return errSecParam;
    }
    NSDictionary *db = @{@"items" : @{}, @"interval" : @(INT_MAX), @"access" : access ?: itemAccess(path, nil)};
    OSStatus status = saveDatabase(path, db, key, salt);
    if (!status) {
        status = cacheKey(key, salt, db);
        if (status) {
            unlink(path.fileSystemRepresentation);
        }
    }
    return status;
}

static OSStatus transaction(NSString *path, NSData *password, bool write, NSData *replacement,
                            OSStatus (^body)(NSMutableDictionary *db)) {
    return storeLocked(path, ^OSStatus {
        NSDictionary *header = decodeStore(storeRead(path));
        if (!header) {
            return errSecNoSuchKeychain;
        }
        NSData *salt = header[@"salt"];
        if (![salt isKindOfClass:NSData.class] || salt.length != 16 || ![header[@"nonce"] isKindOfClass:NSData.class] ||
            ![header[@"payload"] isKindOfClass:NSData.class]) {
            return errSecInvalidKeychain;
        }
        NSString *session = sessionPath(salt);
        NSDictionary *state = decodeStore(storeRead(session));
        NSData *key;
        if (password) {
            key = deriveKey(password, salt);
        } else {
            NSNumber *sleep = state[@"sleepOffset"];
            if ((state[@"expires"] && [state[@"expires"] timeIntervalSinceNow] <= 0) ||
                (sleep && clock_gettime_nsec_np(CLOCK_MONOTONIC) - clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >
                              sleep.unsignedLongLongValue + NSEC_PER_SEC)) {
                unlink(session.fileSystemRepresentation);
                return errSecInteractionNotAllowed;
            }
            key = state[@"key"];
            if (!key) {
                return errSecInteractionNotAllowed;
            }
        }
        NSMutableDictionary *db = decodeStore(cryptDatabase(false, key, header[@"nonce"], header[@"payload"], salt));
        if (!db || !itemAuthorized(db)) {
            return errSecAuthFailed;
        }
        OSStatus status = body ? body(db) : 0;
        if (status) {
            return status;
        }
        if (replacement) {
            salt = randomBytes(16);
            key = deriveKey(replacement, salt);
        }
        if (write) {
            status = saveDatabase(path, db, key, salt);
        }
        if (!status && (password || write || state[@"expires"])) {
            status = cacheKey(key, salt, db);
        }
        if (!status && replacement) {
            unlink(session.fileSystemRepresentation);
        }
        return status;
    });
}

OSStatus keychainRead(NSString *path, bool write, OSStatus (^body)(NSMutableDictionary *db)) {
    if (!path) {
        return errSecNoDefaultKeychain;
    }
    return transaction(path, nil, write, nil, body);
}

static NSString *preferencesPath(SecPreferencesDomain domain) {
    return [storeDirectory(domain == kSecPreferencesDomainSystem || domain == kSecPreferencesDomainCommon)
        stringByAppendingFormat:@"/preferences-%u.plist", (unsigned)domain];
}

static NSDictionary *preferences(SecPreferencesDomain domain) {
    NSString *path = preferencesPath(domain);
    NSDictionary *saved = decodeStore(storeRead(path));
    if (saved || !path) {
        return saved;
    }
    bool user = domain == kSecPreferencesDomainUser;
    if (!user && domain != kSecPreferencesDomainSystem) {
        return @{};
    }
    NSString *login = [path.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:user ? @"login.keychain-db" : @"System.keychain"];
    if (access(login.fileSystemRepresentation, F_OK) && (user || !geteuid())) {
        OSStatus status = storeLocked(login, ^OSStatus {
            if (!access(login.fileSystemRepresentation, F_OK)) {
                return 0;
            }
            return createDatabase(login, NSData.data, nil);
        });
        if (status) {
            return nil;
        }
    }
    return @{@"default" : login, @"login" : login, @"search" : @[ login ]};
}

static OSStatus updatePreferences(SecPreferencesDomain domain, void (^edit)(NSMutableDictionary *)) {
    if (domain > kSecPreferencesDomainDynamic) {
        return errSecParam;
    }
    if ((domain == kSecPreferencesDomainSystem || domain == kSecPreferencesDomainCommon) && geteuid()) {
        return errSecAuthFailed;
    }
    NSString *path = preferencesPath(domain);
    return storeLocked(path, ^OSStatus {
        NSMutableDictionary *prefs = [preferences(domain) mutableCopy];
        if (!prefs) {
            return errSecIO;
        }
        edit(prefs);
        return storeWrite(path, encodeStore(prefs));
    });
}

NSString *keychainPath(SecKeychainRef ref) {
    if (!ref) {
        return preferences(currentDomain)[@"default"];
    }
    return [Obj(ref) isKindOfClass:NSString.class] ? Obj(ref) : nil;
}

NSArray *keychains(CFTypeRef refs) {
    if (!refs) {
        return preferences(currentDomain)[@"search"] ?: @[];
    }
    if (CFGetTypeID(refs) == CFArrayGetTypeID()) {
        return Obj(refs);
    }
    return @[ Obj(refs) ];
}

static NSString *resolveName(const char *name) {
    if (!name || !*name) {
        return nil;
    }
    NSString *path = @(name);
    if (path.isAbsolutePath) {
        return path;
    }
    if (![path containsString:@"/"]) {
        return [storeDirectory(false) stringByAppendingPathComponent:path];
    }
    char cwd[PATH_MAX];
    return getcwd(cwd, sizeof(cwd)) ? [@(cwd) stringByAppendingPathComponent:path] : nil;
}

SEC OSStatus SecKeychainOpen(const char *name, SecKeychainRef *result) {
    NSString *path = resolveName(name);
    if (!path) {
        return errSecParam;
    }
    if (access(path.fileSystemRepresentation, F_OK) && [path hasSuffix:@".keychain"]) {
        path = [path stringByAppendingString:@"-db"];
    }
    if (access(path.fileSystemRepresentation, F_OK)) {
        return errSecNoSuchKeychain;
    }
    *result = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainCreate(const char *name, UInt32 length, const void *bytes, Boolean prompt,
                               SecAccessRef accessRef, SecKeychainRef *result) {
    NSString *path = resolveName(name);
    if (!path || (!bytes && length)) {
        return errSecParam;
    }
    NSData *password = prompt ? readPassword("New keychain password: ") : [NSData dataWithBytes:bytes length:length];
    if (!password) {
        return errSecInteractionNotAllowed;
    }
    OSStatus status = storeLocked(path, ^OSStatus {
        struct stat st;
        if (!lstat(path.fileSystemRepresentation, &st)) {
            return errSecDuplicateKeychain;
        }
        return createDatabase(path, password, Obj(accessRef));
    });
    if (status) {
        return status;
    }
    *result = CopyRef(SecKeychainRef, path);
    return updatePreferences(currentDomain, ^(NSMutableDictionary *prefs) {
        NSMutableArray *list = [prefs[@"search"] mutableCopy] ?: [NSMutableArray array];
        if (![list containsObject:path]) {
            [list insertObject:path atIndex:0];
        }
        prefs[@"search"] = list;
        if (!prefs[@"default"]) {
            prefs[@"default"] = path;
        }
    });
}

SEC OSStatus SecKeychainDelete(SecKeychainRef ref) {
    if (!ref) {
        return errSecInvalidKeychain;
    }
    for (NSString *path in keychains(ref)) {
        if (![path isKindOfClass:NSString.class]) {
            return errSecInvalidKeychain;
        }
        OSStatus status = storeLocked(path, ^OSStatus {
            NSDictionary *header = decodeStore(storeRead(path));
            if (![header[@"payload"] isKindOfClass:NSData.class] || ![header[@"salt"] isKindOfClass:NSData.class]) {
                return errSecInvalidKeychain;
            }
            if (unlink(path.fileSystemRepresentation)) {
                return errSecIO;
            }
            NSString *session = sessionPath(header[@"salt"]);
            if (session) {
                unlink(session.fileSystemRepresentation);
            }
            return 0;
        });
        if (status) {
            return status;
        }
        status = updatePreferences(currentDomain, ^(NSMutableDictionary *prefs) {
            NSMutableArray *list = [prefs[@"search"] mutableCopy];
            [list removeObject:path];
            prefs[@"search"] = list;
            if ([prefs[@"default"] isEqual:path]) {
                prefs[@"default"] = list.firstObject;
            }
            if ([prefs[@"login"] isEqual:path]) {
                [prefs removeObjectForKey:@"login"];
            }
        });
        if (status) {
            return status;
        }
    }
    return 0;
}

SEC OSStatus SecKeychainSetPreferenceDomain(SecPreferencesDomain domain) {
    if (domain > kSecPreferencesDomainDynamic) {
        return errSecParam;
    }
    currentDomain = domain;
    return 0;
}

SEC OSStatus SecKeychainGetPreferenceDomain(SecPreferencesDomain *domain) {
    *domain = currentDomain;
    return 0;
}

SEC OSStatus SecKeychainCopyDomainDefault(SecPreferencesDomain domain, SecKeychainRef *ref) {
    if (domain > kSecPreferencesDomainDynamic) {
        return errSecParam;
    }
    NSString *path = preferences(domain)[@"default"];
    if (!path) {
        return errSecNoDefaultKeychain;
    }
    *ref = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainCopyLogin(SecKeychainRef *ref) {
    NSString *path = preferences(currentDomain)[@"login"];
    if (!path) {
        return errSecNoSuchKeychain;
    }
    *ref = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainSetDomainDefault(SecPreferencesDomain domain, SecKeychainRef ref) {
    if (ref && !keychainPath(ref)) {
        return errSecInvalidKeychain;
    }
    OSStatus status = updatePreferences(domain, ^(NSMutableDictionary *prefs) { prefs[@"default"] = Obj(ref); });
    if (!status) {
        keychainEvent(kSecDefaultChangedEvent, Obj(ref), nil);
    }
    return status;
}

SEC OSStatus SecKeychainCopyDomainSearchList(SecPreferencesDomain domain, CFArrayRef *list) {
    if (domain > kSecPreferencesDomainDynamic) {
        return errSecParam;
    }
    *list = CopyRef(CFArrayRef, preferences(domain)[@"search"] ?: @[]);
    return 0;
}

SEC OSStatus SecKeychainSetDomainSearchList(SecPreferencesDomain domain, CFArrayRef list) {
    for (id path in Obj(list)) {
        if (![path isKindOfClass:NSString.class]) {
            return errSecInvalidKeychain;
        }
    }
    OSStatus status = updatePreferences(domain, ^(NSMutableDictionary *prefs) { prefs[@"search"] = Obj(list); });
    if (!status) {
        keychainEvent(kSecKeychainListChangedEvent, keychainPath(NULL), nil);
    }
    return status;
}

SEC OSStatus SecKeychainCopyDefault(SecKeychainRef *ref) {
    return SecKeychainCopyDomainDefault(currentDomain, ref);
}

SEC OSStatus SecKeychainSetDefault(SecKeychainRef ref) {
    return SecKeychainSetDomainDefault(currentDomain, ref);
}

SEC OSStatus SecKeychainCopySearchList(CFArrayRef *list) {
    return SecKeychainCopyDomainSearchList(currentDomain, list);
}

SEC OSStatus SecKeychainSetSearchList(CFArrayRef list) {
    return SecKeychainSetDomainSearchList(currentDomain, list);
}

SEC OSStatus SecKeychainGetPath(SecKeychainRef ref, UInt32 *length, char *name) {
    NSString *path = keychainPath(ref);
    if (!path) {
        return errSecNoDefaultKeychain;
    }
    size_t count = strlcpy(name, path.fileSystemRepresentation, *length);
    bool fits = count < *length;
    *length = (UInt32)count;
    return fits ? 0 : errSecBufferTooSmall;
}

SEC OSStatus SecKeychainGetStatus(SecKeychainRef ref, SecKeychainStatus *status) {
    NSString *path = keychainPath(ref);
    if (!path || access(path.fileSystemRepresentation, F_OK)) {
        return errSecNoSuchKeychain;
    }
    *status = (!access(path.fileSystemRepresentation, R_OK) ? kSecReadPermStatus : 0) |
              (!access(path.fileSystemRepresentation, W_OK) ? kSecWritePermStatus : 0) |
              (!keychainRead(path, false, nil) ? kSecUnlockStateStatus : 0);
    return 0;
}

SEC OSStatus SecKeychainUnlock(SecKeychainRef ref, UInt32 length, const void *bytes, Boolean usePassword) {
    NSString *path = keychainPath(ref);
    if (!usePassword && !keychainRead(path, false, nil)) {
        return 0;
    }
    if (length && !bytes) {
        return errSecParam;
    }
    NSData *password = usePassword ? [NSData dataWithBytes:bytes length:length] : readPassword("Keychain password: ");
    if (!password) {
        return errSecInteractionNotAllowed;
    }
    OSStatus status = transaction(path, password, false, nil, nil);
    if (!status) {
        keychainEvent(kSecUnlockEvent, path, nil);
    }
    return status;
}

SEC OSStatus SecKeychainLock(SecKeychainRef ref) {
    NSString *path = keychainPath(ref);
    OSStatus status = storeLocked(path, ^OSStatus {
        NSString *session = sessionPath(decodeStore(storeRead(path))[@"salt"]);
        if (!session) {
            return errSecInvalidKeychain;
        }
        return !unlink(session.fileSystemRepresentation) || errno == ENOENT ? 0 : errSecIO;
    });
    if (!status) {
        keychainEvent(kSecLockEvent, path, nil);
    }
    return status;
}

SEC OSStatus SecKeychainLockAll(void) {
    for (NSString *path in keychains(NULL)) {
        OSStatus status = SecKeychainLock(Ref(SecKeychainRef, path));
        if (status) {
            return status;
        }
    }
    return 0;
}

SEC OSStatus SecKeychainChangePassword(SecKeychainRef ref, UInt32 oldLength, const void *oldBytes, UInt32 newLength,
                                       const void *newBytes) {
    if ((!oldBytes && oldLength) || (!newBytes && newLength)) {
        return errSecParam;
    }
    NSData *old = oldBytes ? [NSData dataWithBytes:oldBytes length:oldLength] : readPassword("Old keychain password: ");
    NSData *newPassword =
        newBytes ? [NSData dataWithBytes:newBytes length:newLength] : readPassword("New keychain password: ");
    if (!old || !newPassword) {
        return errSecInteractionNotAllowed;
    }
    NSString *path = keychainPath(ref);
    OSStatus status = transaction(path, old, true, newPassword, nil);
    if (!status) {
        keychainEvent(kSecPasswordChangedEvent, path, nil);
    }
    return status;
}

SEC OSStatus SecKeychainCopySettings(SecKeychainRef ref, SecKeychainSettings *settings) {
    return keychainRead(keychainPath(ref), false, ^OSStatus(NSMutableDictionary *db) {
        *settings = (SecKeychainSettings){SEC_KEYCHAIN_SETTINGS_VERS1, [db[@"sleep"] boolValue],
                                          [db[@"timed"] boolValue], [db[@"interval"] unsignedIntValue]};
        return 0;
    });
}

SEC OSStatus SecKeychainSetSettings(SecKeychainRef ref, const SecKeychainSettings *settings) {
    if (settings->version != SEC_KEYCHAIN_SETTINGS_VERS1) {
        return errSecParam;
    }
    return keychainRead(keychainPath(ref), true, ^OSStatus(NSMutableDictionary *db) {
        db[@"sleep"] = @(settings->lockOnSleep);
        db[@"timed"] = @(settings->useLockInterval);
        db[@"interval"] = @(settings->lockInterval);
        return 0;
    });
}

SEC OSStatus SecKeychainCopySalt(SecKeychainRef ref, CFDataRef *result) {
    NSData *salt = decodeStore(storeRead(keychainPath(ref)))[@"salt"];
    if (!salt) {
        return errSecInvalidKeychain;
    }
    *result = CopyRef(CFDataRef, salt);
    return 0;
}

SEC OSStatus SecKeychainGetKeychainVersion(SecKeychainRef ref, UInt32 *version) {
    NSNumber *value = decodeStore(storeRead(keychainPath(ref)))[@"version"];
    if (!value) {
        return errSecInvalidKeychain;
    }
    *version = value.unsignedIntValue;
    return 0;
}

SEC OSStatus SecKeychainCopyAccess(SecKeychainRef ref, SecAccessRef *out) {
    return keychainRead(keychainPath(ref), false, ^OSStatus(NSMutableDictionary *db) {
        *out = CopyRef(SecAccessRef, db[@"access"]);
        return 0;
    });
}

SEC OSStatus SecKeychainSetAccess(SecKeychainRef ref, SecAccessRef access) {
    return keychainRead(keychainPath(ref), true, ^OSStatus(NSMutableDictionary *db) {
        db[@"access"] = Obj(access);
        return 0;
    });
}
