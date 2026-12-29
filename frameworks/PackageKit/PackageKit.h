#pragma once

#import <Foundation/Foundation.h>
#include "payload.h"
#include "swipterm.h"

typedef NS_ENUM(NSInteger, PKInstallErrorCode) {
    PKInstallErrorAuthorizationRequired = 100,
    PKInstallErrorPackageNotSigned = 101,
    PKInstallErrorPackageUntrusted = 102,
    PKInstallErrorNewerSystemRequired = 104,
    PKInstallErrorInvalidSignature = 105,
    PKInstallErrorPackageInvalid = 106,
    PKInstallErrorInsufficientSpace = 107,
    PKInstallErrorNoPackages = 108,
    PKInstallErrorDistributionRequired = 109,
    PKInstallErrorExtractionFailed = 110,
    PKInstallErrorScriptFailed = 112,
    PKInstallErrorMoveFailed = 120,
};

typedef NS_ENUM(int, PKOverwriteAction) {
    PKOverwriteActionMerge = 0,
    // Replaces the whole bundle.
    PKOverwriteActionUpgrade = 1,
    // Merges into the bundle only if it exists.
    PKOverwriteActionUpdate = 2,
    // Replaces the whole bundle only if it exists.
    PKOverwriteActionAtomicUpdate = 3,
};

@class PKPackage;

SWIPTERM_EXPORT
@interface PKBundleComponentVersion : NSObject
@property(copy, readonly) NSString *shortVersionString;
@property(copy, readonly) NSString *bundleVersion;
@property(copy, readonly) NSString *sourceVersion;
@property(copy, readonly) NSString *buildVersion;
@property(readonly) NSDictionary<NSString *, NSString *> *attributeDictionary;
@property(readonly) NSString *combinedVersionString;
+ (instancetype)bundleComponentVersionWithOnDiskBundle:(NSBundle *)bundle;
+ (instancetype)bundleComponentVersionWithOnDiskCFBundle:(CFBundleRef)bundle;
+ (instancetype)bundleComponentVersionWithPackageAttributes:(NSDictionary *)attributes;
- (instancetype)initWithAttributes:(NSDictionary *)attributes forOnDiskComponent:(BOOL)onDisk;
- (instancetype)initWithCombinedVersionString:(NSString *)string forOnDiskComponent:(BOOL)onDisk;
- (instancetype)initWithShortVersionString:(NSString *)shortVersion
                             bundleVersion:(NSString *)bundleVersion
                             sourceVersion:(NSString *)sourceVersion
                              buildVersion:(NSString *)buildVersion
                        forOnDiskComponent:(BOOL)onDisk;
- (NSComparisonResult)compare:(PKBundleComponentVersion *)other;
- (NSComparisonResult)properCompare:(PKBundleComponentVersion *)other;
- (NSComparisonResult)compare:(PKBundleComponentVersion *)other withProperVersionOrdering:(BOOL)proper;
@end

@interface PKScript : NSObject
@property(copy) NSString *path;
@property NSTimeInterval timeout;
@end

SWIPTERM_EXPORT
@interface PKComponent : NSObject
@property(copy, readonly) NSString *identifier;
@property(weak) PKPackage *package;
@property BOOL relocatable;
@property BOOL strictIdentifier;
@property BOOL versionChecked;
@property(readonly) NSMutableDictionary<NSString *, PKScript *> *scripts;
- (instancetype)initWithIdentifier:(NSString *)identifier;
@end

SWIPTERM_EXPORT
@interface PKBundleComponent : PKComponent
@property(copy, readonly) NSString *bundlePath;
@property(readonly) NSString *bundleName;
@property(strong, readonly) PKBundleComponentVersion *bundleVersion;
@property PKOverwriteAction overwriteAction;
- (instancetype)initWithIdentifier:(NSString *)identifier
                 versionAttributes:(NSDictionary *)attributes
                        bundlePath:(NSString *)path;
@end

SWIPTERM_EXPORT
@interface PKPackageInfo : NSObject
@property(readonly) NSString *identifier;
@property(readonly) NSString *version;
@property(readonly) NSNumber *formatVersion;
@property(readonly) int authLevel;
@property(readonly) NSString *installLocation;
@property(readonly) NSString *systemVolumeGroupInstallLocation;
@property(readonly) NSString *minimumSystemVersion;
@property(readonly) NSString *contentType;
@property(readonly) BOOL requiresDistributionCheck;
@property(readonly) uint64_t payloadInstallSize;
@property(readonly) NSArray<NSString *> *groups;
@property(readonly) NSString *generatorVersion;
// Whether files have compressed data where the system supports it, or nil when the package does not tell.
@property(readonly) NSNumber *useHFSPlusCompression;
@property(readonly) BOOL preserveExtAttrs;
@property(readonly) BOOL preserveACLs;
// The path of a payload outside of the package, or nil.
@property(readonly) NSString *payloadExternalRoot;
- (instancetype)initWithData:(NSData *)data;
// The scripts of a package that belong to no bundle are those of a component without a bundle.
- (NSDictionary<NSString *, PKComponent *> *)componentsForPackage:(PKPackage *)package;
@property(readonly) NSString *looseComponentIdentifier;
// Paths, or prefixes of paths, that installing over an older package leaves alone.
@property(readonly) NSArray<NSString *> *retainedPaths;
@end

