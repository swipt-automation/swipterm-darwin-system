#pragma once

#import "swipterm.h"
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Security/Authorization.h>
#import <Security/AuthorizationDB.h>
#import <Security/AuthorizationTags.h>
#import <Security/SecKeychainSearch.h>
#import <Security/SecTrustSettings.h>
#import <Security/SecACL.h>
#import <Security/SecCode.h>
#import <unistd.h>

#define SEC SWIPTERM_EXPORT
#define Obj(value) ((__bridge id)(value))
#define Ref(type, value) ((__bridge type)(value))
#define CopyRef(type, value) ((__bridge_retained type)(value))

NSString *storeDirectory(bool system);
NSData *storeRead(NSString *path);
OSStatus storeWrite(NSString *path, NSData *data);
OSStatus storeLocked(NSString *path, OSStatus (^body)(void));
NSMutableDictionary *decodeStore(NSData *bytes);
NSData *encodeStore(id object);
NSData *randomBytes(size_t size);
NSString *digestString(NSData *data);

NSArray *keychains(CFTypeRef refs);
NSString *keychainPath(SecKeychainRef ref);
OSStatus keychainRead(NSString *path, bool write, OSStatus (^body)(NSMutableDictionary *db));
// While a keychain is locked, records of keys and passwords have no data.
OSStatus keychainBrowse(NSString *path, OSStatus (^body)(NSDictionary *items));
void keychainEvent(SecKeychainEvent event, NSString *path, NSDictionary *item);
NSData *readPassword(const char *prompt);
NSDictionary *itemAttributes(SecKeychainAttributeList const *list);
OSStatus itemInsert(NSMutableDictionary *db, NSString *path, SecItemClass type, NSDictionary *attrs, NSData *data,
                    id acl, NSDictionary **result);
OSStatus itemAdd(NSString *path, SecItemClass type, NSDictionary *attrs, NSData *data, id acl, NSDictionary **result);
OSStatus itemSearch(CFTypeRef refs, SecItemClass type, NSDictionary *attrs, NSMutableArray *results);
NSDictionary *itemReference(id value);
OSStatus itemRead(id ref, bool write, OSStatus (^body)(NSMutableDictionary *item));
id itemObject(NSDictionary *record);
id itemAccess(NSString *label, NSArray *apps);
bool itemAuthorized(NSDictionary *record);
NSData *certificateData(SecCertificateRef cert);
SecCertificateRef certificateFromData(NSData *data) CF_RETURNS_RETAINED;
OSStatus addSecurityObject(NSString *path, id object, id access, NSDictionary **result);
NSString *guestExecutable(pid_t pid);
bool userTrustSettingsEnabled(void);
// Host(name) is the implementation of iOS for a function that this library replaces.
void *hostSymbol(const char *name);
#define Host(name) ((typeof(&name))hostSymbol(#name))
