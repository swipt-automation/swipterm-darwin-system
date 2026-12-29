#pragma once
typedef struct _qtn_file_s *qtn_file_t;

static inline qtn_file_t qtn_file_alloc(void) {
    return 0;
}

static inline void qtn_file_free(qtn_file_t file) {}

static inline int qtn_file_init_with_fd(qtn_file_t file, int fd) {
    return -1;
}

static inline int qtn_file_apply_to_fd(qtn_file_t file, int fd) {
    return 0;
}

static inline int qtn_file_apply_to_path(qtn_file_t file, const char *path) {
    return 0;
}
