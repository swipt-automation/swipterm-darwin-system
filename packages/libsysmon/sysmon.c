#include "sysmon.h"

#include <Block.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/sysctl.h>

const char *SYSMON_XPC_SERVICE_NAME = "com.apple.sysmond";
const char *SYSMON_XPC_KEY_TYPE = "Type";
const char *SYSMON_XPC_KEY_ATTRIBUTES = "Attributes";
const char *SYSMON_XPC_KEY_FLAGS = "Flags";
const char *SYSMON_XPC_REPLY_KEY_HEADER = "Header";
const char *SYSMON_XPC_REPLY_KEY_TABLE = "Table";
const char *SYSMON_XPC_REPLY_KEY_TIMESTAMP = "Timestamp";

// What the real library reports when its connection to sysmond ends before any table.
static const char service_missing[] = "sysmond service not found";

enum : uint32_t {
    // pbi_flags bit that sysmond reports as SYSMON_ATTR_PROC_SUPPRESSED.
    PROC_FLAG_SUPPRESSED_BIT = 1u << 23,
};

// MARK: - Objects

typedef enum {
    KIND_REQUEST,
    KIND_TABLE,
    KIND_ROW,
} object_kind;

typedef struct {
    _Atomic uint32_t refs;
    object_kind kind;
} object_header;

struct sysmon_row_s {
    object_header object;
    xpc_object_t header;
    xpc_object_t values;
};

struct sysmon_table_s {
    object_header object;
    xpc_object_t timestamp;
    xpc_object_t header;
    size_t count;
    sysmon_row_t *rows;
};

typedef struct {
    pid_t pid;
    uint64_t cpu;
} cpu_sample;

struct sysmon_request_s {
    object_header object;
    dispatch_queue_t queue;
    sysmon_request_handler_t handler;
    sysmon_request_error_handler_t error_handler;
    uint64_t type;
    uint8_t *attributes;
    size_t length;
    uint64_t flags;
    uint64_t interval;
    bool cancelled;
    bool called;
    // CPU time per process at `sample_time`, from the previous table of an interval.
    cpu_sample *samples;
    size_t sample_count;
    int64_t sample_time;
    bool sampled;
};

void *sysmon_retain(void *object) {
    atomic_fetch_add_explicit(&((object_header *)object)->refs, 1, memory_order_relaxed);
    return object;
}

void sysmon_release(void *object) {
    object_header *header = object;
    if (atomic_fetch_sub_explicit(&header->refs, 1, memory_order_acq_rel) != 1) {
        return;
    }
    switch (header->kind) {
    case KIND_REQUEST: {
        sysmon_request_t request = object;
        dispatch_release(request->queue);
        if (request->handler != nullptr) {
            Block_release(request->handler);
        }
        if (request->error_handler != nullptr) {
            Block_release(request->error_handler);
        }
        free(request->attributes);
        free(request->samples);
        break;
    }
    case KIND_TABLE: {
        sysmon_table_t table = object;
        for (size_t index = 0; index < table->count; ++index) {
            sysmon_release(table->rows[index]);
        }
        free(table->rows);
        xpc_release(table->timestamp);
        xpc_release(table->header);
        break;
    }
    case KIND_ROW: {
        sysmon_row_t row = object;
        xpc_release(row->header);
        xpc_release(row->values);
        break;
    }
    }
    free(object);
}

// MARK: - Requests

// Bytes of the attribute set of each request type.
static size_t attribute_bytes(uint64_t type) {
    switch (type) {
    case SYSMON_REQUEST_TYPE_PROCESS:
        return 10;
    case SYSMON_REQUEST_TYPE_SYSTEM:
        return 5;
    case SYSMON_REQUEST_TYPE_COALITION:
        return 2;
    default:
        __builtin_trap();
    }
}

static sysmon_request_t request_create(uint64_t type) {
    sysmon_request_t request = calloc(1, sizeof(*request));
    request->object = (object_header){.refs = 1, .kind = KIND_REQUEST};
    char label[64];
    snprintf(label, sizeof(label), "com.apple.sysmon.request.%p", (void *)request);
    request->queue = dispatch_queue_create(label, DISPATCH_QUEUE_SERIAL);
    request->type = type;
    return request;
}

