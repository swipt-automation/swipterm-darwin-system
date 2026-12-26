#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

static const char kUsage[] =
    "\n"
    "Usage: mdfind [-live] [-count] [-onlyin directory] [-name fileName | -s smartFolderName | query]\n"
    "list the files matching the query\n"
    "query can be an expression or a sequence of words\n"
    "\n"
    "\t-attr <attr>      Fetches the value of the specified attribute\n"
    "\t-count            Query only reports matching items count\n"
    "\t-onlyin <dir>     Search only within given directory\n"
    "\t-live             Query should stay active\n"
    "\t-name <name>      Search on file name only\n"
    "\t-reprint          Reprint results on live update\n"
    "\t-literal          Take the query as an expression\n"
    "\t-interpret        Take the query as words\n"
    "\t-s <name>         Show contents of smart folder <name>\n"
    "\t-0                Use NUL (``\\0'') as a path separator, for use with xargs -0.\n"
    "\n"
    "example:  mdfind image\n"
    "example:  mdfind -onlyin ~ image\n"
    "example:  mdfind -name stdlib.h\n"
    "example:  mdfind \"kMDItemAuthor == '*MyFavoriteAuthor*'\"\n"
    "example:  mdfind -live MyFavoriteAuthor\n";

static NSString *name_expression(NSString *name) {
    NSString *escaped = [[name stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\""
                                  withString:@"\\\""];
    return [NSString stringWithFormat:@"kMDItemFSName == \"*%@*\"cd", escaped];
}

static NSString *words_expression(NSArray<NSString *> *words) {
    NSMutableArray<NSString *> *expressions = [NSMutableArray array];
    for (NSString *word in words) {
        [expressions addObject:name_expression(word)];
    }
    return [expressions componentsJoinedByString:@" && "];
}

static void print_results(MDQueryRef query, NSArray<NSString *> *attributes, char separator) {
    for (CFIndex index = 0; index < MDQueryGetResultCount(query); index++) {
        MDItemRef item = (MDItemRef)MDQueryGetResultAtIndex(query, index);
        NSString *path = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemPath));
        fputs(path.UTF8String, stdout);
        for (NSString *attribute in attributes) {
            id value = CFBridgingRelease(MDItemCopyAttribute(item, (__bridge CFStringRef)attribute));
            printf("   %s = %s", attribute.UTF8String, [value description].UTF8String ?: "(null)");
        }
        putchar(separator);
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        bool live = false, counts = false, reprints = false, literal = false, interprets = false;
        char separator = '\n';
        NSString *name = nil, *folder = nil;
        NSMutableArray<NSString *> *scope = [NSMutableArray array], *attributes = [NSMutableArray array];
        NSMutableArray<NSString *> *words = [NSMutableArray array];
        for (int index = 1; index < argc; index++) {
            const char *option = argv[index], *value = argv[index + 1];
            if (option[0] != '-') {
                [words addObject:@(option)];
            } else if (strcmp(option, "-live") == 0) {
                live = true;
            } else if (strcmp(option, "-count") == 0) {
                counts = true;
            } else if (strcmp(option, "-reprint") == 0) {
                reprints = true;
            } else if (strcmp(option, "-literal") == 0) {
                literal = true;
            } else if (strcmp(option, "-interpret") == 0) {
                interprets = true;
            } else if (strcmp(option, "-0") == 0) {
                separator = '\0';
            } else if (strcmp(option, "-onlyin") == 0) {
                if (value == NULL) {
                    fputs("need a path with -onlyin option.\n", stderr);
                    return EXIT_FAILURE;
                }
                char path[PATH_MAX];
                [scope addObject:@(realpath(value, path) != NULL ? path : value)];
                index++;
            } else if (strcmp(option, "-name") == 0) {
                name = value != NULL ? @(value) : nil;
                index++;
            } else if (strcmp(option, "-s") == 0) {
                if (value == NULL) {
                    fputs("A smart folder name must be provided when using the -s option\n", stderr);
                    return EXIT_FAILURE;
                }
                folder = @(value);
                index++;
            } else if (strcmp(option, "-attr") == 0) {
                if (value == NULL) {
                    fputs("need an attribute name with -attr option.\n", stderr);
                    return EXIT_FAILURE;
                }
                [attributes addObject:@(value)];
                index++;
            } else {
                printf("Unknown option %s\n%s", option, kUsage);
                return EXIT_FAILURE;
            }
        }
        NSString *expression = [words componentsJoinedByString:@" "];
        if (folder != nil) {
            NSString *path =
                [NSHomeDirectory() stringByAppendingFormat:@"/Library/Saved Searches/%@.savedSearch", folder];
            NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
            expression = [NSDictionary dictionaryWithContentsOfURL:url error:NULL][@"RawQuery"];
            if (expression == nil) {
                fprintf(stderr, "Could not find smart folder %s\n", path.fileSystemRepresentation);
                return EXIT_FAILURE;
            }
        } else if (name != nil) {
            expression = name_expression(name);
        }
        if (expression.length == 0) {
            printf("mdfind: no query specified.\n%s", kUsage);
            return 5;
        }
        MDQueryRef query =
            interprets ? NULL : MDQueryCreate(kCFAllocatorDefault, (__bridge CFStringRef)expression, NULL, NULL);
        if (query == NULL && !literal && words.count > 0) {
            query = MDQueryCreate(kCFAllocatorDefault, (__bridge CFStringRef)words_expression(words), NULL, NULL);
        }
        if (query == NULL) {
            printf("Failed to create query for '%s'.\n", expression.UTF8String);
            return EXIT_FAILURE;
        }
        MDQuerySetSearchScope(
            query, (__bridge CFArrayRef)(scope.count > 0 ? scope : @[ (__bridge NSString *)kMDQueryScopeComputer ]), 0);
        MDQueryExecute(query, (CFOptionFlags)kMDQuerySynchronous | (live ? kMDQueryWantsUpdates : 0));
        if (counts) {
            printf("%ld\n", MDQueryGetResultCount(query));
        } else {
            print_results(query, attributes, separator);
        }
        if (live) {
            [NSNotificationCenter.defaultCenter
                addObserverForName:(__bridge NSString *)kMDQueryDidUpdateNotification
                            object:(__bridge id)query
                             queue:nil
                        usingBlock:^(NSNotification *) {
                            if (reprints) {
                                print_results(query, attributes, separator);
                            } else {
                                printf("Query update: %ld matches\n", MDQueryGetResultCount(query));
                            }
                            fflush(stdout);
                        }];
            fflush(stdout);
            CFRunLoopRun();
        }
        CFRelease(query);
        return EXIT_SUCCESS;
    }
}
