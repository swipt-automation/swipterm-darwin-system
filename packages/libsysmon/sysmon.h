#pragma once

#include <dispatch/dispatch.h>
#include <stdint.h>
#include <xpc/xpc.h>

__BEGIN_DECLS

// The interface of macOS's private libsysmon. Request types and attribute numbers are those of the real library and
// sysmond (/usr/libexec/sysmond); only the names the process tools of adv_cmds use are Apple's, the others name what
// sysmond fills the attribute with.

typedef struct sysmon_request_s *sysmon_request_t;
typedef struct sysmon_table_s *sysmon_table_t;
typedef struct sysmon_row_s *sysmon_row_t;

// The container has no source for the system and coalition tables; their requests fail as when the library cannot reach
// sysmond.
enum {
    SYSMON_REQUEST_TYPE_PROCESS = 1,
    SYSMON_REQUEST_TYPE_SYSTEM = 2,
    SYSMON_REQUEST_TYPE_COALITION = 3,
};

// Process attributes. "data": filled from the container's process interfaces. "null": the container has no source for
// it, and the row holds an xpc null for it, as sysmond holds for an attribute no provider fills. A process whose source
// of a requested attribute fails (it exited, or the caller may not read it) has no row, as with sysmond.
enum {
    SYSMON_ATTR_PROC_NONE_0 = 0x00,               // null, as in sysmond
    SYSMON_ATTR_PROC_FLAGS = 0x01,                // data, uint64, PROC_FLAG_*
    SYSMON_ATTR_PROC_STATUS = 0x02,               // data, uint64
    SYSMON_ATTR_PROC_XSTATUS = 0x03,              // data, uint64
    SYSMON_ATTR_PROC_PID = 0x04,                  // data, uint64
    SYSMON_ATTR_PROC_PPID = 0x05,                 // data, uint64
    SYSMON_ATTR_PROC_UID = 0x06,                  // data, uint64
    SYSMON_ATTR_PROC_GID = 0x07,                  // data, uint64
    SYSMON_ATTR_PROC_RUID = 0x08,                 // data, uint64
    SYSMON_ATTR_PROC_RGID = 0x09,                 // data, uint64
    SYSMON_ATTR_PROC_SVUID = 0x0a,                // data, uint64
    SYSMON_ATTR_PROC_SVGID = 0x0b,                // data, uint64
    SYSMON_ATTR_PROC_COMM = 0x0c,                 // data, string
    SYSMON_ATTR_PROC_NAME = 0x0d,                 // data, string
    SYSMON_ATTR_PROC_NFILES = 0x0e,               // data, uint64
    SYSMON_ATTR_PROC_PGID = 0x0f,                 // data, uint64
    SYSMON_ATTR_PROC_JOBC = 0x10,                 // data, uint64
    SYSMON_ATTR_PROC_TDEV = 0x11,                 // data, int64, -1 without a terminal
    SYSMON_ATTR_PROC_TPGID = 0x12,                // data, uint64
    SYSMON_ATTR_PROC_NICE = 0x13,                 // data, int64
    SYSMON_ATTR_PROC_START = 0x14,                // data, date
    SYSMON_ATTR_PROC_VIRTUAL_SIZE = 0x15,         // data, uint64
    SYSMON_ATTR_PROC_RESIDENT_SIZE = 0x16,        // data, uint64
    SYSMON_ATTR_PROC_TOTAL_USER = 0x17,           // data, uint64 nanoseconds
    SYSMON_ATTR_PROC_TOTAL_SYSTEM = 0x18,         // data, uint64 nanoseconds
    SYSMON_ATTR_PROC_THREADS_USER = 0x19,         // data, uint64 nanoseconds
    SYSMON_ATTR_PROC_THREADS_SYSTEM = 0x1a,       // data, uint64 nanoseconds
    SYSMON_ATTR_PROC_POLICY = 0x1b,               // data, int64
    SYSMON_ATTR_PROC_FAULTS = 0x1c,               // null
    SYSMON_ATTR_PROC_PAGEINS = 0x1d,              // null
    SYSMON_ATTR_PROC_COW_FAULTS = 0x1e,           // null
    SYSMON_ATTR_PROC_MESSAGES_SENT = 0x1f,        // null
    SYSMON_ATTR_PROC_MESSAGES_RECEIVED = 0x20,    // null
    SYSMON_ATTR_PROC_SYSCALLS_MACH = 0x21,        // null
    SYSMON_ATTR_PROC_SYSCALLS_UNIX = 0x22,        // null
    SYSMON_ATTR_PROC_CSW = 0x23,                  // null
    SYSMON_ATTR_PROC_THREADNUM = 0x24,            // data, int64
    SYSMON_ATTR_PROC_NUMRUNNING = 0x25,           // data, int64
    SYSMON_ATTR_PROC_PRIORITY = 0x26,             // data, int64
    SYSMON_ATTR_PROC_WQ_NTHREADS = 0x27,          // null
    SYSMON_ATTR_PROC_WQ_RUNTHREADS = 0x28,        // null
    SYSMON_ATTR_PROC_WQ_BLOCKEDTHREADS = 0x29,    // null
    SYSMON_ATTR_PROC_WQ_STATE = 0x2a,             // null
    SYSMON_ATTR_PROC_EXECUTABLE_PATH = 0x2b,      // data, string
    SYSMON_ATTR_PROC_ARGUMENTS = 0x2c,            // data, array of strings
    SYSMON_ATTR_PROC_NONE_2D = 0x2d,              // null, as in sysmond
    SYSMON_ATTR_PROC_INTERRUPT_WAKEUPS = 0x2e,    // null
    SYSMON_ATTR_PROC_PKG_IDLE_WAKEUPS = 0x2f,     // null
    SYSMON_ATTR_PROC_TIMER_WAKEUPS_BIN_1 = 0x30,  // null
    SYSMON_ATTR_PROC_TIMER_WAKEUPS_BIN_2 = 0x31,  // null
    SYSMON_ATTR_PROC_PORTS = 0x32,                // null
    SYSMON_ATTR_PROC_CPU_PERCENT = 0x33,          // data, double, computed between the tables of an interval
    SYSMON_ATTR_PROC_ENERGY_RATE = 0x34,          // null, computed from 0x3c
    SYSMON_ATTR_PROC_PRIVATE_RESIDENT = 0x35,     // null
    SYSMON_ATTR_PROC_SHARED_RESIDENT = 0x36,      // null
    SYSMON_ATTR_PROC_RESPONSIBLE_PID = 0x37,      // data, uint64
    SYSMON_ATTR_PROC_SUPPRESSED = 0x38,           // data, bool
    SYSMON_ATTR_PROC_LATENCY_QOS = 0x39,          // null
    SYSMON_ATTR_PROC_THROUGHPUT_QOS = 0x3a,       // null
    SYSMON_ATTR_PROC_PURGEABLE_VOLATILE = 0x3b,   // null
    SYSMON_ATTR_PROC_ENERGY = 0x3c,               // null
    SYSMON_ATTR_PROC_AGE = 0x3d,                  // data, uint64 nanoseconds
    SYSMON_ATTR_PROC_ENERGY_PERCENT = 0x3e,       // null, computed from 0x3c
    SYSMON_ATTR_PROC_START_ABSTIME = 0x3f,        // data, uint64 mach time
    SYSMON_ATTR_PROC_UUID = 0x40,                 // data, uuid
    SYSMON_ATTR_PROC_WIRED_SIZE = 0x41,           // null
    SYSMON_ATTR_PROC_PHYS_FOOTPRINT = 0x42,       // null
    SYSMON_ATTR_PROC_NEURAL_FOOTPRINT = 0x43,     // null
    SYSMON_ATTR_PROC_INTERNAL_COMPRESSED = 0x44,  // null
    SYSMON_ATTR_PROC_INTERNAL_PEAK = 0x45,        // null
    SYSMON_ATTR_PROC_UNIQUEID = 0x46,             // null
    SYSMON_ATTR_PROC_PUNIQUEID = 0x47,            // null
    SYSMON_ATTR_PROC_RESPONSIBLE_UNIQUEID = 0x48, // null
    SYSMON_ATTR_PROC_DISKIO_BYTESREAD = 0x49,     // null
    SYSMON_ATTR_PROC_DISKIO_BYTESWRITTEN = 0x4a,  // null
    SYSMON_ATTR_PROC_COMPRESSED = 0x4b,           // null
    SYSMON_ATTR_PROC_COALITION_ID = 0x4c,         // null
    SYSMON_ATTR_PROC_NONE_4D = 0x4d,              // null, as in sysmond
    SYSMON_ATTR_PROC_NONE_4E = 0x4e,              // null, as in sysmond
    SYSMON_ATTR_PROC_NONE_4F = 0x4f,              // null, as in sysmond
};

