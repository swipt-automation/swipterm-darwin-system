#import "store.h"

SEC CFTypeID SecKeychainItemGetTypeID(void) {
    return CFDictionaryGetTypeID();
}

static NSString *tagName(UInt32 tag) {
    uint32_t be = htonl(tag);
    return [[NSString alloc] initWithBytes:&be length:4 encoding:NSISOLatin1StringEncoding];
}

NSDictionary *itemAttributes(const SecKeychainAttributeList *list) {
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    if (list) {
        for (UInt32 i = 0; i < list->count; i++) {
            SecKeychainAttribute attr = list->attr[i];
            if (attr.data) {
                attrs[tagName(attr.tag)] = [NSData dataWithBytes:attr.data length:attr.length];
            }
        }
    }
    return attrs;
}

static bool matches(NSDictionary *record, SecItemClass type, NSDictionary *attrs) {
    if (type && type != CSSM_DL_DB_RECORD_ANY && [record[@"class"] unsignedIntValue] != type) {
        return false;
    }
    for (NSString *key in attrs) {
        if (![attrs[key] isEqual:record[@"attrs"][key] ?: NSData.data]) {
            return false;
        }
    }
    return true;
}

static bool duplicate(NSDictionary *db, NSDictionary *record) {
    SecItemClass type = [record[@"class"] unsignedIntValue];
    NSArray *keys;
    if (type == kSecGenericPasswordItemClass) {
        keys = @[ @"svce", @"acct", @"agrp" ];
    }
    if (type == kSecInternetPasswordItemClass) {
        keys = @[ @"srvr", @"sdmn", @"acct", @"path", @"port", @"ptcl", @"atyp" ];
    }
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    for (NSString *key in keys) {
        attrs[key] = record[@"attrs"][key] ?: NSData.data;
    }
    for (NSDictionary *other in [db[@"items"] allValues]) {
        if (other == record || !matches(other, type, attrs)) {
            continue;
        }
        if (keys || [record[@"data"] isEqual:other[@"data"]]) {
            return true;
        }
    }
    return false;
}

static NSDictionary *reference(NSString *path, NSString *identifier) {
    return @{@"keychain" : path, @"identifier" : identifier};
}

OSStatus itemInsert(NSMutableDictionary *db, NSString *path, SecItemClass type, NSDictionary *attrs, NSData *data,
                    id acl, NSDictionary **result) {
    if (!data) {
        return errSecParam;
    }
    NSString *identifier = NSUUID.UUID.UUIDString;
    NSMutableDictionary *values = [attrs mutableCopy];
    if (!values[@"labl"]) {
        values[@"labl"] = values[@"svce"] ?: values[@"srvr"];
    }
    NSMutableDictionary *record =
        [@{@"class" : @(type),
           @"attrs" : values,
           @"data" : data,
           @"created" : NSDate.date,
           @"modified" : NSDate.date} mutableCopy];
    if (acl) {
        record[@"access"] = acl;
    }
    if (duplicate(db, record)) {
        return errSecDuplicateItem;
    }
    db[@"items"][identifier] = record;
    if (result) {
        *result = reference(path, identifier);
    }
    return 0;
}

OSStatus itemAdd(NSString *path, SecItemClass type, NSDictionary *attrs, NSData *data, id acl, NSDictionary **result) {
    __block NSDictionary *ref;
    OSStatus status = keychainRead(
        path, true, ^OSStatus(NSMutableDictionary *db) { return itemInsert(db, path, type, attrs, data, acl, &ref); });
    if (!status) {
        if (result) {
            *result = ref;
        }
        keychainEvent(kSecAddEvent, path, ref);
    }
    return status;
}

OSStatus itemSearch(CFTypeRef refs, SecItemClass type, NSDictionary *attrs, NSMutableArray *results) {
    OSStatus failure = errSecItemNotFound;
    bool searched = false;
    for (NSString *path in keychains(refs)) {
        if (![path isKindOfClass:NSString.class]) {
            return errSecInvalidKeychain;
        }
        OSStatus status = keychainBrowse(path, ^OSStatus(NSDictionary *items) {
            NSArray *identifiers = items.allKeys;
            if (type == kSecPrivateKeyItemClass || type == kSecCertificateItemClass) {
                identifiers =
                    [items keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                        return [a[@"created"] compare:b[@"created"]];
                    }];
            }
            for (NSString *key in identifiers) {
                if (matches(items[key], type, attrs)) {
                    [results addObject:reference(path, key)];
                }
            }
            return 0;
        });
        if (!status) {
            searched = true;
        } else if (status != errSecNoSuchKeychain) {
            failure = status;
        }
    }
    return results.count ? 0 : searched ? errSecItemNotFound : failure;
}

