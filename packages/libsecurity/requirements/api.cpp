#include "antlrplugin.h"
#include "drmaker.h"
#include <dlfcn.h>
#include "SecRequirementPriv.h"
#include "SecCodePriv.h"

using namespace Security;
using namespace Security::CodeSigning;

static OSStatus compile(CFStringRef text, SecCSFlags flags, CFTypeRef *result, std::string &message) {
    if (!text || !result) return errSecCSObjectRequired;
    if (flags & ~(kSecCSParseRequirement | kSecCSParseRequirementSet)) return errSecCSInvalidFlags;
    try {
        AntlrPlugin *parser = findAntlrPlugin();
        const BlobCore *blob;
        switch (flags) {
        case kSecCSParseRequirement:
            blob = parser->stringRequirement(cfString(text), message);
            break;
        case kSecCSParseRequirementSet:
            blob = parser->stringRequirements(cfString(text), message);
            break;
        default:
            blob = parser->stringGeneric(cfString(text), message);
            break;
        }
        if (!blob) return errSecCSReqInvalid;
        CFRef<CFDataRef> data = makeCFDataMalloc(*blob);
        if (blob->is<Requirement>()) {
            SecRequirementRef requirement;
            MacOSError::check(SecRequirementCreateWithData(data, 0, &requirement));
            *result = requirement;
        } else {
            *result = data.yield();
        }
        return errSecSuccess;
    } catch (const CommonError &e) {
        return e.osStatus();
    } catch (...) {
        return errSecCSInternalError;
    }
}

#pragma GCC visibility push(default)
OSStatus SecRequirementsCreateWithString(CFStringRef text, SecCSFlags flags, CFTypeRef *result, CFErrorRef *errors) {
    std::string message;
    OSStatus status = compile(text, flags, result, message);
    if (status && errors) {
        CFTempString description(message);
        const void *keys[] = {kSecCFErrorRequirementSyntax};
        const void *values[] = {description.get()};
        *errors = CFErrorCreateWithUserInfoKeysAndValues(nullptr, kCFErrorDomainOSStatus, status, keys, values,
                                                       message.empty() ? 0 : 1);
    }
    return status;
}

OSStatus SecRequirementCreateWithStringAndErrors(CFStringRef text, SecCSFlags flags, CFErrorRef *errors,
                                                SecRequirementRef *result) {
    if (flags || !result) {
        OSStatus status = flags ? errSecCSInvalidFlags : errSecCSObjectRequired;
        if (errors) *errors = CFErrorCreate(nullptr, kCFErrorDomainOSStatus, status, nullptr);
        return status;
    }
    CFTypeRef object;
    OSStatus status = SecRequirementsCreateWithString(text, kSecCSParseRequirement, &object, errors);
    if (!status) *result = SecRequirementRef(object);
    return status;
}

OSStatus SecRequirementCreateWithString(CFStringRef text, SecCSFlags flags, SecRequirementRef *result) {
    return SecRequirementCreateWithStringAndErrors(text, flags, nullptr, result);
}

OSStatus SecCodeCopyDesignatedRequirement(SecStaticCodeRef code, SecCSFlags flags, SecRequirementRef *result)
try {
    static auto host = [] {
        void *library = dlopen("@host/System/Library/Frameworks/Security.framework/Versions/A/Security", RTLD_LAZY);
        return library ? reinterpret_cast<decltype(&SecCodeCopyDesignatedRequirement)>(
            dlsym(library, "SecCodeCopyDesignatedRequirement")) : nullptr;
    }();
    if (!host) return errSecCSUnimplemented;
    OSStatus status = host(code, flags, result);
    if (status != errSecCSUnimplemented || flags) return status;

    // StaticCode::defaultDesignatedRequirement only builds certificate-based DRs on macOS.
    CFRef<CFDictionaryRef> info;
    MacOSError::check(SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info.aref()));
    CFStringRef identifier = CFStringRef(CFDictionaryGetValue(info, kSecCodeInfoIdentifier));
    CFArrayRef certs = CFArrayRef(CFDictionaryGetValue(info, kSecCodeInfoCertificates));
    if (!identifier || !certs || !CFArrayGetCount(certs)) return status;
    Requirement::Context context(certs, nullptr, nullptr, cfString(identifier), nullptr, nullptr,
                                 kSecCodeSignatureNoHash, false, nullptr, nullptr);
    CFRef<CFDataRef> data = makeCFDataMalloc(*DRMaker(context).make());
    return SecRequirementCreateWithData(data, 0, result);
} catch (const CommonError &e) {
    return e.osStatus();
} catch (...) {
    return errSecCSInternalError;
}
#pragma GCC visibility pop
