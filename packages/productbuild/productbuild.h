#pragma once

#import <Foundation/Foundation.h>
#include "pack.h"

// Tells the progress, unless the user asked for none.
void report(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
[[noreturn]] void fail(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
// A path for a new file that goes away with the process.
NSString *temporary_path(NSString *name);

// A bundle that the product installs, with the package that contains it.
@interface BundleComponent : NSObject
@property(readonly) NSString *path;
@property(readonly) NSBundle *bundle;
@property(readonly) NSString *identifier;
@property(readonly) NSString *name;
// Where the bundle goes, unless that is where it is now.
@property(readonly) NSString *location;
@property(readonly) NSString *packageName;
// Without a version, a package has the version 0.
@property(readonly) NSString *packageVersion;
@property(readonly) uint64_t installSize;
@property(readonly) NSDictionary<NSString *, NSString *> *versionAttributes;
@property(readonly) NSData *packageInfo;
@property(readonly) NSString *payloadPath;
@property(readonly) NSString *bomPath;
- (instancetype)initWithPath:(NSString *)path location:(NSString *)location;
- (void)writePackageWithEncoding:(payload_encoding)encoding minimumSystemVersion:(NSString *)version;
@end

// What a product requires of the system, and the texts that describe it.
@interface Product : NSObject
@property(readonly) NSArray<BundleComponent *> *components;
@property(readonly) NSArray<NSString *> *minimumSystemVersions;
// Property lists for the Localizable.strings of each localization.
@property(readonly) NSDictionary<NSString *, NSDictionary *> *localizations;
- (BundleComponent *)addComponentAtPath:(NSString *)path location:(NSString *)location;
- (void)applyDefinition:(NSDictionary *)definition;
- (NSData *)distributionForInterface:(NSString *)interface
                          identifier:(NSString *)identifier
                             version:(NSString *)version;
// Of the last distribution, or nil when it allows all.
- (NSString *)supportedSystemVersions;
@end

typedef struct {
    NSString *scripts;
    NSString *plugins;
    NSString *symbolication;
    NSString *source_control_info;
    NSString *extra_signatures;
} product_content;

typedef struct {
    NSString *identity;
    NSString *keychain;
    NSArray<NSString *> *certificates;
    // Unset to let the certificate of the identity decide.
    NSNumber *timestamp;
    // The size to reserve, or 0.
    long size;
} product_signature;

void write_product(NSString *path, Product *product, NSData *distribution, const product_content *content,
                   const product_signature *signature);