sysmon_request_t sysmon_request_create(uint64_t type, sysmon_request_handler_t handler) {
    sysmon_request_t request = request_create(type);
    request->handler = Block_copy(handler);
    return request;
}

sysmon_request_t sysmon_request_create_with_error(uint64_t type, sysmon_request_error_handler_t handler) {
    sysmon_request_t request = request_create(type);
    request->error_handler = Block_copy(handler);
    return request;
}

void sysmon_request_add_attribute(sysmon_request_t request, uint64_t attribute) {
    if (request->attributes == nullptr) {
        request->length = attribute_bytes(request->type);
        request->attributes = calloc(1, request->length);
    }
    uint32_t number = (uint32_t)attribute;
    uint32_t index = number >> 3;
    if (index >= request->length) {
        os_log(OS_LOG_DEFAULT,
               "Error: sysmon_request_add_attribute called with attr: %du. Calculated index %du, while attrslen is %lu",
               number, index, request->length);
        return;
    }
    request->attributes[index] |= (uint8_t)(1u << (number & 7));
}

void sysmon_request_add_attributes(sysmon_request_t request, ...) {
    va_list arguments;
    va_start(arguments, request);
    for (uint32_t attribute = va_arg(arguments, uint32_t); attribute != 0; attribute = va_arg(arguments, uint32_t)) {
        sysmon_request_add_attribute(request, attribute);
    }
    va_end(arguments);
}

void sysmon_request_set_flags(sysmon_request_t request, uint64_t flags) {
    request->flags = flags;
}

void sysmon_request_set_interval(sysmon_request_t request, uint64_t interval) {
    if (interval < 500) {
        request->interval = 500;
        return;
    }
    uint64_t rounded = interval / 500 * 500;
    uint64_t remainder = interval - rounded;
    request->interval = remainder < 500 - remainder ? rounded : rounded + 500;
}

// MARK: - Process table

typedef enum {
    SOURCE_NONE,
    SOURCE_ROW,
    // proc_bsdshortinfo and kinfo_proc, which XNU gives any caller.
    SOURCE_BSD,
    // proc_bsdinfo, which XNU gives the owner and root.
    SOURCE_BSD_PRIVATE,
    SOURCE_TASK,
    SOURCE_PATH,
    SOURCE_ARGUMENTS,
    SOURCE_RUSAGE,
    SOURCE_COMPUTED,
} attribute_source;

enum : uint32_t {
    PROCESS_ATTRIBUTE_COUNT = 80,
};

static attribute_source process_source(uint32_t attribute) {
    switch (attribute) {
    case SYSMON_ATTR_PROC_PID:
        return SOURCE_ROW;
    case SYSMON_ATTR_PROC_FLAGS ... SYSMON_ATTR_PROC_XSTATUS:
    case SYSMON_ATTR_PROC_PPID ... SYSMON_ATTR_PROC_COMM:
    case SYSMON_ATTR_PROC_PGID ... SYSMON_ATTR_PROC_START:
    case SYSMON_ATTR_PROC_RESPONSIBLE_PID:
    case SYSMON_ATTR_PROC_SUPPRESSED:
        return SOURCE_BSD;
    case SYSMON_ATTR_PROC_NAME:
    case SYSMON_ATTR_PROC_NFILES:
        return SOURCE_BSD_PRIVATE;
    case SYSMON_ATTR_PROC_VIRTUAL_SIZE ... SYSMON_ATTR_PROC_PRIORITY:
        return SOURCE_TASK;
    case SYSMON_ATTR_PROC_EXECUTABLE_PATH:
        return SOURCE_PATH;
    case SYSMON_ATTR_PROC_ARGUMENTS:
        return SOURCE_ARGUMENTS;
    case SYSMON_ATTR_PROC_INTERRUPT_WAKEUPS:
    case SYSMON_ATTR_PROC_PKG_IDLE_WAKEUPS:
    case SYSMON_ATTR_PROC_ENERGY ... SYSMON_ATTR_PROC_NEURAL_FOOTPRINT:
    case SYSMON_ATTR_PROC_DISKIO_BYTESREAD:
    case SYSMON_ATTR_PROC_DISKIO_BYTESWRITTEN:
        return SOURCE_RUSAGE;
    case SYSMON_ATTR_PROC_CPU_PERCENT:
    case SYSMON_ATTR_PROC_ENERGY_RATE:
        return SOURCE_COMPUTED;
    default:
        return SOURCE_NONE;
    }
}

