#import <AppKit/AppKit.h>
#include <stdarg.h>
#include <sys/stat.h>

static const char usage[] =
    "textutil: [command_option] [other_options] file...\n"
    "Command options are (-help is the default):\n"
    " -help          show this message and exit\n"
    " -info          display information about each file\n"
    " -convert fmt   convert each input file to format (txt, rtf, rtfd,\n"
    "                html, doc, docx, odt, or wordml)\n"
    " -cat fmt       concatenate input files into one output file\n"
    "There are some additional optional arguments:\n"
    " -extension ext alternate extension for all output files\n"
    " -output path   alternate file name for first output file\n"
    " -stdin         read from stdin instead of files\n"
    " -stdout        send first output file to stdout\n"
    " -encoding IANA_name|NSStringEncoding\n"
    "                encoding used for plain text or html output files\n"
    "                (default encoding is UTF-8)\n"
    " -inputencoding IANA_name|NSStringEncoding\n"
    "                encoding used to interpret plain text input files\n"
    "                (by default encoding will be detected from BOM)\n"
    " -format fmt    force input files to be interpreted in this format\n"
    " --             specifies that all further arguments are file names\n"
    "\n"
    " -prefixspaces n\n"
    "                number of spaces to indent nested html output\n"
    "\n"
    " -strip         do not copy metadata attributes to output files\n"
    " -title val     title metadata attribute for output files\n"
    " -author val    author metadata attribute for output files\n"
    " -subject val   subject metadata attribute for output files\n"
    " -keywords \"(val1, val2, ...)\"\n"
    "                keywords metadata attribute for output files\n"
    " -comment val   comment metadata attribute for output files\n"
    " -editor val    last editor metadata attribute for output files\n"
    " -company val   company metadata attribute for output files\n"
    " -creationtime yyyy-mm-ddThh:mm:ssZ\n"
    "                creation time metadata attribute for output files\n"
    " -modificationtime yyyy-mm-ddThh:mm:ssZ\n"
    "                modification time metadata attribute for output files\n";

[[noreturn]] static void fail(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "%s\n", message.UTF8String);
    exit(1);
}

static void report(NSString *action, NSString *file, NSError *error) {
    NSString *reason = error.localizedFailureReason ?: error.localizedDescription;
    fprintf(stderr, "Error %s %s.%s%s\n", action.UTF8String, file.UTF8String, reason ? "  " : "",
            reason.UTF8String ?: "");
}

// The options with a value, with what messages call one and several of them.
static NSDictionary<NSString *, NSArray<NSString *> *> *options(void) {
    return @{
        @"-output" : @[ @"output file name", @"output file destinations" ],
        @"-extension" : @[ @"extension", @"extensions" ],
        @"-encoding" : @[ @"output encoding", @"output encodings" ],
        @"-inputencoding" : @[ @"input encoding", @"input encodings" ],
        @"-format" : @[ @"input format", @"input formats" ],
        @"-prefixspaces" : @[ @"prefix value", @"prefix values" ],
        @"-title" : @[ @"title", @"titles" ],
        @"-author" : @[ @"author", @"authors" ],
        @"-subject" : @[ @"subject", @"subjects" ],
        @"-keywords" : @[ @"keyword list", @"keyword lists" ],
        @"-comment" : @[ @"comment", @"comments" ],
        @"-editor" : @[ @"editor", @"editors" ],
        @"-company" : @[ @"company", @"companies" ],
        @"-creationtime" : @[ @"creation time", @"creation times" ],
        @"-modificationtime" : @[ @"modification time", @"modification times" ],
    };
}

static NSAttributedStringDocumentType document_type(NSString *format) {
    return @{
        @"txt" : NSPlainTextDocumentType,
        @"rtf" : NSRTFTextDocumentType,
        @"rtfd" : NSRTFDTextDocumentType,
        @"html" : NSHTMLTextDocumentType,
        @"doc" : NSDocFormatTextDocumentType,
        @"docx" : NSOfficeOpenXMLTextDocumentType,
        @"odt" : NSOpenDocumentTextDocumentType,
        @"wordml" : NSWordMLTextDocumentType,
        @"webarchive" : NSWebArchiveTextDocumentType,
    }[format.lowercaseString];
}

