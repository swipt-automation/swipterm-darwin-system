#pragma once

#import <Foundation/Foundation.h>
#include <xar/xar.h>
#include "pack.h"

// Tells the progress, unless the user asked for none.
void report(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
[[noreturn]] void fail(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
// A path for a new file that goes away with the process.
NSString *temporary_path(NSString *name);

// A package that the product contains.
@interface ProductComponent : NSObject
@property(readonly) NSString *identifier;
@property(readonly) NSString *packageName;
// Without a version, a package has the version 0.
@property(readonly) NSString *packageVersion;
// Where its files go, unless the package decides.
@property(readonly) NSString *location;
@property(readonly) uint64_t installSize;
// The attributes of the bundles that it installs, which include their paths.
@property(readonly) NSArray<NSDictionary<NSString *, NSString *> *> *bundles;
// Returns the reason of a failure.
- (NSString *)addToArchive:(xar_t)archive;
@end

// A package made of a bundle.
@interface BundleComponent : ProductComponent
@property(readonly) NSString *path;
@property(readonly) NSBundle *bundle;
@property(readonly) NSString *name;
- (instancetype)initWithPath:(NSString *)path location:(NSString *)location;
- (void)writePackageWithEncoding:(payload_encoding)encoding
                        segments:(bool)segments
            minimumSystemVersion:(NSString *)version;
@end

// A package made of all files in a directory.
@interface RootComponent : ProductComponent
- (instancetype)initWithPath:(NSString *)path location:(NSString *)location contentType:(NSString *)type;
// The segments of large files need a release of the system that joins them.
- (void)writePackageWithSegments:(bool)segments;
@end

// A package that exists.
@interface PackageComponent : ProductComponent
// Whether only a release of the system that joins the segments of large files can install it.
@property(readonly) bool segmented;
- (instancetype)initWithPath:(NSString *)path location:(NSString *)location;
@end

// What a product requires of the system, and the texts that describe it.
@interface Product : NSObject
@property(readonly) NSArray<ProductComponent *> *components;
@property(readonly) NSArray<NSString *> *minimumSystemVersions;
// Property lists for the Localizable.strings of each localization.
@property(readonly) NSDictionary<NSString *, NSDictionary *> *localizations;
- (BundleComponent *)addComponentAtPath:(NSString *)path location:(NSString *)location;
- (void)addComponent:(ProductComponent *)component;
- (void)applyDefinition:(NSDictionary *)definition;
// Requires a release of the system that joins the segments of large files.
- (void)requireSegments;
- (NSData *)distributionForInterface:(NSString *)interface
                          identifier:(NSString *)identifier
                             version:(NSString *)version;
// The distribution as a document to edit, which names the packages without including them.
- (NSData *)synthesizedDistributionForInterface:(NSString *)interface;
// Of the last distribution, or nil when it allows all.
- (NSString *)supportedSystemVersions;
@end

// A distribution that the user wrote, with the packages that its choices install.
@interface Distribution : NSObject
@property(readonly) NSArray<ProductComponent *> *components;
// Files of the resources that the distribution shows.
@property(readonly) NSArray<NSString *> *resources;
- (instancetype)initWithPath:(NSString *)path
                 packagePaths:(NSArray<NSString *> *)packagePaths
                    interface:(NSString *)interface;
- (NSData *)documentWithIdentifier:(NSString *)identifier version:(NSString *)version;
@end

typedef struct {
    NSString *resources;
    // Without any, the resources only have texts.
    NSArray<NSString *> *resource_names;
    NSString *scripts;
    NSString *plugins;
    NSString *symbolication;
    NSString *source_control_info;
    NSString *extra_signatures;
} product_content;

typedef struct {
    NSString *identity;
    // What the messages call the archive, which is a product without this.
    NSString *subject;
    NSString *keychain;
    NSArray<NSString *> *certificates;
    // Unset to let the certificate of the identity decide.
    NSNumber *timestamp;
    // The size to reserve, or 0.
    long size;
} product_signature;

void write_product(NSString *path, NSArray<ProductComponent *> *components,
                   NSDictionary<NSString *, NSDictionary *> *localizations, NSData *distribution,
                   const product_content *content, const product_signature *signature);
