/*
 Adapted from Darling, src/frameworks/CoreServices/src/LaunchServices/lsregister/lsregister.c (50579a09).

 Copyright (C) 2026 Lubos Dolezel

 Darling is free software: you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation, either version 3 of the License, or
 (at your option) any later version.

 Darling is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with Darling.  If not, see <http://www.gnu.org/licenses/>.
*/

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <err.h>
#include <fts.h>
#include <unistd.h>

extern OSStatus _LSRegisterURLWithOptions(CFURLRef url, NSUInteger options);
extern OSStatus _LSUnregisterURL(CFURLRef url);

static const char usage[] = "lsregister: [-f] [-r | -R] [-trusted] [-u] [-v] [-dump] <path>...\n"
                            "  -f         force-update registration\n"
                            "  -r         scan recursively, skipping packages and invisible directories\n"
                            "  -R         scan recursively, descending into packages and invisible directories\n"
                            "  -trusted   record the application's code signatures as trusted\n"
                            "  -u         unregister instead of register\n"
                            "  -v         display progress information\n"
                            "  -dump      show registered applications\n"
                            "  -h         display this help\n";

static int register_bundle(NSURL *url, NSUInteger options, bool remove, bool verbose) {
    CFURLRef ref = (__bridge CFURLRef)url;
    OSStatus status = remove ? _LSUnregisterURL(ref) : _LSRegisterURLWithOptions(ref, options);
    if (status != noErr) {
        if (verbose || status != kLSNoRegistrationInfoErr) {
            warnx("error %d %s %s", (int)status, remove ? "unregistering" : "registering",
                  url.fileSystemRepresentation);
        }
        return status != kLSNoRegistrationInfoErr;
    }
    if (verbose) {
        warnx("%s %s", remove ? "unregistered" : "registered", url.fileSystemRepresentation);
    }
    return 0;
}

static int register_tree(char *path, NSUInteger options, bool remove, bool verbose, bool descend) {
    char *roots[] = {path, nullptr};
    FTS *fts = fts_open(roots, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nullptr);
    if (!fts) {
        warn("%s", path);
        return 1;
    }
    int failed = 0;
    FTSENT *entry;
    while ((entry = fts_read(fts))) {
        @autoreleasepool {
            if (entry->fts_info == FTS_D) {
                NSURL *url = [NSURL fileURLWithFileSystemRepresentation:entry->fts_path
                                                            isDirectory:YES
                                                          relativeToURL:nil];
                bool app = [url.pathExtension.lowercaseString isEqual:@"app"];
                if (!descend && entry->fts_level != FTS_ROOTLEVEL && entry->fts_name[0] == '.') {
                    fts_set(fts, entry, FTS_SKIP);
                    continue;
                }
                if (app || (entry->fts_level == FTS_ROOTLEVEL &&
                            [NSFileManager.defaultManager
                                fileExistsAtPath:[url.path stringByAppendingPathComponent:@"Contents/Info.plist"]])) {
                    failed |= register_bundle(url, options, remove, verbose);
                }
                if (!descend) {
                    NSNumber *package = nil;
                    [url getResourceValue:&package forKey:NSURLIsPackageKey error:nil];
                    if (app || package.boolValue) {
                        fts_set(fts, entry, FTS_SKIP);
                    }
                }
            } else if (entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS) {
                warnx("%s: %s", entry->fts_path, strerror(entry->fts_errno));
                failed = 1;
            }
        }
    }
    fts_close(fts);
    return failed;
}

static void dump_database(void) {
    NSDictionary *registry = [NSUserDefaults.standardUserDefaults persistentDomainForName:@"com.apple.LaunchServices"];
    for (NSString *path in [registry[@"LSRegisteredApplications"] sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *info =
            [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
        if (!info) {
            continue;
        }
        printf("path:                       %s\n", path.fileSystemRepresentation);
        printf("identifier:                 %s\n", [info[@"CFBundleIdentifier"] UTF8String] ?: "-");
        NSArray *signatures = registry[@"LSTrustedCodeSignatures"][path];
        if (signatures.count) {
            printf("trustedCodeSignatures:      ");
            for (NSData *hash in signatures) {
                if (hash != signatures.firstObject) {
                    printf(", ");
                }
                for (NSUInteger i = 0; i < hash.length; ++i) {
                    printf("%02x", ((const unsigned char *)hash.bytes)[i]);
                }
            }
            printf("\n");
        }
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSUInteger options = 0;
        bool recurse = false, descend = false, verbose = false, dump = false, remove = false;
        int paths = 0;
        for (int i = 1; i < argc; ++i) {
            char *arg = argv[i];
            if (!strcmp(arg, "-f")) {
                options |= 1;
            } else if (!strcmp(arg, "-trusted")) {
                options |= 2;
            } else if (!strcmp(arg, "-R") || !strcmp(arg, "-r")) {
                recurse = true;
                descend = arg[1] == 'R';
            } else if (!strcmp(arg, "-u")) {
                remove = true;
            } else if (!strcmp(arg, "-v")) {
                verbose = true;
            } else if (!strcmp(arg, "-dump")) {
                dump = true;
            } else if (arg[0] == '-') {
                fputs(usage, stderr);
                return 255;
            } else {
                argv[++paths] = arg;
            }
        }
        if (argc == 1 || (remove && options)) {
            fputs(usage, stderr);
            return 1;
        }
        int status = 0;
        for (int i = 1; i <= paths; ++i) {
            if (recurse) {
                status |= register_tree(argv[i], options, remove, verbose, descend);
            } else if (access(argv[i], F_OK)) {
                warn("%s", argv[i]);
                status = 1;
            } else {
                NSURL *url = [NSURL fileURLWithFileSystemRepresentation:argv[i] isDirectory:YES relativeToURL:nil];
                status |= register_bundle(url, options, remove, verbose);
            }
        }
        if (dump) {
            dump_database();
        }
        return status;
    }
}