static NSNumber *encoding(NSString *name) {
    NSInteger number = name.integerValue;
    if (!number) {
        CFStringEncoding named = CFStringConvertIANACharSetNameToEncoding((__bridge CFStringRef)name);
        number = named == kCFStringEncodingInvalidId ? 0 : (NSInteger)CFStringConvertEncodingToNSStringEncoding(named);
    }
    return number ? @(number) : nil;
}

static NSArray<NSString *> *keywords(NSString *list) {
    NSData *data = [list dataUsingEncoding:NSUTF8StringEncoding];
    id keywords = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    if (![keywords isKindOfClass:NSArray.class]) {
        fail(@"Invalid keyword list.");
    }
    return keywords;
}

static NSDate *date(NSString *text, NSString *name) {
    NSDate *date = text ? [[NSISO8601DateFormatter new] dateFromString:text] : nil;
    if (text && !date) {
        fail(@"Invalid %@.", name);
    }
    return date;
}

static NSArray<NSAttributedStringDocumentAttributeKey> *metadata_attributes(void) {
    return @[
        NSTitleDocumentAttribute, NSCompanyDocumentAttribute, NSCopyrightDocumentAttribute, NSSubjectDocumentAttribute,
        NSAuthorDocumentAttribute, NSKeywordsDocumentAttribute, NSCommentDocumentAttribute, NSEditorDocumentAttribute,
        NSCreationTimeDocumentAttribute, NSModificationTimeDocumentAttribute, NSManagerDocumentAttribute
    ];
}

// Information

static void print_information(NSString *file, NSAttributedString *text, NSDictionary *attributes) {
    printf("File:  %s\n", file.UTF8String);
    NSString *type = attributes[NSDocumentTypeDocumentAttribute];
    if (type) {
        NSString *name = @{
            NSPlainTextDocumentType : @"plain text",
            NSRTFTextDocumentType : @"rich text format (RTF)",
            NSRTFDTextDocumentType : @"rich text with graphics format (RTFD)",
            NSMacSimpleTextDocumentType : @"SimpleText format",
            NSHTMLTextDocumentType : @"HTML",
            NSDocFormatTextDocumentType : @"Word format",
            NSOfficeOpenXMLTextDocumentType : @"Office Open XML format",
            NSOpenDocumentTextDocumentType : @"Open Document format",
            NSWordMLTextDocumentType : @"Word XML format",
            NSWebArchiveTextDocumentType : @"web archive",
        }[type];
        printf("  Type:  %s\n", (name ?: type).UTF8String);
    }
    struct stat info;
    if (stat(file.fileSystemRepresentation, &info) == 0) {
        printf("  Size:  %lld byte%s\n", info.st_size, info.st_size == 1 ? "" : "s");
    }
    printf("  Length:  %lu character%s\n", text.length, text.length == 1 ? "" : "s");
    const struct {
        const char *name;
        NSAttributedStringDocumentAttributeKey key;
    } fields[] = {
        {"Title", NSTitleDocumentAttribute},
        {"Author", NSAuthorDocumentAttribute},
        {"Last Editor", NSEditorDocumentAttribute},
        {"Company", NSCompanyDocumentAttribute},
        {"Copyright", NSCopyrightDocumentAttribute},
        {"Subject", NSSubjectDocumentAttribute},
        {"Keywords", NSKeywordsDocumentAttribute},
        {"Comment", NSCommentDocumentAttribute},
        {"Created", NSCreationTimeDocumentAttribute},
        {"Last Modified", NSModificationTimeDocumentAttribute},
    };
    for (size_t index = 0; index < sizeof(fields) / sizeof(*fields); ++index) {
        id value = attributes[fields[index].key];
        if ([value isKindOfClass:NSArray.class]) {
            value = [value componentsJoinedByString:@", "];
        }
        if (value) {
            printf("  %s:  %s\n", fields[index].name, [value description].UTF8String);
        }
    }
    enum { MAXIMUM_LENGTH = 30 };
    NSUInteger end = 0, content_end = 0;
    [text.string getLineStart:nil end:&end contentsEnd:&content_end forRange:NSMakeRange(0, 0)];
    if (content_end > MAXIMUM_LENGTH || (content_end && end < text.length)) {
        printf("  Contents:  %s...\n",
               [text.string substringToIndex:MIN(content_end, MAXIMUM_LENGTH)].UTF8String);
    } else if (content_end) {
        printf("  Contents:  %s\n", text.string.UTF8String);
    }
}

