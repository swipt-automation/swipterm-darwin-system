#include <sys/ioccom.h>
#include <stdint.h>

// APFS requests and layouts used by macOS mtree for resource forks and purgeable flags.
struct xdstream_obj_id {
    const char *xdi_name;
    uint64_t xdi_xdtream_obj_id;
};

#define APFSIOC_XDSTREAM_OBJ_ID _IOWR('J', 53, struct xdstream_obj_id)
#define APFSIOC_GET_PURGEABLE_FILE_FLAGS _IOR('J', 71, uint64_t)
#define APFS_PURGEABLE_FLAGS_MASK UINT16_MAX
