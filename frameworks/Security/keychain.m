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
static NSString *const systemKeychain = @"/Library/Keychains/System.keychain";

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

static NSDictionary *publicItems(NSDictionary *items) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *identifier in items) {
        NSMutableDictionary *record = [items[identifier] mutableCopy];
        if ([record[@"class"] unsignedIntValue] != kSecCertificateItemClass) {
            [record removeObjectForKey:@"data"];
        }
        result[identifier] = record;
    }
    return result;
}

static OSStatus saveDatabase(NSString *path, NSDictionary *db, NSData *key, NSData *salt) {
    NSData *nonce = randomBytes(12);
    NSData *payload = cryptDatabase(true, key, nonce, encodeStore(db), salt);
    if (!payload) {
        return errSecInternalComponent;
    }
    OSStatus status = storeWrite(path, encodeStore(@{
                                     @"version" : @1,
                                     @"salt" : salt,
                                     @"nonce" : nonce,
                                     @"payload" : payload,
                                     @"items" : publicItems(db[@"items"])
                                 }));
    if (!status && [path isEqual:systemKeychain] && chmod(path.fileSystemRepresentation, 0644)) {
        return errSecIO;
    }
    return status;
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

static OSStatus keychainLocked(NSString *path, OSStatus (^body)(NSDictionary *header)) {
    if (!path) {
        return errSecNoDefaultKeychain;
    }
    if (access(path.fileSystemRepresentation, F_OK)) {
        return errSecNoSuchKeychain;
    }
    return storeLocked(path, ^OSStatus {
        NSDictionary *header = decodeStore(storeRead(path));
        NSData *salt = header[@"salt"];
        if (![salt isKindOfClass:NSData.class] || salt.length != 16 || ![header[@"nonce"] isKindOfClass:NSData.class] ||
            ![header[@"payload"] isKindOfClass:NSData.class]) {
            return errSecInvalidKeychain;
        }
        return body(header);
    });
}

static OSStatus transaction(NSString *path, NSData *password, bool write, NSData *replacement,
                            OSStatus (^body)(NSMutableDictionary *db)) {
    return keychainLocked(path, ^OSStatus(NSDictionary *header) {
        NSData *salt = header[@"salt"];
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
        if (!db) {
            return errSecAuthFailed;
        }
        upgradeAccess(db);
        if (!itemAuthorized(db, CSSM_ACL_AUTHORIZATION_DECRYPT)) {
            return errSecAuthFailed;
        }
        for (NSMutableDictionary *record in [db[@"items"] allValues]) {
            upgradeAccess(record);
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
    return transaction(path, nil, write, nil, body);
}

OSStatus keychainBrowse(NSString *path, OSStatus (^body)(NSDictionary *items)) {
    __block bool unlocked = false;
    OSStatus status = keychainRead(path, false, ^OSStatus(NSMutableDictionary *db) {
        unlocked = true;
        return body(db[@"items"]);
    });
    if (unlocked) {
        return status;
    }
    NSDictionary *items = decodeStore(storeRead(path))[@"items"];
    return items ? body(items) : status;
}

static NSString *preferencesPath(SecPreferencesDomain domain) {
    return [storeDirectory(domain == kSecPreferencesDomainSystem || domain == kSecPreferencesDomainCommon)
        stringByAppendingFormat:@"/preferences-%u.plist", (unsigned)domain];
}

static NSString *loginKeychain(SecPreferencesDomain domain) {
    return domain == kSecPreferencesDomainUser
               ? [storeDirectory(false) stringByAppendingPathComponent:@"login.keychain-db"]
               : systemKeychain;
}

static NSDictionary *preferences(SecPreferencesDomain domain) {
    NSDictionary *saved = decodeStore(storeRead(preferencesPath(domain)));
    if (saved) {
        return saved;
    }
    NSString *login = loginKeychain(domain);
    if (access(login.fileSystemRepresentation, F_OK) && (domain == kSecPreferencesDomainUser || !geteuid())) {
        storeLocked(login, ^OSStatus {
            return access(login.fileSystemRepresentation, F_OK) ? createDatabase(login, NSData.data, nil) : 0;
        });
    }
    return @{};
}

static NSString *defaultKeychain(SecPreferencesDomain domain) {
    NSString *saved = preferences(domain)[@"default"];
    if (saved) {
        return saved;
    }
    NSString *login = loginKeychain(domain);
    return domain != kSecPreferencesDomainUser || !access(login.fileSystemRepresentation, F_OK) ? login : nil;
}

static NSArray *savedKeychains(SecPreferencesDomain domain) {
    if (domain == kSecPreferencesDomainDynamic) {
        return @[];
    }
    NSArray *saved = preferences(domain)[@"search"];
    if (saved.count) {
        return saved;
    }
    NSString *path = defaultKeychain(domain);
    return path ? @[ path ] : @[];
}

static OSStatus updatePreferences(SecPreferencesDomain domain, void (^edit)(NSMutableDictionary *)) {
    if (domain >= kSecPreferencesDomainDynamic) {
        return errSecInvalidPrefsDomain;
    }
    if (domain != kSecPreferencesDomainUser && geteuid()) {
        return errSecAuthFailed;
    }
    NSString *path = preferencesPath(domain);
    return storeLocked(path, ^OSStatus {
        NSMutableDictionary *prefs = [preferences(domain) mutableCopy];
        edit(prefs);
        return storeWrite(path, encodeStore(prefs));
    });
}

static OSStatus saveKeychains(SecPreferencesDomain domain, NSArray *list) {
    __block bool changed = false;
    OSStatus status = updatePreferences(domain, ^(NSMutableDictionary *prefs) {
        changed = ![savedKeychains(domain) isEqual:list];
        prefs[@"search"] = list.count ? list : nil;
    });
    if (!status && changed) {
        keychainEvent(kSecKeychainListChangedEvent, defaultKeychain(domain), nil);
    }
    return status;
}

NSString *keychainPath(SecKeychainRef ref) {
    if (!ref) {
        return defaultKeychain(currentDomain);
    }
    return [Obj(ref) isKindOfClass:NSString.class] ? Obj(ref) : nil;
}

NSArray *keychains(CFTypeRef refs) {
    if (!refs) {
        NSArray *common = savedKeychains(kSecPreferencesDomainCommon);
        return [savedKeychains(currentDomain) arrayByAddingObjectsFromArray:common];
    }
    if (CFGetTypeID(refs) == CFArrayGetTypeID()) {
        return Obj(refs);
    }
    return @[ Obj(refs) ];
}

// Keychains in a home directory carry the suffix "-db" since macOS 10.12, while callers keep using the name without it.
static NSString *resolveName(const char *name, bool create) {
    if (!name || !*name) {
        return nil;
    }
    NSString *path = @(name);
    if (!path.isAbsolutePath) {
        path = [storeDirectory(currentDomain != kSecPreferencesDomainUser) stringByAppendingPathComponent:path];
    }
    if (![path containsString:@"/Library/Keychains"] || [path hasPrefix:@"/Library/Keychains"] ||
        [path hasPrefix:@"/System/Library/Keychains"] || [path hasSuffix:@"-db"]) {
        return path;
    }
    NSString *database = [path stringByAppendingString:@"-db"];
    bool original =
        !create && access(database.fileSystemRepresentation, F_OK) && !access(path.fileSystemRepresentation, F_OK);
    return original ? path : database;
}

SEC OSStatus SecKeychainOpen(const char *name, SecKeychainRef *result) {
    NSString *path = resolveName(name, false);
    if (!path) {
        return errSecParam;
    }
    *result = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainCreate(const char *name, UInt32 length, const void *bytes, Boolean prompt,
                               SecAccessRef accessRef, SecKeychainRef *result) {
    NSString *path = resolveName(name, true);
    if (!path || (!bytes && !prompt)) {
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
    if ([path containsString:@"/login.keychain"] || [path isEqual:systemKeychain]) {
        if (![keychains(NULL) containsObject:path]) {
            status = saveKeychains(currentDomain, [savedKeychains(currentDomain) arrayByAddingObject:path]);
        }
    }
    if (!status) {
        *result = CopyRef(SecKeychainRef, path);
    }
    return status;
}

SEC OSStatus SecKeychainDelete(SecKeychainRef ref) {
    if (!ref) {
        return errSecInvalidKeychain;
    }
    NSArray *paths = keychains(ref);
    for (id path in paths) {
        if (![path isKindOfClass:NSString.class]) {
            return errSecInvalidKeychain;
        }
    }
    __block bool listChanged = false, defaultChanged = false;
    OSStatus status = updatePreferences(currentDomain, ^(NSMutableDictionary *prefs) {
        NSMutableArray *list = [prefs[@"search"] mutableCopy];
        [list removeObjectsInArray:paths];
        listChanged = list.count != [prefs[@"search"] count];
        defaultChanged = [paths containsObject:defaultKeychain(currentDomain) ?: @""];
        prefs[@"search"] = list.count ? list : nil;
        if ([paths containsObject:prefs[@"default"] ?: @""]) {
            prefs[@"default"] = nil;
        }
    });
    if (status) {
        return status;
    }
    for (NSString *path in paths) {
        OSStatus result = keychainLocked(path, ^OSStatus(NSDictionary *header) {
            if (unlink(path.fileSystemRepresentation)) {
                return errSecIO;
            }
            unlink(sessionPath(header[@"salt"]).fileSystemRepresentation);
            return 0;
        });
        status = status ?: result;
    }
    if (listChanged || defaultChanged) {
        keychainEvent(kSecKeychainListChangedEvent, defaultKeychain(currentDomain), nil);
    }
    if (defaultChanged) {
        keychainEvent(kSecDefaultChangedEvent, defaultKeychain(currentDomain), nil);
    }
    return status;
}

SEC OSStatus SecKeychainSetPreferenceDomain(SecPreferencesDomain domain) {
    if (domain >= kSecPreferencesDomainDynamic) {
        return errSecInvalidPrefsDomain;
    }
    currentDomain = domain;
    return 0;
}

SEC OSStatus SecKeychainGetPreferenceDomain(SecPreferencesDomain *domain) {
    *domain = currentDomain;
    return 0;
}

SEC OSStatus SecKeychainCopyDomainDefault(SecPreferencesDomain domain, SecKeychainRef *ref) {
    if (domain >= kSecPreferencesDomainDynamic) {
        return errSecInvalidPrefsDomain;
    }
    NSString *path = defaultKeychain(domain);
    if (!path) {
        return errSecNoDefaultKeychain;
    }
    *ref = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainCopyLogin(SecKeychainRef *ref) {
    NSString *path = loginKeychain(currentDomain);
    if (!path) {
        return errSecNoSuchKeychain;
    }
    *ref = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainSetDomainDefault(SecPreferencesDomain domain, SecKeychainRef ref) {
    NSString *path = keychainPath(ref);
    if (!path) {
        return ref ? errSecInvalidKeychain : errSecNoDefaultKeychain;
    }
    if (access(path.fileSystemRepresentation, R_OK | W_OK)) {
        return errSecWrPerm;
    }
    __block bool changed = false;
    OSStatus status = updatePreferences(domain, ^(NSMutableDictionary *prefs) {
        changed = ![defaultKeychain(domain) isEqual:path];
        prefs[@"default"] = path;
    });
    if (!status && changed) {
        keychainEvent(kSecDefaultChangedEvent, path, nil);
    }
    return status;
}

SEC OSStatus SecKeychainCopyDomainSearchList(SecPreferencesDomain domain, CFArrayRef *list) {
    if (domain > kSecPreferencesDomainDynamic) {
        return errSecInvalidPrefsDomain;
    }
    *list = CopyRef(CFArrayRef, savedKeychains(domain));
    return 0;
}

SEC OSStatus SecKeychainSetDomainSearchList(SecPreferencesDomain domain, CFArrayRef list) {
    for (id path in Obj(list)) {
        if (![path isKindOfClass:NSString.class]) {
            return errSecInvalidKeychain;
        }
    }
    return saveKeychains(domain, Obj(list));
}

SEC OSStatus SecKeychainCopyDefault(SecKeychainRef *ref) {
    return SecKeychainCopyDomainDefault(currentDomain, ref);
}

SEC OSStatus SecKeychainSetDefault(SecKeychainRef ref) {
    return SecKeychainSetDomainDefault(currentDomain, ref);
}

SEC OSStatus SecKeychainCopySearchList(CFArrayRef *list) {
    *list = CopyRef(CFArrayRef, keychains(NULL));
    return 0;
}

SEC OSStatus SecKeychainSetSearchList(CFArrayRef list) {
    NSMutableArray *paths = [Obj(list) mutableCopy];
    [paths removeObjectsInArray:savedKeychains(kSecPreferencesDomainCommon)];
    return SecKeychainSetDomainSearchList(currentDomain, Ref(CFArrayRef, paths));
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
    OSStatus status = keychainLocked(path, ^OSStatus(NSDictionary *header) {
        NSString *session = sessionPath(header[@"salt"]);
        if (!session) {
            return errSecIO;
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
        SecKeychainLock(Ref(SecKeychainRef, path));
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
    if (!out) {
        return errSecParam;
    }
    return keychainRead(keychainPath(ref), false, ^OSStatus(NSMutableDictionary *db) {
        *out = CopyRef(SecAccessRef, db[@"access"] ?: itemAccess(keychainPath(ref), nil));
        return 0;
    });
}

SEC OSStatus SecKeychainSetAccess(SecKeychainRef ref, SecAccessRef access) {
    if (!access) {
        return errSecParam;
    }
    return keychainRead(keychainPath(ref), true, ^OSStatus(NSMutableDictionary *db) {
        if (!itemAuthorized(db, CSSM_ACL_AUTHORIZATION_CHANGE_ACL)) {
            return errSecAuthFailed;
        }
        db[@"access"] = updatedAccess(db[@"access"], Obj(access), false);
        return 0;
    });
}