NSDictionary *itemReference(id value) {
    if ([value isKindOfClass:NSData.class]) {
        value = decodeStore(value);
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        return value;
    }
    if (!value) {
        return nil;
    }
    if (CFGetTypeID(Ref(CFTypeRef, value)) == SecIdentityGetTypeID()) {
        SecKeyRef key = NULL;
        if (SecIdentityCopyPrivateKey(Ref(SecIdentityRef, value), &key)) {
            return nil;
        }
        value = CFBridgingRelease(key);
    }
    bool cert = CFGetTypeID(Ref(CFTypeRef, value)) == SecCertificateGetTypeID();
    if (!cert && CFGetTypeID(Ref(CFTypeRef, value)) != SecKeyGetTypeID()) {
        return nil;
    }
    NSDictionary *source = objectReference(value);
    if (source) {
        return source;
    }
    NSData *data = cert ? certificateData(Ref(SecCertificateRef, value))
                        : CFBridgingRelease(SecKeyCopyExternalRepresentation(Ref(SecKeyRef, value), NULL));
    NSMutableArray *results = [NSMutableArray array];
    itemSearch(NULL, cert ? kSecCertificateItemClass : 0, @{}, results);
    for (NSDictionary *ref in results) {
        if (!itemRead(ref, false, ^OSStatus(NSMutableDictionary *item) {
                return [item[@"data"] isEqual:data] ? 0 : errSecItemNotFound;
            })) {
            return ref;
        }
    }
    return nil;
}

SEC OSStatus SecKeychainItemCreatePersistentReference(SecKeychainItemRef item, CFDataRef *out) {
    NSDictionary *ref = itemReference(Obj(item));
    if (!ref) {
        return errSecInvalidItemRef;
    }
    *out = CopyRef(CFDataRef, encodeStore(ref));
    return 0;
}

SEC OSStatus SecKeychainItemCopyFromPersistentReference(CFDataRef persistent, SecKeychainItemRef *out) {
    NSDictionary *query = @{Obj(kSecValuePersistentRef) : Obj(persistent), Obj(kSecReturnRef) : @YES};
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching(Ref(CFDictionaryRef, query), &result);
    if (!status) {
        *out = (SecKeychainItemRef)result;
    }
    return status;
}

OSStatus itemRead(id value, bool write, OSStatus (^body)(NSMutableDictionary *item)) {
    NSDictionary *ref = itemReference(value);
    if (![ref[@"identifier"] isKindOfClass:NSString.class] || ![ref[@"keychain"] isKindOfClass:NSString.class]) {
        return errSecItemNotFound;
    }
    if (!write) {
        return keychainBrowse(ref[@"keychain"], ^OSStatus(NSDictionary *items) {
            NSMutableDictionary *record = items[ref[@"identifier"]];
            return record ? body(record) : errSecItemNotFound;
        });
    }
    OSStatus status = keychainRead(ref[@"keychain"], true, ^OSStatus(NSMutableDictionary *db) {
        NSMutableDictionary *record = db[@"items"][ref[@"identifier"]];
        if (!record) {
            return errSecItemNotFound;
        }
        OSStatus result = body(record);
        if (result) {
            return result;
        }
        if (duplicate(db, record)) {
            return errSecDuplicateItem;
        }
        record[@"modified"] = NSDate.date;
        return 0;
    });
    if (!status) {
        keychainEvent(kSecUpdateEvent, ref[@"keychain"], ref);
    }
    return status;
}

SEC OSStatus SecKeychainItemCreateFromContent(SecItemClass type, SecKeychainAttributeList *list, UInt32 length,
                                              const void *data, SecKeychainRef keychain, SecAccessRef access,
                                              SecKeychainItemRef *out) {
    if (length && !data) {
        return errSecParam;
    }
    NSDictionary *ref;
    OSStatus status =
        itemAdd(keychainPath(keychain), type, itemAttributes(list), [NSData dataWithBytes:data length:length],
                type == kSecCertificateItemClass ? nil : Obj(access), &ref);
    if (!status && out) {
        *out = CopyRef(SecKeychainItemRef, ref);
    }
    return status;
}

