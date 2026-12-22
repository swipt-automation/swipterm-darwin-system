#import "store.h"

#include <Security/AuthSession.h>
#include <dlfcn.h>
#include <fcntl.h>

SEC OSStatus SessionGetInfo(SecuritySessionId requested, SecuritySessionId *identifier,
                            SessionAttributeBits *attributes) {
    void *host = dlopen("@host/System/Library/Frameworks/Security.framework/Versions/A/Security", RTLD_LAZY);
    typeof(&SessionGetInfo) native = host ? dlsym(host, "SessionGetInfo") : NULL;
    if (native) {
        return native(requested, identifier, attributes);
    }

    SecuritySessionId session = (SecuritySessionId)getsid(0);
    if (requested != callerSecuritySession && requested != session) {
        return errSessionInvalidId;
    }
    if (identifier) {
        *identifier = session;
    }
    if (attributes) {
        int tty = open("/dev/tty", O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
        *attributes = tty >= 0 ? sessionHasTTY : 0;
        if (tty >= 0) {
            close(tty);
        }
    }
    return errSecSuccess;
}
