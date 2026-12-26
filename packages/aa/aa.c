#include "swipterm.h"
#include <AppleArchive/AppleArchive.h>
#include <ctype.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <regex.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define DEFAULT_FIELDS "CLC,HLC,GID,UID,MOD,FLG,LNK,ACL,BTM,CTM,MTM,TYP,DAT,PAT,XAT,DEV"
#define ATTRIBUTE_FIELDS "UID,GID,MOD,FLG,MTM,BTM,CTM"
#define ALL_FIELDS DEFAULT_FIELDS ",SLC,SIZ,CKS,SH1,SH2,SH3,SH5,DUZ,IDX,IDZ,YEC,YAF"
#define MANIFEST_FIELDS "SH2,SIZ,IDX,IDZ"

typedef enum { kPathPrefix, kPathComponent, kPathExpression } RuleKind;

typedef struct {
    RuleKind kind;
    bool includes;
    const char *text;
    regex_t expression;
} Rule;

typedef struct {
    const char *input, *output, *directory, *subdirectory;
    bool names_output;
    AACompressionAlgorithm algorithm;
    size_t block_size;
    int threads, writer_threads;
    AAFlagSet flags;
    int verbosity;
    bool stays_on_volume, is_manifest, lists_json;
    AAFieldKeySet included, excluded;
    char types[UCHAR_MAX + 1];
    Rule *rules;
    size_t rule_count;
} Options;

static const struct {
    const char *name;
    AACompressionAlgorithm algorithm;
} kAlgorithms[] = {
    {"lzfse", AA_COMPRESSION_ALGORITHM_LZFSE}, {"lzma", AA_COMPRESSION_ALGORITHM_LZMA},
    {"lz4", AA_COMPRESSION_ALGORITHM_LZ4},     {"zlib", AA_COMPRESSION_ALGORITHM_ZLIB},
    {"raw", AA_COMPRESSION_ALGORITHM_NONE},    {"lzbitmap", AA_COMPRESSION_ALGORITHM_LZBITMAP},
};

static void usage(FILE *stream) {
    fputs("Usage: aa command <options>\n"
          "\n"
          "Commands:\n"
          "\n"
          "  archive                     archive the contents of a directory\n"
          "  extract                     extract files from an archive\n"
          "  list                        list the contents of an archive\n"
          "  convert                     convert an archive into another\n"
          "  manifest                    alias for 'archive -manifest'\n"
          "\n"
          "Options:\n"
          "\n"
          "  -v                          Increase verbosity\n"
          "  -h                          Show usage and quit\n"
          "  -i input_file               Input file, default is stdin\n"
          "  -o output_file              Output file, default is stdout\n"
          "  -d dir                      Directory to archive or extract to, default is current directory\n"
          "  -subdir subdir              Subdirectory of 'dir' to archive, included in the archived paths\n"
          "  -D dir_and_subdir           Set both 'dir' and 'subdir'\n"
          "  -p                          Name the destination after the source\n"
          "  -a algorithm                One of lzfse, lzma, zlib, lz4, lzbitmap, raw\n"
          "  -b block_size               Compression block size with an optional suffix b, k, m, g\n"
          "  -x                          Do not cross volume boundaries\n"
          "  -t n_threads                Number of compression threads\n"
          "  -wt n_threads               Number of writer threads\n"
          "  -enable-dedup               Extract files with the same data as clones\n"
          "  -enable-holes               Extract blocks of zeros as holes\n"
          "  -ignore-eperm               Ignore permission errors when setting attributes, the default\n"
          "  -manifest                   Store digests and sizes instead of file data\n"
          "  -list-format format         One of text, json\n"
          "\n"
          "Entry selection:\n"
          "\n"
          "  -include-path path          -exclude-path path\n"
          "  -include-path-list file     -exclude-path-list file\n"
          "  -include-regex expr         -exclude-regex expr\n"
          "  -exclude-name name\n"
          "  -include-field fields       -exclude-field fields\n"
          "  -include-type types         -exclude-type types\n",
          stream);
}