SEC OSStatus SecKeychainItemDelete(SecKeychainItemRef value) {
    NSDictionary *ref = itemReference(Obj(value));
    if (![ref[@"identifier"] isKindOfClass:NSString.class] || ![ref[@"keychain"] isKindOfClass:NSString.class]) {
        return errSecItemNotFound;
    }
    OSStatus status = keychainRead(ref[@"keychain"], true, ^OSStatus(NSMutableDictionary *db) {
        NSDictionary *record = db[@"items"][ref[@"identifier"]];
        if (!record) {
            return errSecItemNotFound;
        }
        [db[@"items"] removeObjectForKey:ref[@"identifier"]];
        return 0;
    });
    if (!status) {
        keychainEvent(kSecDeleteEvent, ref[@"keychain"], ref);
    }
    return status;
}

SEC OSStatus SecKeychainItemCopyKeychain(SecKeychainItemRef item, SecKeychainRef *result) {
    NSString *path = itemReference(Obj(item))[@"keychain"];
    if (!path) {
        return errSecItemNotFound;
    }
    *result = CopyRef(SecKeychainRef, path);
    return 0;
}

SEC OSStatus SecKeychainItemModifyAttributesAndData(SecKeychainItemRef item, const SecKeychainAttributeList *list,
                                                    UInt32 length, const void *data) {
    if (!data && length) {
        return errSecParam;
    }
    return itemRead(Obj(item), true, ^OSStatus(NSMutableDictionary *record) {
        SecItemClass kind = [record[@"class"] unsignedIntValue];
        if (data && kind != kSecCertificateItemClass && kind != kSecPublicKeyItemClass &&
            !itemAuthorized(record, CSSM_ACL_AUTHORIZATION_ENCRYPT)) {
            return errSecAuthFailed;
        }
        [record[@"attrs"] addEntriesFromDictionary:itemAttributes(list)];
        if (data) {
            record[@"data"] = [NSData dataWithBytes:data length:length];
        }
        return 0;
    });
}

SEC OSStatus SecKeychainItemModifyContent(SecKeychainItemRef item, const SecKeychainAttributeList *list, UInt32 length,
                                          const void *data) {
    return SecKeychainItemModifyAttributesAndData(item, list, length, data);
}

static void *copyBytes(NSData *value) {
    void *bytes = calloc(1, value.length + 1);
    if (bytes && value.length) {
        memcpy(bytes, value.bytes, value.length);
    }
    return bytes;
}

SEC OSStatus SecKeychainItemCopyContent(SecKeychainItemRef item, SecItemClass *type, SecKeychainAttributeList *list,
                                        UInt32 *length, void **data) {
    return itemRead(Obj(item), false, ^OSStatus(NSMutableDictionary *record) {
        SecItemClass kind = [record[@"class"] unsignedIntValue];
        if (data && kind != kSecCertificateItemClass && kind != kSecPublicKeyItemClass) {
            CSSM_ACL_AUTHORIZATION_TAG action = kind == kSecPrivateKeyItemClass || kind == kSecSymmetricKeyItemClass
                                                    ? CSSM_ACL_AUTHORIZATION_EXPORT_CLEAR
                                                    : CSSM_ACL_AUTHORIZATION_DECRYPT;
            if (!itemAuthorized(record, action)) {
                return errSecAuthFailed;
            }
            if ((kind == kSecPrivateKeyItemClass || kind == kSecSymmetricKeyItemClass) && !keyExtractable(record)) {
                return errSecDataNotAvailable;
            }
        }
        if (data && !record[@"data"]) {
            return errSecInteractionNotAllowed;
        }
        if (type) {
            *type = kind;
        }
        if (list) {
            for (UInt32 i = 0; i < list->count; i++) {
                SecKeychainAttribute *attr = &list->attr[i];
                bool key = kind == kSecPrivateKeyItemClass || kind == kSecPublicKeyItemClass;
                NSString *name = key && attr->tag == kSecKeyLabel ? @"klbl" : tagName(attr->tag);
                NSData *value = record[@"attrs"][name];
                attr->length = (UInt32)value.length;
                attr->data = value ? copyBytes(value) : NULL;
            }
        }
        NSData *value = record[@"data"];
        if (length) {
            *length = (UInt32)value.length;
        }
        if (data && !(*data = copyBytes(value))) {
            return errSecAllocate;
        }
        return 0;
    });
}