extern const char *SYSMON_XPC_SERVICE_NAME;
extern const char *SYSMON_XPC_KEY_TYPE;
extern const char *SYSMON_XPC_KEY_ATTRIBUTES;
extern const char *SYSMON_XPC_KEY_FLAGS;
extern const char *SYSMON_XPC_REPLY_KEY_HEADER;
extern const char *SYSMON_XPC_REPLY_KEY_TABLE;
extern const char *SYSMON_XPC_REPLY_KEY_TIMESTAMP;

typedef void (^sysmon_request_handler_t)(sysmon_table_t table);
// `error` is set, and `table` NULL, when the request failed.
typedef void (^sysmon_request_error_handler_t)(sysmon_table_t table, const char *error);

// Handlers run on a serial queue of the request; sysmon_request_execute returns before they run. Without an interval a
// request delivers one table; with one it delivers a table each interval until it is cancelled.
sysmon_request_t sysmon_request_create(uint64_t type, sysmon_request_handler_t handler);
sysmon_request_t sysmon_request_create_with_error(uint64_t type, sysmon_request_error_handler_t handler);
void sysmon_request_add_attribute(sysmon_request_t request, uint64_t attribute);
// Adds attributes up to a 0.
void sysmon_request_add_attributes(sysmon_request_t request, ...);
void sysmon_request_set_flags(sysmon_request_t request, uint64_t flags);
// Milliseconds, rounded to a multiple of 500 and at least 500.
void sysmon_request_set_interval(sysmon_request_t request, uint64_t interval);
void sysmon_request_execute(sysmon_request_t request);
void sysmon_request_cancel(sysmon_request_t request);

void *sysmon_retain(void *object);
void sysmon_release(void *object);

// The table a handler gets is released after the handler returns; rows and values are borrowed from it.
size_t sysmon_table_get_count(sysmon_table_t table);
xpc_object_t sysmon_table_get_timestamp(sysmon_table_t table);
sysmon_row_t sysmon_table_get_row(sysmon_table_t table, size_t index);
// Retained.
sysmon_row_t sysmon_table_copy_row(sysmon_table_t table, size_t index);
void sysmon_table_apply(sysmon_table_t table, void (^applier)(sysmon_row_t row));
// NULL when the attribute was not requested.
xpc_object_t sysmon_row_get_value(sysmon_row_t row, uint64_t attribute);
void sysmon_row_apply(sysmon_row_t row, void (^applier)(uint32_t attribute, xpc_object_t value));

__END_DECLS