static size_t parse_size(const char *text) {
    char *end;
    unsigned long long size = strtoull(text, &end, 10);
    const char *suffixes = "bkmg";
    const char *suffix = *end != 0 ? strchr(suffixes, tolower(*end)) : suffixes;
    if (end == text || suffix == NULL || (*end != 0 && end[1] != 0) || size == 0) {
        errx(EXIT_FAILURE, "ERROR: invalid size: %s", text);
    }
    return (size_t)size << (10 * (suffix - suffixes));
}

static int parse_threads(const char *text) {
    char *end;
    long count = strtol(text, &end, 10);
    if (*text == 0 || *end != 0 || count <= 0 || count > INT_MAX) {
        errx(EXIT_FAILURE, "ERROR: invalid number of threads: %s", text);
    }
    return (int)count;
}

static void add_fields(AAFieldKeySet set, const char *names) {
    char *copy = strdup(names), *rest = copy, *name;
    while ((name = strsep(&rest, ",")) != NULL) {
        for (char *character = name; *character != 0; character++) {
            *character = (char)toupper(*character);
        }
        const char *value = strcmp(name, "ATTR") == 0  ? ATTRIBUTE_FIELDS
                            : strcmp(name, "ALL") == 0 ? ALL_FIELDS
                                                       : name;
        AAFieldKeySet keys = AAFieldKeySetCreateWithString(value);
        if (keys == NULL || AAFieldKeySetInsertKeySet(set, keys) < 0) {
            errx(EXIT_FAILURE, "ERROR: invalid field: %s", name);
        }
        AAFieldKeySetDestroy(keys);
    }
    free(copy);
}

static void add_rule(Options *options, RuleKind kind, bool includes, const char *text) {
    options->rules = realloc(options->rules, (options->rule_count + 1) * sizeof(*options->rules));
    Rule *rule = &options->rules[options->rule_count++];
    *rule = (Rule){.kind = kind, .includes = includes, .text = strdup(text)};
    if (kind == kPathExpression && regcomp(&rule->expression, text, REG_EXTENDED | REG_NOSUB) != 0) {
        errx(EXIT_FAILURE, "ERROR: invalid regular expression: %s", text);
    }
}

static void add_path_list(Options *options, bool includes, const char *path) {
    FILE *file = fopen(path, "r");
    if (file == NULL) {
        err(EXIT_FAILURE, "%s", path);
    }
    char *line = NULL;
    size_t capacity = 0;
    ssize_t length;
    while ((length = getline(&line, &capacity, file)) > 0) {
        if (line[length - 1] == '\n') {
            line[length - 1] = 0;
        }
        if (line[0] != 0) {
            add_rule(options, kPathPrefix, includes, line);
        }
    }
    free(line);
    fclose(file);
}

static void set_types(Options *options, bool includes, const char *types) {
    if (includes) {
        memset(options->types, 0, sizeof(options->types));
    }
    for (; *types != 0; types++) {
        options->types[toupper(*types)] = includes;
    }
}

static bool rule_matches(const Rule *rule, const char *path) {
    size_t length = strlen(rule->text);
    switch (rule->kind) {
        case kPathPrefix:
            return length == 0 || (strncmp(path, rule->text, length) == 0 &&
                                   (path[length] == 0 || path[length] == '/' || rule->text[length - 1] == '/'));
        case kPathComponent:
            for (const char *match = strstr(path, rule->text); match != NULL; match = strstr(match + 1, rule->text)) {
                if ((match == path || match[-1] == '/') && (match[length] == 0 || match[length] == '/')) {
                    return true;
                }
            }
            return false;
        case kPathExpression:
            return regexec(&rule->expression, path, 0, NULL, 0) == 0;
    }
}

static bool path_is_selected(const Options *options, const char *path) {
    bool has_inclusion = false, included = false;
    for (size_t index = 0; index < options->rule_count; index++) {
        const Rule *rule = &options->rules[index];
        if (!rule->includes && rule_matches(rule, path)) {
            return false;
        }
        has_inclusion |= rule->includes;
        included = included || (rule->includes && rule_matches(rule, path));
    }
    return included || !has_inclusion;
}