SEC OSStatus SecKeychainItemFreeContent(SecKeychainAttributeList *list, void *data) {
    if (list) {
        for (UInt32 i = 0; i < list->count; i++) {
            free(list->attr[i].data);
        }
    }
    free(data);
    return 0;
}

SEC OSStatus SecKeychainItemCopyAttributesAndData(SecKeychainItemRef item, SecKeychainAttributeInfo *info,
                                                  SecItemClass *type, SecKeychainAttributeList **out, UInt32 *length,
                                                  void **data) {
    SecKeychainAttributeList *list = NULL;
    if (out) {
        list = calloc(1, sizeof(*list));
        if (!list) {
            return errSecAllocate;
        }
        if (info && info->count) {
            list->attr = calloc(info->count, sizeof(*list->attr));
            if (!list->attr) {
                free(list);
                return errSecAllocate;
            }
            list->count = info->count;
            for (UInt32 i = 0; i < info->count; i++) {
                list->attr[i].tag = info->tag[i];
            }
        }
    }
    OSStatus status = SecKeychainItemCopyContent(item, type, list, length, data);
    if (status && list) {
        SecKeychainItemFreeAttributesAndData(list, NULL);
    } else if (out) {
        *out = list;
    }
    return status;
}

SEC OSStatus SecKeychainItemFreeAttributesAndData(SecKeychainAttributeList *list, void *data) {
    SecKeychainItemFreeContent(list, data);
    if (list) {
        free(list->attr);
        free(list);
    }
    return 0;
}

SEC OSStatus SecKeychainAttributeInfoForItemID(SecKeychainRef keychain, UInt32 itemID, SecKeychainAttributeInfo **out) {
    if (!keychainPath(keychain)) {
        return errSecNoDefaultKeychain;
    }
    static const UInt32 tags[] = {'labl', 'desc', 'icmt', 'crtr', 'type', 'acct', 'svce',
                                  'gena', 'srvr', 'sdmn', 'path', 'port', 'ptcl', 'atyp'};
    SecKeychainAttributeInfo *info = calloc(1, sizeof(*info));
    if (!info) {
        return errSecAllocate;
    }
    info->tag = malloc(sizeof(tags));
    info->format = malloc(sizeof(tags));
    if (!info->tag || !info->format) {
        SecKeychainFreeAttributeInfo(info);
        return errSecAllocate;
    }
    for (size_t i = 0; i < sizeof(tags) / sizeof(*tags); i++) {
        if (i >= 8 && itemID != CSSM_DL_DB_RECORD_INTERNET_PASSWORD) {
            continue;
        }
        if ((i == 6 || i == 7) && itemID != CSSM_DL_DB_RECORD_GENERIC_PASSWORD) {
            continue;
        }
        info->tag[info->count] = tags[i];
        info->format[info->count++] = i == 7 || i == 11             ? CSSM_DB_ATTRIBUTE_FORMAT_BLOB
                                      : i == 3 || i == 4 || i >= 12 ? CSSM_DB_ATTRIBUTE_FORMAT_UINT32
                                                                    : CSSM_DB_ATTRIBUTE_FORMAT_STRING;
    }
    *out = info;
    return 0;
}

SEC OSStatus SecKeychainFreeAttributeInfo(SecKeychainAttributeInfo *info) {
    free(info->tag);
    free(info->format);
    free(info);
    return 0;
}

SEC OSStatus SecKeychainSearchCreateFromAttributes(CFTypeRef refs, SecItemClass type,
                                                   const SecKeychainAttributeList *list, SecKeychainSearchRef *result) {
    NSMutableArray *matches = [NSMutableArray array];
    OSStatus status = itemSearch(refs, type, itemAttributes(list), matches);
    if (status && status != errSecItemNotFound) {
        return status;
    }
    *result = CopyRef(SecKeychainSearchRef, matches.objectEnumerator);
    return 0;
}