// Output

// The writer of HTML returns a folder when the text has images, which go beside the file.
static NSData *extract_page(NSFileWrapper *folder, NSString *file) {
    static NSString *const page = @"index.html";
    NSDictionary<NSString *, NSFileWrapper *> *contents = folder.fileWrappers;
    for (NSString *name in contents) {
        if (file && ![name isEqualToString:page]) {
            NSString *path = [file.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
            [contents[name] writeToURL:[NSURL fileURLWithPath:path] options:0 originalContentsURL:nil error:nil];
        }
    }
    return contents[page].regularFileContents;
}

// Writes to the standard output without a path.
static void write_text(NSAttributedString *text, NSDictionary *attributes, NSString *file) {
    NSString *type = attributes[NSDocumentTypeDocumentAttribute];
    NSRange range = NSMakeRange(0, text.length);
    NSError *error = nil;
    NSFileWrapper *wrapper = nil;
    NSData *data = nil;
    if ([type isEqualToString:NSRTFDTextDocumentType] || [type isEqualToString:NSHTMLTextDocumentType]) {
        wrapper = [text fileWrapperFromRange:range documentAttributes:attributes error:&error];
        data = !wrapper.isDirectory                               ? wrapper.regularFileContents
               : [type isEqualToString:NSHTMLTextDocumentType] ? extract_page(wrapper, file)
                                                                  : nil;
    } else {
        data = [text dataFromRange:range documentAttributes:attributes error:&error];
    }
    bool written = false;
    if (file) {
        NSURL *url = [NSURL fileURLWithPath:file];
        written = data      ? [data writeToURL:url options:NSDataWritingAtomic error:&error]
                  : wrapper ? [wrapper writeToURL:url
                                          options:NSFileWrapperWritingAtomic
                              originalContentsURL:nil
                                            error:&error]
                            : false;
    } else if (data) {
        written = fwrite(data.bytes, 1, data.length, stdout) == data.length;
    }
    if (!written) {
        report(@"writing", file ?: @"to stdout", error);
        exit(1);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSMutableDictionary<NSString *, NSString *> *values = [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *files = [NSMutableArray array];
        NSString *command = nil, *format = nil;
        NSArray<NSString *> *unsupported = @[
            @"-font", @"-fontsize", @"-noload", @"-nostore", @"-baseurl", @"-timeout", @"-textsizemultiplier",
            @"-excludedelements"
        ];
        bool reads_input = false, writes_output = false, strips = false, ended = false;
        for (int index = 1; index < argc; ++index) {
            NSString *argument = @(argv[index]), *option = argument.lowercaseString;
            if (ended || ![argument hasPrefix:@"-"]) {
                [files addObject:argument];
            } else if ([option isEqualToString:@"--"]) {
                ended = true;
            } else if ([option isEqualToString:@"-stdin"]) {
                reads_input = true;
            } else if ([option isEqualToString:@"-stdout"]) {
                writes_output = true;
            } else if ([option isEqualToString:@"-strip"]) {
                strips = true;
            } else if ([@[ @"-info", @"-convert", @"-cat" ] containsObject:option]) {
                if (command) {
                    fail(@"Multiple commands specified.");
                }
                command = option;
                if (![option isEqualToString:@"-info"]) {
                    if (++index >= argc) {
                        fail(@"No output format specified.");
                    }
                    format = @(argv[index]).lowercaseString;
                    if (!document_type(format)) {
                        fail(@"Invalid output format.");
                    }
                    if ([format isEqualToString:@"webarchive"]) {
                        fail(@"The output format webarchive is not supported.");
                    }
                }
            } else if (options()[option]) {
                if (values[option]) {
                    fail(@"Multiple %@ specified.", options()[option].lastObject);
                }
                if (++index >= argc) {
                    fail(@"No %@ specified.", options()[option].firstObject);
                }
                values[option] = @(argv[index]);
            } else if ([unsupported containsObject:option]) {
                fail(@"The option %@ is not supported.", option);
            } else {
                fputs(usage, stdout);
                return 0;
            }
        }
        if (!command) {
            fputs(usage, stdout);
            return 0;
        }
        if (writes_output && values[@"-output"]) {
            fail(@"Multiple output file destinations specified.");
        }
        if (reads_input && files.count) {
            fail(@"Input files and stdin both specified.");
        }
        if (!reads_input && !files.count) {
            fail(@"No input files specified.");
        }

        NSMutableDictionary *reading = [NSMutableDictionary dictionary];
        if (values[@"-format"] && !(reading[NSDocumentTypeDocumentOption] = document_type(values[@"-format"]))) {
            fail(@"Invalid input format.");
        }
        reading[NSCharacterEncodingDocumentOption] =
            values[@"-inputencoding"] ? encoding(values[@"-inputencoding"]) : nil;
        NSMutableDictionary *writing = [NSMutableDictionary dictionary];
        writing[NSDocumentTypeDocumentAttribute] = format ? document_type(format) : nil;
        writing[NSCharacterEncodingDocumentAttribute] =
            values[@"-encoding"] ? encoding(values[@"-encoding"]) : @(NSUTF8StringEncoding);
        if (!writing[NSCharacterEncodingDocumentAttribute]) {
            fail(@"Invalid output encoding.");
        }
        NSString *spaces = values[@"-prefixspaces"] ?: @"2";
        if ([spaces rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].length) {
            fail(@"Invalid prefix value.");
        }
        writing[NSPrefixSpacesDocumentAttribute] = @(spaces.integerValue);
        writing[NSTitleDocumentAttribute] = values[@"-title"];
        writing[NSAuthorDocumentAttribute] = values[@"-author"];
        writing[NSSubjectDocumentAttribute] = values[@"-subject"];
        writing[NSCommentDocumentAttribute] = values[@"-comment"];
        writing[NSEditorDocumentAttribute] = values[@"-editor"];
        writing[NSCompanyDocumentAttribute] = values[@"-company"];
        writing[NSKeywordsDocumentAttribute] = values[@"-keywords"] ? keywords(values[@"-keywords"]) : nil;
        writing[NSCreationTimeDocumentAttribute] = date(values[@"-creationtime"], @"creation time");
        writing[NSModificationTimeDocumentAttribute] = date(values[@"-modificationtime"], @"modification time");

        bool concatenates = [command isEqualToString:@"-cat"];
        NSString *extension = values[@"-extension"] ?: [format isEqualToString:@"wordml"] ? @"xml" : format;
        NSMutableAttributedString *all = [NSMutableAttributedString new];
        NSMutableDictionary *output = nil;
        NSUInteger count = reads_input ? 1 : files.count;
        for (NSUInteger index = 0; index < count; ++index) {
            NSString *file = reads_input ? nil : files[index];
            NSDictionary *attributes = nil;
            NSError *error = nil;
            NSAttributedString *text = [NSAttributedString alloc];
            if (file) {
                text = [text initWithURL:[NSURL fileURLWithPath:file]
                                 options:reading
                      documentAttributes:&attributes
                                   error:&error];
            } else {
                text = [text initWithData:NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
                                  options:reading
                       documentAttributes:&attributes
                                    error:&error];
            }
            if (!text) {
                report(@"reading", file ?: @"from stdin", error);
                if (concatenates) {
                    return 1;
                }
                continue;
            }
            if (!format) {
                print_information(file ?: @"stdin", text, attributes);
                continue;
            }
            // Joined files have the attributes of the first one.
            if (!concatenates || !output) {
                output = [attributes mutableCopy];
                if (strips) {
                    [output removeObjectsForKeys:metadata_attributes()];
                }
                [output addEntriesFromDictionary:writing];
            }
            if (concatenates) {
                [all appendAttributedString:text];
                continue;
            }
            NSString *target =
                [(file ?: @"out").stringByDeletingPathExtension stringByAppendingPathExtension:extension];
            write_text(text, output, index ? target : writes_output ? nil : values[@"-output"] ?: target);
        }
        if (concatenates) {
            NSString *target = values[@"-output"] ?: [@"out" stringByAppendingPathExtension:extension];
            write_text(all, output, writes_output ? nil : target);
        }
    }
    return 0;
}