static bool entry_is_selected(const Options *options, AAHeader header) {
    uint64_t type = 0;
    int index = AAHeaderGetKeyIndex(header, AA_FIELD_TYP);
    if (index >= 0) {
        AAHeaderGetFieldUInt(header, (uint32_t)index, &type);
    }
    char path[PATH_MAX] = "";
    index = AAHeaderGetKeyIndex(header, AA_FIELD_PAT);
    if (index >= 0) {
        AAHeaderGetFieldString(header, (uint32_t)index, sizeof(path), path, NULL);
    }
    return options->types[type & UCHAR_MAX] && path_is_selected(options, path);
}

static int select_entry(void *context, AAEntryMessage message, const char *path, void *data) {
    const Options *options = context;
    switch (message) {
        case AA_ENTRY_MESSAGE_SEARCH_EXCLUDE: {
            char absolute[PATH_MAX];
            struct stat status;
            snprintf(absolute, sizeof(absolute), "%s/%s", options->directory, path);
            if (lstat(absolute, &status) != 0) {
                return 0;
            }
            // In the order of S_IFMT.
            return !options->types[(unsigned char)"?PC?D?B?F?L?S???"[(status.st_mode & S_IFMT) >> 12]] ||
                   !path_is_selected(options, path);
        }
        case AA_ENTRY_MESSAGE_EXTRACT_BEGIN:
        case AA_ENTRY_MESSAGE_CONVERT_EXCLUDE:
            return !entry_is_selected(options, data);
        case AA_ENTRY_MESSAGE_SEARCH_FAIL:
        case AA_ENTRY_MESSAGE_EXTRACT_FAIL:
            warnx("%s: %s failed", path, message == AA_ENTRY_MESSAGE_SEARCH_FAIL ? "search" : "extract");
            return 1;
        default:
            return 0;
    }
}

static AAByteStream open_stream(const char *path, int standard_fd) {
    bool output = standard_fd == STDOUT_FILENO;
    int fd = standard_fd;
    if (path != NULL) {
        fd = open(path, output ? O_RDWR | O_CREAT | O_TRUNC : O_RDONLY, 0644);
    }
    AAByteStream stream = fd < 0 ? NULL : AAFileStreamOpenWithFD(fd, path != NULL);
    if (stream == NULL) {
        warn("Error creating %s stream: %s", output ? "output" : "input", path ?: (output ? "stdout" : "stdin"));
        if (fd >= 0 && path != NULL) {
            close(fd);
        }
    }
    return stream;
}

// An archive being written, from the encoder down to the file.
typedef struct {
    AAByteStream file, compressed;
    AAArchiveStream encoder;
} Writer;

static bool writer_open(Writer *writer, const Options *options) {
    writer->file = open_stream(options->output, STDOUT_FILENO);
    AAByteStream stream = writer->file;
    if (stream != NULL && options->algorithm != AA_COMPRESSION_ALGORITHM_NONE) {
        stream = writer->compressed = AACompressionOutputStreamOpen(stream, options->algorithm, options->block_size,
                                                                    options->flags, options->threads);
    }
    writer->encoder =
        stream != NULL ? AAEncodeArchiveOutputStreamOpen(stream, NULL, NULL, options->flags, options->threads) : NULL;
    return writer->encoder != NULL;
}

static bool writer_close(Writer *writer, const Options *options, bool success) {
    success = AAArchiveStreamClose(writer->encoder) == 0 && success;
    success = AAByteStreamClose(writer->compressed) == 0 && success;
    success = AAByteStreamClose(writer->file) == 0 && success;
    if (!success && writer->file != NULL && options->output != NULL) {
        unlink(options->output);
    }
    return success;
}

typedef struct {
    AAByteStream file, decompressed;
    AAArchiveStream decoder;
} Reader;

