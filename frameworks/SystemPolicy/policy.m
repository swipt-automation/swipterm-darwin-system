#import <Foundation/Foundation.h>
#import "swipterm.h"

// Nothing assesses programs of the container before they run, which is the state that developer mode allows and that
// cannot be turned off.
SWIPTERM_EXPORT
@interface SPDeveloperPolicy : NSObject
@end

static BOOL fail(NSError **error) {
    if (error) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
    }
    return NO;
}

@implementation SPDeveloperPolicy

- (BOOL)isDeveloperModeEnabled {
    return YES;
}

- (BOOL)setDeveloperModeEnabled:(BOOL)enabled error:(NSError **)error {
    return enabled ? YES : fail(error);
}

- (BOOL)isDeveloperToolEnvironmentWithError:(NSError **)error {
    (void)error;
    return YES;
}

- (BOOL)registerDevelopmentTeamWithIdentifier:(NSString *)identifier error:(NSError **)error {
    return identifier.length ? YES : fail(error);
}

- (BOOL)unregisterDevelopmentTeamWithIdentifier:(NSString *)identifier error:(NSError **)error {
    (void)identifier;
    return fail(error);
}

- (id)createLocalDevelopmentCertificateForUser:(uid_t)user error:(NSError **)error {
    (void)user;
    fail(error);
    return nil;
}

- (BOOL)removeLocalDevelopmentCertificateForUser:(uid_t)user error:(NSError **)error {
    (void)user;
    return fail(error);
}

@end
