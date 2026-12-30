#pragma once

#import <Foundation/Foundation.h>
#import "productbuild.h"
#import "xml.h"

// A bundle in the payload.
@interface PackagedBundle : NSObject
// Relative to the root of the payload.
@property(readonly) NSString *path;
@property(readonly) NSString *identifier;
@property(readonly) NSDictionary<NSString *, NSString *> *versionAttributes;
@property(readonly) NSString *shortVersion;
// What the installer does with the bundle, under the keys of a component property list.
@property(readonly) NSMutableDictionary<NSString *, id> *settings;
@property(readonly) NSMutableArray<PackagedBundle *> *children;
// Returns nil when there is no bundle at the path.
+ (instancetype)bundleAtPath:(NSString *)path root:(NSString *)root;
// The component and those below it, before them.
- (NSArray<PackagedBundle *> *)all;
- (NSDictionary *)propertyList;
@end

typedef bool (^path_filter)(const char *path);

// The outermost bundles below a directory, with those in them as their children.
NSArray<PackagedBundle *> *infer_components(NSString *root, path_filter exclude);
// Gives the bundles that a component property list knows the settings that it has for them.
void apply_settings(NSArray<PackagedBundle *> *components, NSArray *list);
NSArray<PackagedBundle *> *read_components(NSString *path, NSString *root);

typedef struct {
    NSString *identifier;
    NSString *version;
    NSString *location;
    NSString *minimum_version;
    NSString *authorization;
    bool preserves_attributes;
    bool large_payload;
    // The attributes of a PackageInfo to use for what else there is to say.
    NSDictionary<NSString *, NSString *> *template;
} package_properties;

// The PackageInfo. There is no payload without the number of its files.
XMLElement *package_info(const package_properties *properties, NSArray<PackagedBundle *> *components, NSNumber *file_count,
                         uint64_t size, NSString *scripts);