static bool reader_open(Reader *reader, const Options *options, AAFlagSet flags) {
    reader->file = open_stream(options->input, STDIN_FILENO);
    // Archives may also be stored without compression.
    struct stat status;
    uint32_t magic = 0;
    bool is_raw = options->input != NULL && stat(options->input, &status) == 0 && S_ISREG(status.st_mode) &&
                  reader->file != NULL && AAByteStreamPRead(reader->file, &magic, sizeof(magic), 0) == sizeof(magic) &&
                  (memcmp(&magic, "AA01", sizeof(magic)) == 0 || memcmp(&magic, "YAA1", sizeof(magic)) == 0);
    AAByteStream stream = reader->file;
    if (stream != NULL && !is_raw) {
        stream = reader->decompressed = AADecompressionInputStreamOpen(stream, flags, options->threads);
    }
    reader->decoder =
        stream != NULL ? AADecodeArchiveInputStreamOpen(stream, NULL, NULL, flags, options->threads) : NULL;
    return reader->decoder != NULL;
}

static void reader_close(Reader *reader) {
    AAArchiveStreamClose(reader->decoder);
    AAByteStreamClose(reader->decompressed);
    AAByteStreamClose(reader->file);
}

static bool archive(const Options *options) {
    AAFlagSet flags = options->flags | (options->stays_on_volume ? 0 : AA_FLAG_CROSS_VOLUME_BOUNDARIES);
    char host[PATH_MAX];
    if (!swipterm_path_to_host(options->directory, host, true)) {
        warn("resolving target directory");
        return false;
    }
    AAPathList paths = AAPathListCreateWithDirectoryContents(host, options->subdirectory, (void *)options, select_entry,
                                                             flags, options->threads);
    AAFieldKeySet fields = AAFieldKeySetCreateWithString(DEFAULT_FIELDS);
    if (options->is_manifest) {
        AAFieldKeySetRemoveKey(fields, AA_FIELD_DAT);
        add_fields(fields, MANIFEST_FIELDS);
    }
    AAFieldKeySetRemoveKeySet(fields, options->excluded);
    AAFieldKeySetInsertKeySet(fields, options->included);
    // These identify the entry.
    add_fields(fields, "TYP,PAT,LNK,DEV");
    Writer writer = {};
    bool success = paths != NULL && writer_open(&writer, options) &&
                   AAArchiveStreamWritePathList(writer.encoder, paths, fields, host, (void *)options, select_entry,
                                                flags, options->threads) == 0;
    AAFieldKeySetDestroy(fields);
    AAPathListDestroy(paths);
    return writer_close(&writer, options, success);
}

static bool extract(const Options *options) {
    char host[PATH_MAX];
    if ((mkdir(options->directory, 0777) != 0 && errno != EEXIST) ||
        !swipterm_path_to_host(options->directory, host, true)) {
        warn("%s", options->directory);
        return false;
    }
    Reader reader = {};
    AAArchiveStream extractor = NULL;
    bool success = reader_open(&reader, options, options->flags);
    if (success) {
        extractor = AAExtractArchiveOutputStreamOpen(host, (void *)options, select_entry, options->flags,
                                                     options->writer_threads);
        success = extractor != NULL &&
                  AAArchiveStreamProcess(reader.decoder, extractor, NULL, NULL, options->flags, options->threads) >= 0;
    }
    success = AAArchiveStreamClose(extractor) == 0 && success;
    reader_close(&reader);
    return success;
}

static bool convert(const Options *options) {
    Reader reader = {};
    Writer writer = {};
    AAArchiveStream converter = NULL;
    AAFieldKeySet included = AAFieldKeySetClone(options->included), excluded = AAFieldKeySetClone(options->excluded);
    if (options->is_manifest) {
        add_fields(included, MANIFEST_FIELDS);
        AAFieldKeySetInsertKey(excluded, AA_FIELD_DAT);
    }
    bool success =
        reader_open(&reader, options, options->flags | AA_FLAG_DECODE_INSERT_IDX) && writer_open(&writer, options);
    if (success) {
        converter = AAConvertArchiveOutputStreamOpen(writer.encoder, included, excluded, (void *)options, select_entry,
                                                     options->flags, options->threads);
        success = converter != NULL &&
                  AAArchiveStreamProcess(reader.decoder, converter, NULL, NULL, options->flags, options->threads) >= 0;
    }
    AAFieldKeySetDestroy(included);
    AAFieldKeySetDestroy(excluded);
    success = AAArchiveStreamClose(converter) == 0 && success;
    reader_close(&reader);
    return writer_close(&writer, options, success);
}

