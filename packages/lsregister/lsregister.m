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

static const char usage[] =
    "lsregister: [OPTIONS] [ <path>... ]\n"
    "                      [ -apps <domain>[,domain]... ]\n"
    "                      [ -libs <domain>[,domain]... ]\n"
    "                      [ -all  <domain>[,domain]... ]\n"
    "\n"
    "Paths are searched for applications to register with the Launch Service database.\n"
    "Valid domains are \"system\", \"local\", \"network\" and \"user\". Domains can also\n"
    "be specified using only the first letter.\n"
    "\n"
    "  -r            Recursive directory scan, do not recurse into packages or invisible directories\n"
    "  -R            Recursive directory scan, descending into packages and invisible directories\n"
    "  -f            force-update registration even if mod date is unchanged\n"
    "  -trusted      Record the applications' code signatures as trusted\n"
    "  -u            unregister instead of register\n"
    "  -v            Display progress information\n"
    "  -dump [table] Display the registered applications after registration\n"
    "  -h            Display this help\n";

static int register_bundle(NSURL *url, NSUInteger options, bool remove) {
    CFURLRef ref = (__bridge CFURLRef)url;
    OSStatus status = remove ? _LSUnregisterURL(ref) : _LSRegisterURLWithOptions(ref, options);
    if (status == noErr || status == kLSNoRegistrationInfoErr) {
        return 0;
    }
    fprintf(stderr, "failed to scan %s: %d\n from spotlight", url.fileSystemRepresentation, (int)status);
    return 1;
}

static int register_tree(const char *path, NSUInteger options, bool remove, bool verbose, bool descend) {
    char *roots[] = {(char *)path, nullptr};
    FTS *fts = fts_open(roots, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nullptr);
    if (!fts) {
        warn("%s", path);
        return 1;
    }
    int failed = 0;
    FTSENT *entry;
    while ((entry = fts_read(fts))) {
        @autoreleasepool {
            if (entry->fts_info != FTS_D) {
                continue;
            }
            if (!descend && entry->fts_level != FTS_ROOTLEVEL && entry->fts_name[0] == '.') {
                fts_set(fts, entry, FTS_SKIP);
                continue;
            }
            NSURL *url = [NSURL fileURLWithFileSystemRepresentation:entry->fts_path isDirectory:YES relativeToURL:nil];
            bool app = [url.pathExtension.lowercaseString isEqual:@"app"];
            if (app || (entry->fts_level == FTS_ROOTLEVEL &&
                        [NSFileManager.defaultManager
                            fileExistsAtPath:[url.path stringByAppendingPathComponent:@"Contents/Info.plist"]])) {
                if (verbose) {
                    printf("%s\n", entry->fts_path);
                }
                failed |= register_bundle(url, options, remove);
            }
            if (!descend) {
                NSNumber *package = nil;
                [url getResourceValue:&package forKey:NSURLIsPackageKey error:nil];
                if (app || package.boolValue) {
                    fts_set(fts, entry, FTS_SKIP);
                }
            }
        }
    }
    fts_close(fts);
    return failed;
}

static void dump_field(const char *name, NSString *value) {
    if (value.length) {
        printf("%-27s %s\n", name, value.UTF8String);
    }
}

static void dump_database(void) {
    static const char separator[] = "--------------------------------------------------------------------------------";
    NSDictionary *registry = [NSUserDefaults.standardUserDefaults persistentDomainForName:@"com.apple.LaunchServices"];
    unsigned identifier = 0;
    for (NSString *path in [registry[@"LSRegisteredApplications"] sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *info =
            [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
        if (!info) {
            continue;
        }
        identifier += 4;
        NSString *name = path.lastPathComponent.stringByDeletingPathExtension;
        puts(separator);
        dump_field("bundle id:", [NSString stringWithFormat:@"%@ (0x%x)", name, identifier]);
        dump_field("path:", [NSString stringWithFormat:@"%@ (0x%x)", path, identifier]);
        dump_field("directory:", path.stringByDeletingLastPathComponent);
        dump_field("name:", info[@"CFBundleName"] ?: name);
        dump_field("displayName:", info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: name);
        dump_field("identifier:", info[@"CFBundleIdentifier"]);
        dump_field("version:", info[@"CFBundleVersion"]);
        if (info[@"CFBundleExecutable"]) {
            dump_field("executable:", [@"Contents/MacOS" stringByAppendingPathComponent:info[@"CFBundleExecutable"]]);
        }
        NSMutableArray *hashes = [NSMutableArray array];
        for (NSData *hash in registry[@"LSTrustedCodeSignatures"][path]) {
            NSMutableString *text = [NSMutableString string];
            for (NSUInteger i = 0; i < hash.length; ++i) {
                [text appendFormat:@"%02x", ((const unsigned char *)hash.bytes)[i]];
            }
            [hashes addObject:text];
        }
        dump_field("trustedCodeSignatures:", [hashes componentsJoinedByString:@", "]);
    }
    if (identifier) {
        puts(separator);
    }
}

static NSArray *domain_paths(const char *domains) {
    NSMutableArray *paths = [NSMutableArray array];
    for (NSString *domain in [@(domains) componentsSeparatedByString:@","]) {
        if ([domain hasPrefix:@"s"]) {
            [paths addObjectsFromArray:@[ @"/System/Applications", @"/System/Library/CoreServices" ]];
        } else if ([domain hasPrefix:@"l"]) {
            [paths addObject:@"/Applications"];
        } else if ([domain hasPrefix:@"n"]) {
            [paths addObject:@"/Network/Applications"];
        } else if ([domain hasPrefix:@"u"]) {
            [paths addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]];
        }
    }
    return paths;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSUInteger options = 0;
        bool recurse = false, descend = false, verbose = false, dump = false, remove = false;
        NSMutableArray *paths = [NSMutableArray array], *domains = [NSMutableArray array];
        for (int i = 1; i < argc; ++i) {
            const char *arg = argv[i];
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
                if (i + 1 < argc && argv[i + 1][0] != '-' && access(argv[i + 1], F_OK)) {
                    ++i;
                }
            } else if (!strcmp(arg, "-apps") || !strcmp(arg, "-all")) {
                if (++i < argc) {
                    [domains addObjectsFromArray:domain_paths(argv[i])];
                }
            } else if (!strcmp(arg, "-libs") || !strcmp(arg, "-domain") || !strcmp(arg, "-lazy")) {
                ++i;
            } else if (!strcmp(arg, "-lint") || !strcmp(arg, "-gc") || !strcmp(arg, "-seed")) {
                continue;
            } else if (!strcmp(arg, "-kill")) {
                fputs("lsregister: The -kill option has been removed because it was dangerous and no longer useful.\n",
                      stderr);
                return 64;
            } else if (arg[0] == '-') {
                fputs(usage, stderr);
                return strcmp(arg, "-h") ? 255 : 0;
            } else {
                [paths addObject:@(arg)];
            }
        }
        if (argc == 1) {
            fputs(usage, stderr);
            return 1;
        }
        int status = 0;
        for (NSString *path in domains) {
            register_tree(path.fileSystemRepresentation, options, remove, verbose, false);
        }
        for (NSString *path in paths) {
            if (recurse) {
                status |= register_tree(path.fileSystemRepresentation, options, remove, verbose, descend);
            } else {
                status |= register_bundle([NSURL fileURLWithPath:path], options, remove);
            }
        }
        if (dump) {
            dump_database();
        }
        return status;
    }
}
