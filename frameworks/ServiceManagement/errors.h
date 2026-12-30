#pragma once

#import <Foundation/Foundation.h>
#include <ServiceManagement/SMErrors.h>
#include <errno.h>

// The error numbers of launchd for a service that it does not have or that is disabled.
enum { NO_SERVICE = 113, DISABLED_SERVICE = 119 };

static inline NSInteger service_error_code(NSString *domain, int number) {
    switch (number) {
    case EPERM:
    case EACCES:
        return kSMErrorAuthorizationFailure;
    case ESRCH:
    case NO_SERVICE:
        return kSMErrorJobNotFound;
    case DISABLED_SERVICE:
        return [domain isEqual:@"SMAppServiceErrorDomain"] ? kSMErrorLaunchDeniedByUser : kSMErrorJobMustBeEnabled;
    case EINVAL:
        return kSMErrorInvalidPlist;
    case EEXIST:
        return kSMErrorAlreadyRegistered;
    default:
        return kSMErrorInternalFailure;
    }
}

static inline NSError *service_error(NSString *domain, int number) {
    NSError *cause = [NSError errorWithDomain:NSPOSIXErrorDomain code:number userInfo:nil];
    return [NSError errorWithDomain:domain
                               code:service_error_code(domain, number)
                           userInfo:@{NSUnderlyingErrorKey : cause}];
}