static void print_json_string(const char *text) {
    putchar('"');
    for (; *text != 0; text++) {
        unsigned char character = (unsigned char)*text;
        if (character == '"' || character == '\\') {
            printf("\\%c", character);
        } else if (character < ' ') {
            printf("\\u%04x", character);
        } else {
            putchar(character);
        }
    }
    putchar('"');
}

static void print_field(AAHeader header, uint32_t index, bool json) {
    AAFieldKey key = AAHeaderGetFieldKey(header, index);
    char name[sizeof(key.skey) + 1] = "";
    memcpy(name, key.skey, sizeof(key.skey));
    name[strlen("TYP")] = 0;
    if (json) {
        printf("    \"%s\": ", name);
    } else if (key.ikey != AA_FIELD_TYP.ikey) {
        printf(" %s", name);
    }
    const char *separator = json ? "" : "=";
    switch (AAHeaderGetFieldType(header, index)) {
        case AA_FIELD_TYPE_FLAG:
            fputs(json ? "true" : "", stdout);
            break;
        case AA_FIELD_TYPE_UINT: {
            uint64_t value = 0;
            AAHeaderGetFieldUInt(header, index, &value);
            if (key.ikey == AA_FIELD_TYP.ikey) {
                printf(json ? "\"%c\"" : "%c", (int)value);
            } else if (key.ikey == AA_FIELD_MOD.ikey && !json) {
                printf("=0%04llo", value);
            } else if (key.ikey == AA_FIELD_FLG.ikey && !json) {
                printf("=0x%08llx", value);
            } else {
                printf("%s%llu", separator, value);
            }
            break;
        }
        case AA_FIELD_TYPE_STRING: {
            char value[PATH_MAX] = "";
            AAHeaderGetFieldString(header, index, sizeof(value), value, NULL);
            if (json) {
                print_json_string(value);
            } else {
                printf("=%s", value);
            }
            break;
        }
        case AA_FIELD_TYPE_HASH: {
            AAHashFunction function = 0;
            uint8_t value[64] = {};
            AAHeaderGetFieldHash(header, index, sizeof(value), &function, value);
            const size_t sizes[] = {
                [AA_HASH_FUNCTION_CRC32] = 4,   [AA_HASH_FUNCTION_SHA1] = 20,   [AA_HASH_FUNCTION_SHA256] = 32,
                [AA_HASH_FUNCTION_SHA384] = 48, [AA_HASH_FUNCTION_SHA512] = 64,
            };
            size_t size = function < sizeof(sizes) / sizeof(*sizes) ? sizes[function] : 0;
            fputs(json ? "\"" : "=", stdout);
            for (size_t byte = 0; byte < size; byte++) {
                printf("%02x", value[byte]);
            }
            fputs(json ? "\"" : "", stdout);
            break;
        }
        case AA_FIELD_TYPE_TIMESPEC: {
            struct timespec value = {};
            AAHeaderGetFieldTimespec(header, index, &value);
            printf("%s%ld.%09ld", separator, value.tv_sec, value.tv_nsec);
            break;
        }
        case AA_FIELD_TYPE_BLOB: {
            uint64_t size = 0, offset = 0;
            AAHeaderGetFieldBlob(header, index, &size, &offset);
            printf(json ? "%llu" : "[%llu]", size);
            break;
        }
    }
}

