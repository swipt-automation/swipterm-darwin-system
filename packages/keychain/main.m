#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <stdio.h>

static int failStatus(const char *operation, OSStatus status) {
    NSString *message = CFBridgingRelease(SecCopyErrorMessageString(status, NULL));
    if (message.length > 0) {
        fprintf(stderr, "swipterm-keychain: %s failed: %s (%d)\n", operation, message.UTF8String, (int)status);
    } else {
        fprintf(stderr, "swipterm-keychain: %s failed (%d)\n", operation, (int)status);
    }
    return 1;
}

static NSMutableDictionary *baseQuery(NSDictionary *item) {
    NSString *service = item[@"service"];
    NSString *account = item[@"account"];
    if (![service isKindOfClass:NSString.class] || ![account isKindOfClass:NSString.class]) {
        return nil;
    }
    NSMutableDictionary *query = [@{
        (id)kSecClass : (id)kSecClassGenericPassword,
        (id)kSecAttrService : service,
        (id)kSecAttrAccount : account,
        (id)kSecUseDataProtectionKeychain : @YES,
        (id)kSecAttrSynchronizable : @NO,
    } mutableCopy];
    NSString *accessGroup = item[@"accessGroup"];
    if ([accessGroup isKindOfClass:NSString.class] && accessGroup.length > 0) {
        query[(id)kSecAttrAccessGroup] = accessGroup;
    }
    return query;
}

int main(void) {
    @autoreleasepool {
        NSError *error = nil;
        NSData *input = [NSFileHandle.fileHandleWithStandardInput readDataToEndOfFileAndReturnError:&error];
        if (!input) {
            fprintf(stderr, "swipterm-keychain: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        id request = [NSPropertyListSerialization propertyListWithData:input options:0 format:NULL error:&error];
        if (![request isKindOfClass:NSDictionary.class]) {
            fprintf(stderr, "swipterm-keychain: invalid request\n");
            return 2;
        }
        NSString *action = request[@"action"];
        NSArray *items = request[@"items"];
        if (![action isKindOfClass:NSString.class] || ![items isKindOfClass:NSArray.class]) {
            fprintf(stderr, "swipterm-keychain: invalid request\n");
            return 2;
        }

        if ([action isEqualToString:@"get"]) {
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:items.count];
            for (id entry in items) {
                if (![entry isKindOfClass:NSDictionary.class]) {
                    fprintf(stderr, "swipterm-keychain: invalid item\n");
                    return 2;
                }
                NSMutableDictionary *query = baseQuery(entry);
                if (!query) {
                    fprintf(stderr, "swipterm-keychain: invalid item\n");
                    return 2;
                }
                query[(id)kSecReturnData] = @YES;
                CFTypeRef value = NULL;
                OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &value);
                if (status == errSecSuccess) {
                    id data = CFBridgingRelease(value);
                    if (![data isKindOfClass:NSData.class]) {
                        fprintf(stderr, "swipterm-keychain: unexpected item value\n");
                        return 1;
                    }
                    [results addObject:@{@"data" : data}];
                } else if (status == errSecItemNotFound) {
                    [results addObject:@{}];
                } else {
                    return failStatus("read", status);
                }
            }
            NSData *output = [NSPropertyListSerialization dataWithPropertyList:results
                                                                        format:NSPropertyListXMLFormat_v1_0
                                                                       options:0
                                                                         error:&error];
            if (!output) {
                fprintf(stderr, "swipterm-keychain: %s\n", error.localizedDescription.UTF8String);
                return 1;
            }
            if (![NSFileHandle.fileHandleWithStandardOutput writeData:output error:&error]) {
                fprintf(stderr, "swipterm-keychain: %s\n", error.localizedDescription.UTF8String);
                return 1;
            }
            return 0;
        }

        if ([action isEqualToString:@"set"]) {
            for (id entry in items) {
                if (![entry isKindOfClass:NSDictionary.class]) {
                    fprintf(stderr, "swipterm-keychain: invalid item\n");
                    return 2;
                }
                NSMutableDictionary *query = baseQuery(entry);
                NSData *data = entry[@"data"];
                if (!query || ![data isKindOfClass:NSData.class]) {
                    fprintf(stderr, "swipterm-keychain: invalid item\n");
                    return 2;
                }
                OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
                if (status != errSecSuccess && status != errSecItemNotFound) {
                    return failStatus("delete", status);
                }
                query[(id)kSecValueData] = data;
                status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
                if (status != errSecSuccess) {
                    return failStatus("add", status);
                }
            }
            return 0;
        }

        if ([action isEqualToString:@"delete"]) {
            for (id entry in items) {
                if (![entry isKindOfClass:NSDictionary.class]) {
                    fprintf(stderr, "swipterm-keychain: invalid item\n");
                    return 2;
                }
                NSMutableDictionary *query = baseQuery(entry);
                if (!query) {
                    fprintf(stderr, "swipterm-keychain: invalid item\n");
                    return 2;
                }
                OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
                if (status != errSecSuccess && status != errSecItemNotFound) {
                    return failStatus("delete", status);
                }
            }
            return 0;
        }

        fprintf(stderr, "swipterm-keychain: unknown action\n");
        return 2;
    }
}