typedef struct {
    pid_t pid;
    uint32_t fetched;
    struct proc_bsdshortinfo shortinfo;
    struct kinfo_proc kinfo;
    struct proc_bsdinfo bsd;
    struct proc_taskinfo task;
    struct rusage_info_v0 rusage;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    xpc_object_t arguments;
} process_data;

static mach_timebase_info_data_t timebase;
static int argument_max;
static dispatch_once_t constants_once;

static void constants_load(void *context) {
    (void)context;
    mach_timebase_info(&timebase);
    size_t size = sizeof(argument_max);
    if (sysctlbyname("kern.argmax", &argument_max, &size, nullptr, 0) != 0) {
        argument_max = 0;
    }
}

static uint64_t absolute_to_ns(uint64_t absolute) {
    return (uint64_t)((__uint128_t)absolute * timebase.numer / timebase.denom);
}

static bool arguments_fetch(process_data *data) {
    if (argument_max <= 0) {
        return false;
    }
    size_t size = (size_t)argument_max;
    char *buffer = malloc(size);
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, data->pid};
    if (sysctl(mib, 3, buffer, &size, nullptr, 0) != 0 || size < sizeof(int)) {
        free(buffer);
        return false;
    }
    int argc;
    memcpy(&argc, buffer, sizeof(argc));
    const char *end = buffer + size;
    const char *arg = buffer + sizeof(argc);
    while (arg < end && *arg != '\0') {
        ++arg;
    }
    while (arg < end && *arg == '\0') {
        ++arg;
    }
    data->arguments = xpc_array_create(nullptr, 0);
    for (int index = 0; index < argc && arg < end; ++index) {
        const char *next = memchr(arg, '\0', (size_t)(end - arg));
        if (next == nullptr) {
            break;
        }
        xpc_array_set_string(data->arguments, XPC_ARRAY_APPEND, arg);
        arg = next + 1;
    }
    free(buffer);
    return true;
}

static bool source_fetch(process_data *data, attribute_source source) {
    switch (source) {
    case SOURCE_BSD: {
        if (proc_pidinfo(data->pid, PROC_PIDT_SHORTBSDINFO, 0, &data->shortinfo, sizeof(data->shortinfo)) !=
            (int)sizeof(data->shortinfo)) {
            return false;
        }
        int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, data->pid};
        size_t size = sizeof(data->kinfo);
        return sysctl(mib, 4, &data->kinfo, &size, nullptr, 0) == 0 && size == sizeof(data->kinfo);
    }
    case SOURCE_BSD_PRIVATE:
        return proc_pidinfo(data->pid, PROC_PIDTBSDINFO, 0, &data->bsd, sizeof(data->bsd)) == (int)sizeof(data->bsd);
    case SOURCE_TASK:
        return proc_pidinfo(data->pid, PROC_PIDTASKINFO, 0, &data->task, sizeof(data->task)) == (int)sizeof(data->task);
    case SOURCE_PATH:
        return proc_pidpath(data->pid, data->path, sizeof(data->path)) > 0;
    case SOURCE_ARGUMENTS:
        return arguments_fetch(data);
    case SOURCE_RUSAGE:
        return proc_pid_rusage(data->pid, RUSAGE_INFO_V0, (rusage_info_t *)&data->rusage) == 0;
    default:
        return true;
    }
}