static bool list(const Options *options) {
    Reader reader = {};
    if (!reader_open(&reader, options, options->flags)) {
        reader_close(&reader);
        return false;
    }
    AAHeader header = NULL;
    int result;
    bool is_first = true;
    while ((result = AAArchiveStreamReadHeader(reader.decoder, &header)) > 0) {
        if (!entry_is_selected(options, header)) {
            continue;
        }
        if (options->lists_json) {
            fputs(is_first ? "[\n  {\n" : ",\n  {\n", stdout);
        } else if (options->verbosity == 0) {
            char path[PATH_MAX] = "";
            int index = AAHeaderGetKeyIndex(header, AA_FIELD_PAT);
            if (index >= 0) {
                AAHeaderGetFieldString(header, (uint32_t)index, sizeof(path), path, NULL);
            }
            puts(path);
            continue;
        }
        bool is_first_field = true;
        for (uint32_t index = 0; index < AAHeaderGetFieldCount(header); index++) {
            AAFieldKey key = AAHeaderGetFieldKey(header, index);
            if (key.ikey != AA_FIELD_TYP.ikey && key.ikey != AA_FIELD_PAT.ikey &&
                AAFieldKeySetContainsKey(options->excluded, key) > 0 &&
                AAFieldKeySetContainsKey(options->included, key) <= 0) {
                continue;
            }
            fputs(options->lists_json && !is_first_field ? ",\n" : "", stdout);
            print_field(header, index, options->lists_json);
            is_first_field = false;
        }
        fputs(options->lists_json ? "\n  }" : "\n", stdout);
        is_first = false;
    }
    if (options->lists_json) {
        puts(is_first ? "[\n]" : "\n]");
    }
    AAHeaderDestroy(header);
    reader_close(&reader);
    return result == 0;
}

static char *path_with_suffix(const char *path, const char *suffix) {
    char *result;
    asprintf(&result, "%s%s", path, suffix);
    return result;
}

static bool set_switch(Options *options, const char *name) {
    const struct {
        const char *name;
        AAFlagSet flag;
        bool sets;
    } flags[] = {
        {"-enable-dedup", AA_FLAG_EXTRACT_NO_AUTO_DEDUP, false},
        {"-no-enable-dedup", AA_FLAG_EXTRACT_NO_AUTO_DEDUP, true},
        {"-enable-holes", AA_FLAG_EXTRACT_NO_AUTO_SPARSE, false},
        {"-no-enable-holes", AA_FLAG_EXTRACT_NO_AUTO_SPARSE, true},
        {"-ignore-eperm", AA_FLAG_IGNORE_EPERM, true},
        {"-no-ignore-eperm", AA_FLAG_IGNORE_EPERM, false},
    };
    for (size_t index = 0; index < sizeof(flags) / sizeof(*flags); index++) {
        if (strcmp(name, flags[index].name) == 0) {
            options->flags = (options->flags & ~flags[index].flag) | (flags[index].sets ? flags[index].flag : 0);
            return true;
        }
    }
    if (strcmp(name, "-v") == 0) {
        options->verbosity++;
    } else if (strcmp(name, "-p") == 0) {
        options->names_output = true;
    } else if (strcmp(name, "-x") == 0) {
        options->stays_on_volume = true;
    } else if (strcmp(name, "-manifest") == 0) {
        options->is_manifest = true;
    } else {
        return false;
    }
    return true;
}

