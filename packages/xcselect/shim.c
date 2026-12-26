#include "xcselect_private.h"

int main(int argc, char **argv) {
    xcselect_invoke_xcrun(executable_name(), argc - 1, argv + 1, REQUIRES_XCODE);
}