static xpc_object_t bounded_string(const char *string, size_t capacity) {
    char copy[capacity + 1];
    size_t length = strnlen(string, capacity);
    memcpy(copy, string, length);
    copy[length] = '\0';
    return xpc_string_create(copy);
}

// The value of `attribute` for the process, or nullptr for none.
static xpc_object_t process_value(const process_data *data, uint32_t attribute) {
    const struct proc_bsdshortinfo *shortinfo = &data->shortinfo;
    const struct kinfo_proc *kinfo = &data->kinfo;
    const struct proc_taskinfo *task = &data->task;
    switch (attribute) {
    case SYSMON_ATTR_PROC_FLAGS:
        return xpc_uint64_create(shortinfo->pbsi_flags);
    case SYSMON_ATTR_PROC_STATUS:
        return xpc_uint64_create(shortinfo->pbsi_status);
    case SYSMON_ATTR_PROC_XSTATUS:
        return xpc_uint64_create(kinfo->kp_proc.p_xstat);
    case SYSMON_ATTR_PROC_PID:
        return xpc_uint64_create((uint64_t)data->pid);
    case SYSMON_ATTR_PROC_PPID:
    case SYSMON_ATTR_PROC_RESPONSIBLE_PID:
        return xpc_uint64_create(shortinfo->pbsi_ppid);
    case SYSMON_ATTR_PROC_UID:
        return xpc_uint64_create(shortinfo->pbsi_uid);
    case SYSMON_ATTR_PROC_GID:
        return xpc_uint64_create(shortinfo->pbsi_gid);
    case SYSMON_ATTR_PROC_RUID:
        return xpc_uint64_create(shortinfo->pbsi_ruid);
    case SYSMON_ATTR_PROC_RGID:
        return xpc_uint64_create(shortinfo->pbsi_rgid);
    case SYSMON_ATTR_PROC_SVUID:
        return xpc_uint64_create(shortinfo->pbsi_svuid);
    case SYSMON_ATTR_PROC_SVGID:
        return xpc_uint64_create(shortinfo->pbsi_svgid);
    case SYSMON_ATTR_PROC_COMM:
        return bounded_string(shortinfo->pbsi_comm, sizeof(shortinfo->pbsi_comm));
    case SYSMON_ATTR_PROC_NAME:
        return bounded_string(data->bsd.pbi_name, sizeof(data->bsd.pbi_name));
    case SYSMON_ATTR_PROC_NFILES:
        return xpc_uint64_create(data->bsd.pbi_nfiles);
    case SYSMON_ATTR_PROC_PGID:
        return xpc_uint64_create(shortinfo->pbsi_pgid);
    case SYSMON_ATTR_PROC_JOBC:
        return xpc_uint64_create((uint32_t)kinfo->kp_eproc.e_jobc);
    case SYSMON_ATTR_PROC_TDEV:
        return xpc_int64_create((int32_t)kinfo->kp_eproc.e_tdev);
    case SYSMON_ATTR_PROC_TPGID:
        return xpc_uint64_create((uint32_t)kinfo->kp_eproc.e_tpgid);
    case SYSMON_ATTR_PROC_NICE:
        return xpc_int64_create(kinfo->kp_proc.p_nice);
    case SYSMON_ATTR_PROC_START: {
        const struct timeval *start = &kinfo->kp_proc.p_starttime;
        return xpc_date_create((int64_t)start->tv_sec * NSEC_PER_SEC + (int64_t)start->tv_usec * NSEC_PER_USEC);
    }
    case SYSMON_ATTR_PROC_VIRTUAL_SIZE:
        return xpc_uint64_create(task->pti_virtual_size);
    case SYSMON_ATTR_PROC_RESIDENT_SIZE:
        return xpc_uint64_create(task->pti_resident_size);
    case SYSMON_ATTR_PROC_TOTAL_USER:
        return xpc_uint64_create(absolute_to_ns(task->pti_total_user));
    case SYSMON_ATTR_PROC_TOTAL_SYSTEM:
        return xpc_uint64_create(absolute_to_ns(task->pti_total_system));
    case SYSMON_ATTR_PROC_THREADS_USER:
        return xpc_uint64_create(absolute_to_ns(task->pti_threads_user));
    case SYSMON_ATTR_PROC_THREADS_SYSTEM:
        return xpc_uint64_create(absolute_to_ns(task->pti_threads_system));
    case SYSMON_ATTR_PROC_POLICY:
        return xpc_int64_create(task->pti_policy);
    case SYSMON_ATTR_PROC_THREADNUM:
        return xpc_int64_create(task->pti_threadnum);
    case SYSMON_ATTR_PROC_NUMRUNNING:
        return xpc_int64_create(task->pti_numrunning);
    case SYSMON_ATTR_PROC_PRIORITY:
        return xpc_int64_create(task->pti_priority);
    case SYSMON_ATTR_PROC_EXECUTABLE_PATH:
        return xpc_string_create(data->path);
    case SYSMON_ATTR_PROC_ARGUMENTS:
        return xpc_retain(data->arguments);
    case SYSMON_ATTR_PROC_SUPPRESSED:
        return xpc_bool_create((shortinfo->pbsi_flags & PROC_FLAG_SUPPRESSED_BIT) != 0);
    case SYSMON_ATTR_PROC_AGE: {
        uint64_t now = mach_absolute_time();
        uint64_t start = data->rusage.ri_proc_start_abstime;
        return xpc_uint64_create(absolute_to_ns(now > start ? now - start : 0));
    }
    case SYSMON_ATTR_PROC_START_ABSTIME:
        return xpc_uint64_create(data->rusage.ri_proc_start_abstime);
    case SYSMON_ATTR_PROC_UUID:
        return xpc_uuid_create(data->rusage.ri_uuid);
    default:
        return nullptr;
    }
}