int main(int argc, char *argv[]) {
    if (argc < 2 || strcmp(argv[1], "-h") == 0) {
        usage(stdout);
        return EXIT_SUCCESS;
    }
    const char *command = argv[1];
    bool archives = strcmp(command, "archive") == 0 || strcmp(command, "manifest") == 0;
    bool extracts = strcmp(command, "extract") == 0, lists = strcmp(command, "list") == 0;
    if (!archives && !extracts && !lists && strcmp(command, "convert") != 0) {
        usage(stderr);
        errx(EXIT_FAILURE, "ERROR: invalid command: %s", command);
    }
    Options options = {
        .directory = ".",
        .algorithm = AA_COMPRESSION_ALGORITHM_LZFSE,
        .flags = AA_FLAG_IGNORE_EPERM | AA_FLAG_EXTRACT_NO_AUTO_DEDUP | AA_FLAG_EXTRACT_NO_AUTO_SPARSE,
        .is_manifest = strcmp(command, "manifest") == 0,
        .included = AAFieldKeySetCreate(),
        .excluded = AAFieldKeySetCreate(),
    };
    set_types(&options, true, "bcdfhlmps");
    for (int index = 2; index < argc; index++) {
        const char *name = argv[index];
        if (set_switch(&options, name)) {
            continue;
        }
        const char *value = argv[index + 1];
        bool includes = strncmp(name, "-include-", strlen("-include-")) == 0;
        const char *selection = includes || strncmp(name, "-exclude-", strlen("-exclude-")) == 0
                                    ? name + strlen("-include-")
                                    : NULL;
        if (strcmp(name, "-h") == 0) {
            usage(stdout);
            return EXIT_SUCCESS;
        }
        if (value == NULL) {
            usage(stderr);
            errx(EXIT_FAILURE, "\nERROR: invalid option: %s", name);
        } else if (strcmp(name, "-i") == 0) {
            options.input = value;
        } else if (strcmp(name, "-o") == 0) {
            options.output = value;
        } else if (strcmp(name, "-d") == 0) {
            options.directory = value;
        } else if (strcmp(name, "-subdir") == 0) {
            options.subdirectory = value;
        } else if (strcmp(name, "-D") == 0) {
            options.directory = strdup(dirname(strdup(value)));
            options.subdirectory = strdup(basename(strdup(value)));
        } else if (strcmp(name, "-a") == 0) {
            size_t entry = 0, count = sizeof(kAlgorithms) / sizeof(*kAlgorithms);
            while (entry < count && strcmp(value, kAlgorithms[entry].name) != 0) {
                entry++;
            }
            if (entry == count) {
                errx(EXIT_FAILURE, "ERROR: invalid compression algorithm: %s", value);
            }
            options.algorithm = kAlgorithms[entry].algorithm;
        } else if (strcmp(name, "-b") == 0) {
            options.block_size = parse_size(value);
        } else if (strcmp(name, "-t") == 0) {
            options.threads = parse_threads(value);
        } else if (strcmp(name, "-wt") == 0) {
            options.writer_threads = parse_threads(value);
        } else if (strcmp(name, "-list-format") == 0) {
            options.lists_json = strcmp(value, "json") == 0;
        } else if (selection != NULL && strcmp(selection, "path") == 0) {
            add_rule(&options, kPathPrefix, includes, value);
        } else if (selection != NULL && strcmp(selection, "path-list") == 0) {
            add_path_list(&options, includes, value);
        } else if (selection != NULL && strcmp(selection, "regex") == 0) {
            add_rule(&options, kPathExpression, includes, value);
        } else if (selection != NULL && !includes && strcmp(selection, "name") == 0) {
            add_rule(&options, kPathComponent, false, value);
        } else if (selection != NULL && strcmp(selection, "field") == 0) {
            add_fields(includes ? options.included : options.excluded, value);
        } else if (selection != NULL && strcmp(selection, "type") == 0) {
            set_types(&options, includes, value);
        } else {
            usage(stderr);
            errx(EXIT_FAILURE, "\nERROR: invalid option: %s", name);
        }
        index++;
    }
    if (options.block_size == 0) {
        options.block_size = archives && !options.is_manifest ? 4 << 20 : 1 << 20;
    }
    if (options.threads == 0) {
        size_t size = sizeof(options.threads);
        sysctlbyname("hw.physicalcpu", &options.threads, &size, NULL, 0);
    }
    if (options.writer_threads == 0) {
        options.writer_threads = options.threads;
    }
    options.flags |= AA_FLAG_VERBOSITY(options.verbosity);
    if (options.names_output && archives && options.output == NULL) {
        options.output = path_with_suffix(options.directory, options.is_manifest ? ".manifest" : ".aar");
    } else if (options.names_output && extracts && options.input != NULL) {
        char *directory = strdup(options.input), *suffix = strrchr(directory, '.');
        if (suffix != NULL && strchr(suffix, '/') == NULL) {
            *suffix = 0;
        }
        options.directory = directory;
    }
    if (!(archives ? archive : extracts ? extract : lists ? list : convert)(&options)) {
        fprintf(stderr, "%s failed\n", command);
        return EXIT_FAILURE;
    }
    return EXIT_SUCCESS;
}
