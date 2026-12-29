#include <stdio.h>
#include <string.h>
#include <uuid/uuid.h>

int main(int argc, char **argv) {
    if (argc > 2 || (argc == 2 && strcmp(argv[1], "-hdr") != 0)) {
        fprintf(stderr, "generate a universally unique identifier\n"
                        "usage: uuidgen [-hdr]\n"
                        "\t-hdr\temit result in form suitable for copying into a header\n");
        return 1;
    }

    uuid_t uuid;
    uuid_string_t text;
    uuid_generate_random(uuid);
    uuid_unparse_upper(uuid, text);
    if (argc == 1) {
        puts(text);
    } else {
        printf("// %s\n", text);
        puts("#warning Change the macro name MYUUID below to something useful!");
        printf("#define MYUUID CFUUIDGetConstantUUIDWithBytes(kCFAllocatorSystemDefault");
        for (size_t i = 0; i < sizeof(uuid); i++) {
            printf(", 0x%02X", uuid[i]);
        }
        puts(")");
    }
    return 0;
}