static bool bit_set(const uint8_t *bits, size_t length, uint32_t attribute) {
    return attribute >> 3 < length && (bits[attribute >> 3] & (1u << (attribute & 7))) != 0;
}

static void bit_add(uint8_t *bits, uint32_t attribute) {
    bits[attribute >> 3] |= (uint8_t)(1u << (attribute & 7));
}

// The attributes of a reply: those requested, and those sysmond adds for the ones the library computes.
static xpc_object_t process_header(sysmon_request_t request) {
    uint8_t bits[request->length];
    memcpy(bits, request->attributes, request->length);
    if (bit_set(bits, request->length, SYSMON_ATTR_PROC_CPU_PERCENT)) {
        bit_add(bits, SYSMON_ATTR_PROC_PID);
        bit_add(bits, SYSMON_ATTR_PROC_TOTAL_USER);
        bit_add(bits, SYSMON_ATTR_PROC_TOTAL_SYSTEM);
    }
    if (bit_set(bits, request->length, SYSMON_ATTR_PROC_ENERGY_RATE)) {
        bit_add(bits, SYSMON_ATTR_PROC_PID);
        bit_add(bits, SYSMON_ATTR_PROC_ENERGY);
    }
    return xpc_data_create(bits, request->length);
}

static int compare_pids(const void *left, const void *right) {
    pid_t a = *(const pid_t *)left;
    pid_t b = *(const pid_t *)right;
    return a < b ? -1 : a > b;
}

static size_t list_pids(pid_t **out) {
    pid_t *pids = nullptr;
    int bytes = 0;
    int capacity = proc_listpids(PROC_ALL_PIDS, 0, nullptr, 0);
    while (capacity > 0) {
        capacity *= 2;
        pids = reallocf(pids, (size_t)capacity);
        if (pids == nullptr) {
            *out = nullptr;
            return 0;
        }
        bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, capacity);
        if (bytes < capacity) {
            break;
        }
    }
    size_t count = bytes <= 0 ? 0 : (size_t)bytes / sizeof(pid_t);
    if (count > 1) {
        qsort(pids, count, sizeof(pid_t), compare_pids);
    }
    *out = pids;
    return count;
}

