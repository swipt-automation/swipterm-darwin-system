#import "PackageKit.h"
#include <sys/mount.h>
#include <unistd.h>
#include "signature.h"

SWIPTERM_EXPORT NSString *const PKInstallErrorDomain = @"PKInstallErrorDomain";

enum { DEFAULT_TRUST_LEVEL = 201, APPLE_TRUST_LEVEL = 500 };

static NSString *error_format(PKInstallErrorCode code) {
    switch (code) {
    case PKInstallErrorAuthorizationRequired:
        return @"Authorization is required to install the packages.";
    case PKInstallErrorPackageNotSigned:
        return @"The package “%@” is not signed.";
    case PKInstallErrorPackageUntrusted:
        return @"The package “%@” is untrusted.";
    case PKInstallErrorNewerSystemRequired:
        return @"The package “%@” requires a newer system version.";
    case PKInstallErrorInvalidSignature:
        return @"The package “%@” has an invalid signature.";
    case PKInstallErrorPackageInvalid:
        return @"The package “%@” is missing or invalid.";
    case PKInstallErrorInsufficientSpace:
        return @"There is not enough space available on “%@” to install the software. An additional %@ is required.";
    case PKInstallErrorNoPackages:
        return @"No packages were specified for install.";
    case PKInstallErrorDistributionRequired:
        return @"The package “%@” requires additional components and cannot be installed independently. Contact the "
               @"software manufacturer for assistance.";
    case PKInstallErrorExtractionFailed:
        return @"An error occurred while extracting files from the package “%@”.";
    case PKInstallErrorScriptFailed:
        return @"An error occurred while running scripts from the package “%@”.";
    case PKInstallErrorMoveFailed:
        return @"An unexpected error occurred while moving files to the final destination.";
    }
}

NSError *install_error(PKInstallErrorCode code, PKPackage *package, NSDictionary *details) {
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:details];
    if (package) {
        info[NSURLErrorKey] = package.fileURL;
        info[@"PKInstallPackageIdentifier"] = package.packageIdentifier;
    }
    if (!info[NSLocalizedDescriptionKey]) {
        info[NSLocalizedDescriptionKey] = [error_format(code)
            stringByReplacingOccurrencesOfString:@"%@"
                                      withString:package.fileURL.path.lastPathComponent ?: @""];
    }
    return [NSError errorWithDomain:PKInstallErrorDomain code:code userInfo:info];
}

@implementation PKPackageSpecifier

- (instancetype)initWithPackage:(PKPackage *)package {
    if ((self = [super init])) {
        _package = package;
    }
    return self;
}

- (BOOL)hasInstallPackageOptions:(NSInteger)options {
    return (_options & options) == options;
}

- (NSString *)resolvedPrefixPath {
    return relative_path(_prefixPath ?: _package.packageInfo.installLocation ?: @"/");
}

- (BOOL)isEqual:(id)other {
    return [other isKindOfClass:PKPackageSpecifier.class] &&
           [((PKPackageSpecifier *)other).package isEqual:_package] &&
           [((PKPackageSpecifier *)other).resolvedPrefixPath isEqual:self.resolvedPrefixPath];
}

- (NSUInteger)hash {
    return _package.hash;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ <package=%@, prefix=%@>", super.description, _package,
                                      self.resolvedPrefixPath];
}

@end

@implementation PKInstallRequest

+ (instancetype)requestWithPackages:(NSArray *)packages destination:(id)destination {
    NSString *path = [destination isKindOfClass:NSURL.class] ? [destination path] : destination;
    BOOL startupVolume = [path.stringByStandardizingPath isEqualToString:@"/"];
    NSMutableArray<PKPackageSpecifier *> *specifiers = [NSMutableArray array];
    for (id item in packages) {
        PKPackageSpecifier *specifier =
            [item isKindOfClass:PKPackage.class] ? [[PKPackageSpecifier alloc] initWithPackage:item] : item;
        NSString *location = specifier.package.packageInfo.systemVolumeGroupInstallLocation;
        if (startupVolume && location) {
            specifier.prefixPath = location;
        }
        [specifiers addObject:specifier];
    }
    PKInstallRequest *request = [self new];
    request->_packageSpecifiers = specifiers;
    request->_destinationPath = [path copy];
    request->_minimumRequiredTrustLevel = DEFAULT_TRUST_LEVEL;
    return request;
}

