#pragma once

#import <Foundation/Foundation.h>
#import "PackageKit.h"

// What to install, which the scripts of a product decide for the volume to install on.
@interface Choice : NSObject
@property(readonly) NSString *identifier;
@property(readonly) NSString *title;
@property(readonly) NSString *summary;
@property(readonly) NSArray<Choice *> *children;
@property(readonly) NSArray<PKPackageSpecifier *> *packages;
@property(readonly) BOOL isVisible;
@property(readonly) BOOL isEnabled;
// 1, 0, or -1 when only some of the children are selected.
@property(readonly) NSInteger selection;
// In KB.
@property(readonly) uint64_t size;
@property(readonly) NSString *restartAction;
@end

@interface Distribution : NSObject
@property(readonly) NSString *title;
@property(readonly) NSArray<Choice *> *choices;
@property(readonly) BOOL allowsAnyVolume;
@property(readonly) BOOL allowsHome;
@property(readonly) BOOL allowsSystem;
// The packages of the choices that are selected.
@property(readonly) NSArray<PKPackageSpecifier *> *selectedPackages;
// What to do after the installation: None, or the name that a package gives it.
@property(readonly) NSString *restartAction;
// Returns nil when the archive is neither a product nor a package.
- (instancetype)initWithPath:(NSString *)path target:(NSString *)target language:(NSString *)language;
// Applies a list of changes, each of which toggles a choice or sets an attribute of one.
- (BOOL)applyChanges:(NSArray *)changes;
// Why the product cannot be installed, or nil.
- (NSString *)installationFailure;
- (NSString *)volumeFailure;
@end
