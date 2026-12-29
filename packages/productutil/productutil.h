#pragma once

#import <Foundation/Foundation.h>
#import "PackageKit.h"
#import "bom.h"

// A package that a distribution refers to.
@interface PackageReference : NSObject
@property(readonly) NSString *identifier;
// Where the package is, or nil.
@property(readonly) NSString *location;
// The path in the product, or nil when the package is elsewhere.
@property(readonly) NSString *path;
// The identifiers of the bundles that a search locates.
@property(readonly) NSSet<NSString *> *locatedBundles;
@end

@interface Choice : NSObject
@property(readonly) NSArray<Choice *> *children;
@property(readonly) NSArray<PackageReference *> *packages;
@property(readonly) NSString *customLocation;
@end

@interface Distribution : NSObject
// What the App Store installs, or nil without valid choices.
@property(readonly) Choice *choices;
@property(readonly) NSString *title;
@property(readonly) NSArray<NSDictionary<NSString *, NSString *> *> *systemVersions;
- (instancetype)initWithData:(NSData *)data;
// The attributes of all elements with a name together.
- (NSDictionary<NSString *, NSString *> *)attributesOfElements:(NSString *)name;
// An attribute of the last element at a path.
- (NSString *)attribute:(NSString *)attribute ofElement:(NSString *)path;
@end

// A bundle in a directory.
@interface DiskBundle : NSObject
// Relative to the directory.
@property(readonly) NSString *path;
@property(readonly) DiskBundle *parent;
@property(readonly) NSString *identifier;
@property(readonly) NSDictionary *info;
// Relative to the bundle.
@property(readonly) NSString *infoPath;
@property(readonly) NSDictionary *infoContent;
@property(readonly) PKBundleComponentVersion *version;
// The short versions that localizations have, which are only for display.
@property(readonly) NSDictionary<NSString *, NSString *> *localizedVersions;
- (instancetype)initWithPath:(NSString *)path in:(NSString *)directory parent:(DiskBundle *)parent;
// Returns the path of a resource relative to the bundle.
- (NSString *)pathOfResource:(NSString *)name type:(NSString *)type;
@end

// A package of an expanded product.
@interface ExpandedPackage : NSObject
@property(readonly) NSString *directory;
@property(readonly) PKPackageInfo *info;
@property(readonly) NSArray<PKComponent *> *components;
// Nil when the package has none.
@property(readonly) NSString *payload;
@property(readonly) NSData *bom;
// The files that the bill of materials lists, or nil without a valid one.
@property(readonly) NSArray<BOMFile *> *files;
// The bundles in the payload, those in others after them.
@property(readonly) NSArray<DiskBundle *> *bundles;
- (instancetype)initWithDirectory:(NSString *)directory;
@end

typedef struct {
    bool permissions;
    bool owner;
} checked_attributes;

NSDictionary *product_error(NSString *code, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
// These return the errors of the product at a path.
NSArray<NSDictionary *> *check_product(NSString *directory, Distribution *distribution, checked_attributes attributes);
// Also returns what the product contains.
NSArray<NSDictionary *> *summarize_product(NSString *directory, Distribution *distribution, NSDictionary **summary);
