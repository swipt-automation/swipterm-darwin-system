#pragma once

#include <stdlib.h>

static inline void os_free_cleanup(void *pointer) {
    free(*(void **)pointer);
}

#define __os_free __attribute__((cleanup(os_free_cleanup)))