SEC OSStatus SecKeychainSearchCopyNext(SecKeychainSearchRef search, SecKeychainItemRef *result) {
    NSDictionary *ref = [Obj(search) nextObject];
    if (!ref) {
        return errSecItemNotFound;
    }
    __block id value = ref;
    OSStatus status = itemRead(ref, false, ^OSStatus(NSMutableDictionary *record) {
        if ([record[@"class"] unsignedIntValue] == kSecCertificateItemClass) {
            value = itemObject(ref, record);
        }
        return value ? 0 : errSecDecode;
    });
    if (!status) {
        *result = CopyRef(SecKeychainItemRef, value);
    }
    return status;
}

static OSStatus findPassword(CFTypeRef refs, SecItemClass type, SecKeychainAttributeList *list, UInt32 *length,
                             void **data, SecKeychainItemRef *out) {
    NSMutableArray *matches = [NSMutableArray array];
    OSStatus status = itemSearch(refs, type, itemAttributes(list), matches);
    if (status) {
        return status;
    }
    SecKeychainItemRef ref = Ref(SecKeychainItemRef, matches.firstObject);
    if (length || data) {
        status = SecKeychainItemCopyContent(ref, NULL, NULL, length, data);
    }
    if (!status && out) {
        *out = (SecKeychainItemRef)CFRetain(ref);
    }
    return status;
}

SEC OSStatus SecKeychainAddGenericPassword(SecKeychainRef keychain, UInt32 sl, const char *service, UInt32 al,
                                           const char *account, UInt32 length, const void *password,
                                           SecKeychainItemRef *out) {
    SecKeychainAttribute attrs[] = {{'svce', sl, (void *)service}, {'acct', al, (void *)account}};
    SecKeychainAttributeList list = {2, attrs};
    return SecKeychainItemCreateFromContent(kSecGenericPasswordItemClass, &list, length, password, keychain, NULL, out);
}

SEC OSStatus SecKeychainFindGenericPassword(CFTypeRef refs, UInt32 sl, const char *service, UInt32 al,
                                            const char *account, UInt32 *length, void **data, SecKeychainItemRef *out) {
    SecKeychainAttribute attrs[] = {{'svce', sl, (void *)service}, {'acct', al, (void *)account}};
    SecKeychainAttributeList list = {2, attrs};
    return findPassword(refs, kSecGenericPasswordItemClass, &list, length, data, out);
}

SEC OSStatus SecKeychainAddInternetPassword(SecKeychainRef keychain, UInt32 sl, const char *server, UInt32 dl,
                                            const char *domain, UInt32 al, const char *account, UInt32 pl,
                                            const char *path, UInt16 port, SecProtocolType protocol,
                                            SecAuthenticationType auth, UInt32 length, const void *password,
                                            SecKeychainItemRef *out) {
    SecKeychainAttribute attrs[] = {{'srvr', sl, (void *)server},
                                    {'sdmn', dl, (void *)domain},
                                    {'acct', al, (void *)account},
                                    {'path', pl, (void *)path},
                                    {'port', 2, &port},
                                    {'ptcl', 4, &protocol},
                                    {'atyp', 4, &auth}};
    SecKeychainAttributeList list = {7, attrs};
    return SecKeychainItemCreateFromContent(kSecInternetPasswordItemClass, &list, length, password, keychain, NULL,
                                            out);
}

SEC OSStatus SecKeychainFindInternetPassword(CFTypeRef refs, UInt32 sl, const char *server, UInt32 dl,
                                             const char *domain, UInt32 al, const char *account, UInt32 pl,
                                             const char *path, UInt16 port, SecProtocolType protocol,
                                             SecAuthenticationType auth, UInt32 *length, void **data,
                                             SecKeychainItemRef *out) {
    SecKeychainAttribute attrs[] = {{'srvr', sl, (void *)server},     {'sdmn', dl, (void *)domain},
                                    {'acct', al, (void *)account},    {'path', pl, (void *)path},
                                    {'port', 2, port ? &port : NULL}, {'ptcl', 4, protocol ? &protocol : NULL},
                                    {'atyp', 4, auth ? &auth : NULL}};
    SecKeychainAttributeList list = {7, attrs};
    return findPassword(refs, kSecInternetPasswordItemClass, &list, length, data, out);
}
