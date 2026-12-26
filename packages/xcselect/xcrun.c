#include "xcselect_private.h"

#include <stdlib.h>
#include <strings.h>

int main(int argc, char **argv) {
    const char *name = getprogname();
    if (name[0] == '-') {
        ++name;
    }
    xcselect_invoke_xcrun(strcasecmp(name, "xcrun") == 0 ? nullptr : name, argc - 1, argv + 1, false);
}