SWIPTERM_EXPORT
@interface PKPackage : NSObject <NSCopying>
@property(copy, readonly) NSURL *fileURL;
@property(readonly) NSString *packageIdentifier;
@property(readonly) NSString *packageVersion;
@property(strong, readonly) PKPackageInfo *packageInfo;
@property(readonly) NSArray<PKComponent *> *components;
@property(readonly) NSData *BOMData;
+ (instancetype)packageWithPath:(NSString *)path;
+ (instancetype)packageWithPath:(NSString *)path options:(NSDictionary *)options;
+ (instancetype)packageWithURL:(NSURL *)url;
+ (instancetype)packageWithURL:(NSURL *)url options:(NSDictionary *)options;
- (instancetype)initWithURL:(NSURL *)url options:(NSDictionary *)options;
- (PKComponent *)componentForIdentifier:(NSString *)identifier;
- (void)enumerateBundleComponentsUsingBlock:(void (^)(PKBundleComponent *component, PKBundleComponent *parent,
                                                      BOOL *stop))block;
@end

@interface PKPackage ()
@property(readonly) xar_t archive;
// The scripts of the package, without those of its bundles.
@property(readonly) PKComponent *looseComponent;
// The size of a member in the archive, or 0 when it is missing.
- (uint64_t)sizeOfMember:(NSString *)name;
- (payload *)openMember:(NSString *)name;
@end

SWIPTERM_EXPORT
@interface PKReceipt : NSObject
@property(readonly) NSString *packageIdentifier;
@property(readonly) NSString *packageVersion;
@property(readonly) NSArray<NSString *> *packageGroups;
@property(readonly) NSDate *installDate;
@property(readonly) NSString *installPrefixPath;
@property(readonly) NSString *installProcessName;
@property(readonly) NSString *installToken;
@property(readonly) NSArray<NSString *> *receiptStoragePaths;
+ (NSArray<PKReceipt *> *)receiptsOnVolumeAtPath:(NSString *)volume;
+ (NSArray<PKReceipt *> *)receiptsOnVolumeAtPath:(NSString *)volume matchingPackageIdentifier:(NSString *)identifier;
+ (NSArray<PKReceipt *> *)receiptsOnVolumeAtPath:(NSString *)volume
                      matchingPackageIdentifiers:(NSArray<NSString *> *)identifiers;
+ (instancetype)receiptWithIdentifier:(NSString *)identifier volume:(NSString *)volume;
- (instancetype)initWithBOMPath:(NSString *)path;
@end

@interface PKReceipt ()
@property(readonly) NSData *BOMData;
+ (NSString *)storageDirectoryOnVolume:(NSString *)volume appleSoftware:(BOOL)appleSoftware;
@end

SWIPTERM_EXPORT
@interface PKPackageSpecifier : NSObject
@property(strong, readonly) PKPackage *package;
@property(copy) NSString *prefixPath;
@property(copy) NSString *displayName;
@property(copy) NSNumber *authLevel;
@property NSInteger options;
- (instancetype)initWithPackage:(PKPackage *)package;
- (BOOL)hasInstallPackageOptions:(NSInteger)options;
@end

typedef NS_OPTIONS(NSInteger, PKInstallPackageOptions) {
    PKInstallPackageSkipPreinstallScripts = 1 << 0,
    PKInstallPackageSkipPostinstallScripts = 1 << 1,
    PKInstallPackageIgnoreDistributionCheck = 1 << 4,
};

@interface PKPackageSpecifier ()
// Where the package goes, relative to the destination of the request.
@property(readonly) NSString *resolvedPrefixPath;
@end

SWIPTERM_EXPORT
@interface PKInstallRequest : NSObject
@property(readonly) NSArray<PKPackage *> *packages;
@property(copy, readonly) NSArray<PKPackageSpecifier *> *packageSpecifiers;
@property(copy, readonly) NSString *destinationPath;
@property int minimumRequiredTrustLevel;
@property void *authorization;
+ (instancetype)requestWithPackages:(NSArray *)packages destination:(id)destination;
- (BOOL)authorizeForRight:(const char *)right allowingInteraction:(BOOL)interaction;
- (BOOL)performPreflightCheckReturningError:(NSError **)error;
- (BOOL)evaluateTrustReturningError:(NSError **)error;
@end

@interface PKInstallRequest ()
// Whether the trust evaluation found only software of Apple, whose files may replace those of the system.
@property(readonly) BOOL containsAppleSoftwareOnly;
@end

@protocol PKInstallClientDelegate <NSObject>
@optional
- (void)installClientDidBegin:(id)client;
- (void)installClient:(id)client
         currentState:(int)state
              package:(id)package
             progress:(double)progress
        timeRemaining:(double)remaining;
- (void)installClient:(id)client didFailWithError:(NSError *)error;
- (void)installClientDidFinish:(id)client;
@end

SWIPTERM_EXPORT
@interface PKInstallClient : NSObject
@property(strong, readonly) PKInstallRequest *request;
@property(copy, readonly) NSString *installToken;
+ (BOOL)registerAuthorization:(void *)authorization;
- (instancetype)initWithRequest:(PKInstallRequest *)request
                       delegate:(id<PKInstallClientDelegate>)delegate
                          error:(NSError **)error;
- (instancetype)initWithRequest:(PKInstallRequest *)request
                       delegate:(id<PKInstallClientDelegate>)delegate
                        options:(NSUInteger)options
                          error:(NSError **)error;
@end

// Installs the packages of a request, as installd does.
@interface PKInstallOperation : NSObject
@property(readonly) int state;
@property(strong, readonly) PKPackage *package;
// From 0 to 100.
@property(readonly) double progress;
- (instancetype)initWithRequest:(PKInstallRequest *)request token:(NSString *)token;
- (BOOL)run:(NSError **)error;
@end

NSError *install_error(PKInstallErrorCode code, PKPackage *package, NSDictionary *details);
// Removes the "./" or "/" that a path of a package starts with.
NSString *relative_path(NSString *path);