static sysmon_row_t process_row(xpc_object_t header, pid_t pid) {
    const uint8_t *bits = xpc_data_get_bytes_ptr(header);
    size_t length = xpc_data_get_length(header);
    process_data data = {.pid = pid};
    for (uint32_t attribute = 0; attribute < PROCESS_ATTRIBUTE_COUNT; ++attribute) {
        if (!bit_set(bits, length, attribute)) {
            continue;
        }
        attribute_source source = process_source(attribute);
        if ((data.fetched & (1u << source)) != 0) {
            continue;
        }
        if (!source_fetch(&data, source)) {
            if (data.arguments != nullptr) {
                xpc_release(data.arguments);
            }
            return nullptr;
        }
        data.fetched |= 1u << source;
    }
    xpc_object_t values = xpc_array_create(nullptr, 0);
    for (uint32_t attribute = 0; attribute < PROCESS_ATTRIBUTE_COUNT; ++attribute) {
        if (!bit_set(bits, length, attribute)) {
            continue;
        }
        xpc_object_t value = process_value(&data, attribute);
        if (value == nullptr) {
            value = xpc_null_create();
        }
        xpc_array_append_value(values, value);
        xpc_release(value);
    }
    if (data.arguments != nullptr) {
        xpc_release(data.arguments);
    }
    sysmon_row_t row = calloc(1, sizeof(*row));
    row->object = (object_header){.refs = 1, .kind = KIND_ROW};
    row->header = xpc_retain(header);
    row->values = values;
    return row;
}

// The position of `attribute` among the values of a row, or -1 when the header lacks it.
static ssize_t value_index(xpc_object_t header, uint32_t attribute) {
    const uint8_t *bits = xpc_data_get_bytes_ptr(header);
    size_t length = xpc_data_get_length(header);
    if (!bit_set(bits, length, attribute)) {
        return -1;
    }
    ssize_t index = 0;
    for (uint32_t below = 0; below < attribute; ++below) {
        index += bit_set(bits, length, below);
    }
    return index;
}

// CPU usage over the interval, which the real library computes from consecutive replies.
static void process_cpu_percent(sysmon_request_t request, sysmon_table_t table) {
    ssize_t percent = value_index(table->header, SYSMON_ATTR_PROC_CPU_PERCENT);
    if (percent < 0) {
        return;
    }
    ssize_t pid_index = value_index(table->header, SYSMON_ATTR_PROC_PID);
    ssize_t user_index = value_index(table->header, SYSMON_ATTR_PROC_TOTAL_USER);
    ssize_t system_index = value_index(table->header, SYSMON_ATTR_PROC_TOTAL_SYSTEM);
    int64_t now = xpc_date_get_value(table->timestamp);
    cpu_sample *samples = calloc(table->count == 0 ? 1 : table->count, sizeof(cpu_sample));
    for (size_t index = 0; index < table->count; ++index) {
        xpc_object_t values = table->rows[index]->values;
        cpu_sample sample = {
            .pid = (pid_t)xpc_array_get_uint64(values, (size_t)pid_index),
            .cpu =
                xpc_array_get_uint64(values, (size_t)user_index) + xpc_array_get_uint64(values, (size_t)system_index),
        };
        samples[index] = sample;
        if (!request->sampled || now <= request->sample_time) {
            continue;
        }
        for (size_t previous = 0; previous < request->sample_count; ++previous) {
            if (request->samples[previous].pid == sample.pid) {
                double used = (double)(int64_t)(sample.cpu - request->samples[previous].cpu);
                xpc_array_set_double(values, (size_t)percent, used * 100 / (double)(now - request->sample_time));
                break;
            }
        }
    }
    free(request->samples);
    request->samples = samples;
    request->sample_count = table->count;
    request->sample_time = now;
    request->sampled = true;
}

