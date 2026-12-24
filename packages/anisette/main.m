#import "anisette.h"

#include <stdio.h>
#include <string.h>

static int fail(NSError *error) {
    fprintf(stderr, "swipterm-anisette: %s\n", error.localizedDescription.UTF8String);
    return 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *command = argc > 1 ? argv[1] : "";
        NSError *error = nil;
        NSDictionary *result;
        if (argc == 2 && strcmp(command, "status") == 0) {
            result = @{@"Server" : anisette_server(), @"Registered" : anisette_identity() ? @YES : @NO};
        } else if (argc == 2 && (strcmp(command, "headers") == 0 || strcmp(command, "renew") == 0)) {
            result = anisette_headers(strcmp(command, "renew") == 0, &error);
        } else if (argc == 3 && strcmp(command, "server") == 0) {
            return anisette_set_server(@(argv[2]), &error) ? 0 : fail(error);
        } else {
            fprintf(stderr, "usage: swipterm-anisette status | headers | renew | server <address>\n");
            return 2;
        }
        NSData *output = result ? [NSPropertyListSerialization dataWithPropertyList:result
                                                                             format:NSPropertyListXMLFormat_v1_0
                                                                            options:0
                                                                              error:&error]
                                : nil;
        return output && [NSFileHandle.fileHandleWithStandardOutput writeData:output error:&error] ? 0 : fail(error);
    }
}
