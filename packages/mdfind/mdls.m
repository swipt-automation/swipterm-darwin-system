#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <getopt.h>

static void usage(void) {
    puts("\n"
         "usage: mdls [-attr attr] [-raw [-nullMarker markerString]] [-plist file] path\n"
         "list the values of one or all the attributes of the specified file\n"
         "  -attr        -n : fetch specific attribute\n"
         "  -raw         -r : don't print attribute names before values\n"
         "  -nullMarker  -m : substitute this string for null attributes in raw mode\n"
         "  -plist       -p : output attributes in XML format to file. Use - to write to stdout\n"
         "                option -plist is incompatible with options -raw, -nullMarker, and -attr\n"
         "example:  mdls  ~/Pictures/Birthday.jpg\n"
         "example:  mdls  -attr Keyword ~/Pictures/Birthday.jpg\n");
}

static NSString *code_text(OSType code) {
    char characters[] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0};
    return [NSString stringWithCString:characters encoding:NSMacOSRomanStringEncoding];
}

static NSString *value_text(id value, bool quoted) {
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray<NSString *> *elements = [NSMutableArray array];
        for (id element in value) {
            [elements addObject:[@"    " stringByAppendingString:value_text(element, true)]];
        }
        return [NSString stringWithFormat:@"(\n%@\n)", [elements componentsJoinedByString:@",\n"]];
    }
    if (quoted && [value isKindOfClass:NSString.class]) {
        return [NSString stringWithFormat:@"\"%@\"", value];
    }
    return [value description];
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        const struct option options[] = {
            {"name", required_argument, NULL, 'n'},
            {"attr", required_argument, NULL, 'n'},
            {"raw", no_argument, NULL, 'r'},
            {"nullMarker", required_argument, NULL, 'm'},
            {"plist", required_argument, NULL, 'p'},
            {},
        };
        NSMutableOrderedSet<NSString *> *requested = [NSMutableOrderedSet orderedSet];
        const char *null_marker = "(null)", *plist = NULL;
        bool raw = false;
        int option;
        while ((option = getopt_long_only(argc, argv, "n:rm:p:", options, NULL)) != -1) {
            switch (option) {
                case 'n':
                    [requested addObject:@(optarg)];
                    break;
                case 'r':
                    raw = true;
                    break;
                case 'm':
                    null_marker = optarg;
                    break;
                case 'p':
                    plist = optarg;
                    break;
                default:
                    usage();
                    return EXIT_SUCCESS;
            }
        }
        if (optind == argc) {
            puts("mdls: no filename specified!");
            usage();
            return EXIT_FAILURE;
        }
        for (int index = optind; index < argc; index++) {
            char path[PATH_MAX];
            MDItemRef item =
                realpath(argv[index], path) != NULL ? MDItemCreate(NULL, (__bridge CFStringRef) @(path)) : NULL;
            if (item == NULL) {
                printf("%s: could not find %s.\n", argv[optind], argv[index]);
                return EXIT_FAILURE;
            }
            NSArray<NSString *> *names =
                requested.count > 0 ? requested.array : CFBridgingRelease(MDItemCopyAttributeNames(item));
            names = [names sortedArrayUsingSelector:@selector(compare:)];
            NSDictionary<NSString *, id> *values =
                CFBridgingRelease(MDItemCopyAttributes(item, (__bridge CFArrayRef)names));
            CFRelease(item);
            if (plist != NULL) {
                NSData *data = [NSPropertyListSerialization dataWithPropertyList:values
                                                                          format:NSPropertyListXMLFormat_v1_0
                                                                         options:0
                                                                           error:NULL];
                if (strcmp(plist, "-") == 0) {
                    fwrite(data.bytes, 1, data.length, stdout);
                } else if (![data writeToFile:@(plist) atomically:YES]) {
                    return EXIT_FAILURE;
                }
                continue;
            }
            int width = 0;
            for (NSString *name in names) {
                width = MAX(width, (int)name.length);
            }
            bool is_first = true;
            for (NSString *name in names) {
                id value = values[name];
                if ([name isEqualToString:@"kMDItemFSCreatorCode"] || [name isEqualToString:@"kMDItemFSTypeCode"]) {
                    value = code_text([value unsignedIntValue]);
                }
                NSString *text = value_text(value, !raw);
                if (raw) {
                    if (!is_first) {
                        putchar('\0');
                    }
                    fputs(text.UTF8String ?: null_marker, stdout);
                } else {
                    printf("%-*s = %s\n", width, name.UTF8String, text.UTF8String ?: "(null)");
                }
                is_first = false;
            }
        }
        return EXIT_SUCCESS;
    }
}