static sysmon_table_t process_table(sysmon_request_t request) {
    dispatch_once_f(&constants_once, nullptr, constants_load);
    sysmon_table_t table = calloc(1, sizeof(*table));
    table->object = (object_header){.refs = 1, .kind = KIND_TABLE};
    table->header = process_header(request);
    pid_t *pids;
    size_t count = list_pids(&pids);
    table->rows = calloc(count == 0 ? 1 : count, sizeof(sysmon_row_t));
    for (size_t index = 0; index < count; ++index) {
        sysmon_row_t row = process_row(table->header, pids[index]);
        if (row != nullptr) {
            table->rows[table->count++] = row;
        }
    }
    free(pids);
    table->timestamp = xpc_date_create_from_current();
    process_cpu_percent(request, table);
    return table;
}

// What the plain handler gets when the request failed.
static sysmon_table_t empty_table(void) {
    sysmon_table_t table = calloc(1, sizeof(*table));
    table->object = (object_header){.refs = 1, .kind = KIND_TABLE};
    table->header = xpc_data_create(nullptr, 0);
    table->timestamp = xpc_date_create_from_current();
    table->rows = calloc(1, sizeof(sysmon_row_t));
    return table;
}

// MARK: - Execution

static void request_deliver(sysmon_table_t table, const char *error, sysmon_request_t request) {
    request->called = true;
    if (request->error_handler != nullptr) {
        request->error_handler(error == nullptr ? table : nullptr, error);
    } else if (error == nullptr) {
        request->handler(table);
    } else {
        sysmon_table_t empty = empty_table();
        request->handler(empty);
        sysmon_release(empty);
    }
}

static void request_run(void *context) {
    sysmon_request_t request = context;
    if (request->cancelled) {
        if (!request->called) {
            request_deliver(nullptr, service_missing, request);
        }
        sysmon_release(request);
        return;
    }
    if (request->type != SYSMON_REQUEST_TYPE_PROCESS) {
        request_deliver(nullptr, service_missing, request);
        sysmon_release(request);
        return;
    }
    dispatch_time_t sent = dispatch_time(DISPATCH_TIME_NOW, 0);
    sysmon_table_t table = process_table(request);
    request_deliver(table, nullptr, request);
    sysmon_release(table);
    if (request->interval == 0) {
        sysmon_release(request);
        return;
    }
    dispatch_after_f(dispatch_time(sent, (int64_t)(request->interval * NSEC_PER_MSEC)), request->queue, request,
                     request_run);
}

void sysmon_request_execute(sysmon_request_t request) {
    if (request->attributes == nullptr) {
        __builtin_trap();
    }
    sysmon_retain(request);
    dispatch_async_f(request->queue, request, request_run);
}

void sysmon_request_cancel(sysmon_request_t request) {
    dispatch_async(request->queue, ^{ request->cancelled = true; });
}

// MARK: - Tables

size_t sysmon_table_get_count(sysmon_table_t table) {
    return table->count;
}

xpc_object_t sysmon_table_get_timestamp(sysmon_table_t table) {
    return table->timestamp;
}

sysmon_row_t sysmon_table_get_row(sysmon_table_t table, size_t index) {
    return table->rows[index];
}

sysmon_row_t sysmon_table_copy_row(sysmon_table_t table, size_t index) {
    return sysmon_retain(table->rows[index]);
}

void sysmon_table_apply(sysmon_table_t table, void (^applier)(sysmon_row_t row)) {
    for (size_t index = 0; index < table->count; ++index) {
        applier(table->rows[index]);
    }
}

xpc_object_t sysmon_row_get_value(sysmon_row_t row, uint64_t attribute) {
    ssize_t index = value_index(row->header, (uint32_t)attribute);
    return index < 0 ? nullptr : xpc_array_get_value(row->values, (size_t)index);
}

void sysmon_row_apply(sysmon_row_t row, void (^applier)(uint32_t attribute, xpc_object_t value)) {
    const uint8_t *bits = xpc_data_get_bytes_ptr(row->header);
    size_t length = xpc_data_get_length(row->header);
    size_t index = 0;
    for (uint32_t attribute = 0; attribute < length * 8; ++attribute) {
        if (bit_set(bits, length, attribute)) {
            applier(attribute, xpc_array_get_value(row->values, index++));
        }
    }
}