- (NSArray<PKPackage *> *)packages {
    return [_packageSpecifiers valueForKey:@"package"];
}

// Nothing installs with the authorization of another user. macOS has a daemon for that.
- (BOOL)authorizeForRight:(const char *)right allowingInteraction:(BOOL)interaction {
    (void)right;
    (void)interaction;
    return geteuid() == 0;
}

- (BOOL)performPreflightCheckReturningError:(NSError **)error {
    return [self checkPackages:error] && [self checkSpace:error] && [self evaluateTrustReturningError:error] &&
           [self checkSystem:error];
}

- (BOOL)checkPackages:(NSError **)error {
    if (!_packageSpecifiers.count) {
        if (error) {
            *error = install_error(PKInstallErrorNoPackages, nil, nil);
        }
        return NO;
    }
    return YES;
}

- (BOOL)checkSpace:(NSError **)error {
    uint64_t required = 0;
    for (PKPackageSpecifier *specifier in _packageSpecifiers) {
        required += specifier.package.packageInfo.payloadInstallSize;
    }
    struct statfs volume;
    if (statfs(_destinationPath.fileSystemRepresentation, &volume)) {
        return YES;
    }
    uint64_t available = volume.f_bavail * volume.f_bsize;
    if (required <= available) {
        return YES;
    }
    if (error) {
        NSString *missing = [NSByteCountFormatter stringFromByteCount:(long long)(required - available)
                                                           countStyle:NSByteCountFormatterCountStyleFile];
        NSURL *url = [NSURL fileURLWithPath:_destinationPath isDirectory:YES];
        *error = install_error(PKInstallErrorInsufficientSpace, nil, @{
            NSURLVolumeURLKey : url,
            NSLocalizedDescriptionKey :
                [NSString stringWithFormat:error_format(PKInstallErrorInsufficientSpace),
                                           [NSFileManager.defaultManager displayNameAtPath:_destinationPath], missing],
        });
    }
    return NO;
}

- (BOOL)evaluateTrustReturningError:(NSError **)error {
    int lowest = INT_MAX;
    for (PKPackageSpecifier *specifier in _packageSpecifiers) {
        PKPackage *package = specifier.package;
        trust_level level = archive_trust(package.archive, NULL);
        lowest = MIN(lowest, (int)level);
        if ((int)level >= _minimumRequiredTrustLevel) {
            continue;
        }
        if (error) {
            *error = install_error(level == TRUST_NOT_SIGNED          ? PKInstallErrorPackageNotSigned
                                   : level == TRUST_INVALID_SIGNATURE ? PKInstallErrorInvalidSignature
                                                                      : PKInstallErrorPackageUntrusted,
                                   package, nil);
        }
        return NO;
    }
    _containsAppleSoftwareOnly = _packageSpecifiers.count && lowest >= APPLE_TRUST_LEVEL;
    return YES;
}

- (BOOL)checkSystem:(NSError **)error {
    NSString *system =
        [NSDictionary dictionaryWithContentsOfFile:[_destinationPath stringByAppendingPathComponent:
                                                                         @"System/Library/CoreServices/"
                                                                         @"SystemVersion.plist"]][@"ProductVersion"];
    for (PKPackageSpecifier *specifier in _packageSpecifiers) {
        PKPackageInfo *info = specifier.package.packageInfo;
        PKInstallErrorCode code = 0;
        if (system && info.minimumSystemVersion &&
            [system compare:info.minimumSystemVersion options:NSNumericSearch] == NSOrderedAscending) {
            code = PKInstallErrorNewerSystemRequired;
        } else if (info.requiresDistributionCheck &&
                   ![specifier hasInstallPackageOptions:PKInstallPackageIgnoreDistributionCheck]) {
            code = PKInstallErrorDistributionRequired;
        }
        if (code) {
            if (error) {
                *error = install_error(code, specifier.package, nil);
            }
            return NO;
        }
    }
    return YES;
}

@end
