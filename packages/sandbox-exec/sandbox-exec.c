// sandbox-exec(1): applies the profile with sandbox_init(3), whose container implementation enforces the file writes it
// allows, and runs the command.

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum : uint64_t {
    SANDBOX_NAMED = 0x0001,
};

int sandbox_init_with_parameters(const char *profile, uint64_t flags, const char *const parameters[], char **errorbuf);
void sandbox_free_error(char *errorbuf);

static void usage(void) {
    fputs("Usage: sandbox-exec [options] command [args]\n"
          "Options:\n"
          "  -f profile-file     Read profile from file.\n"
          "  -n profile-name     Use pre-defined profile.\n"
          "  -p profile-string   Specify profile on the command line.\n"
          "  -D key=value        Define a profile parameter.\n",
          stderr);
}

static char *read_profile(const char *path) {
    FILE *file = fopen(path, "r");
    if (file == nullptr) {
        return nullptr;
    }
    size_t capacity = 4096;
    size_t length = 0;
    char *contents = malloc(capacity);
    size_t read;
    while ((read = fread(contents + length, 1, capacity - length - 1, file)) > 0) {
        length += read;
        if (capacity - length == 1) {
            capacity *= 2;
            contents = realloc(contents, capacity);
        }
    }
    bool failed = ferror(file) != 0;
    fclose(file);
    if (failed) {
        free(contents);
        return nullptr;
    }
    contents[length] = '\0';
    return contents;
}

int main(int argc, char **argv) {
    int option;
    int profiles = 0;
    const char *profile = nullptr;
    const char *profile_file = nullptr;
    uint64_t flags = 0;
    const char **parameters = calloc((size_t)argc * 2 + 1, sizeof(char *));
    size_t parameter_count = 0;
    while ((option = getopt(argc, argv, "f:n:p:D:")) != -1) {
        switch (option) {
        case 'f':
            profile_file = optarg;
            break;
        case 'n':
            profile = optarg;
            flags = SANDBOX_NAMED;
            break;
        case 'p':
            profile = optarg;
            break;
        case 'D': {
            char *separator = strchr(optarg, '=');
            if (separator == nullptr) {
                usage();
                return 64;
            }
            *separator = '\0';
            parameters[parameter_count++] = optarg;
            parameters[parameter_count++] = separator + 1;
            continue;
        }
        default:
            usage();
            return 64;
        }
        ++profiles;
    }
    if (optind == argc || profiles != 1) {
        usage();
        if (optind < argc) {
            fputs("Exactly one of -f, -n, -p must be specified.\n", stderr);
        }
        return 64;
    }
    if (profile_file != nullptr) {
        profile = read_profile(profile_file);
        if (profile == nullptr) {
            fprintf(stderr, "sandbox-exec: %s: %s\n", profile_file, strerror(errno));
            return 65;
        }
    }
    char *error = nullptr;
    if (sandbox_init_with_parameters(profile, flags, parameters, &error) != 0) {
        fprintf(stderr, "sandbox-exec: %s\n", error == nullptr ? strerror(errno) : error);
        sandbox_free_error(error);
        return 65;
    }
    execvp(argv[optind], argv + optind);
    fprintf(stderr, "sandbox-exec: execvp() of '%s' failed: %s\n", argv[optind], strerror(errno));
    return 71;
}
