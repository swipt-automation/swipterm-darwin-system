#include <CoreServices/CoreServices.h>
#include <pthread.h>
#include <string.h>

#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// The Resource Manager keeps big-endian records on disk. Counts and offsets
// must be interpreted in the original byte order even as we swap them in place.
typedef struct {
    uint8_t *data;
    size_t length;
    size_t pos;
    bool native;
    OSStatus error;
} Cursor;

static uint8_t *take(Cursor *c, size_t size) {
    if (c->error) {
        return nullptr;
    }
    if (size > c->length - c->pos) {
        c->error = errCoreEndianDataTooShortForFormat;
        return nullptr;
    }
    c->pos += size;
    return c->data + c->pos - size;
}

static uint16_t word(Cursor *c) {
    uint8_t *p = take(c, 2);
    if (!p) {
        return 0;
    }
    uint16_t v;
    memcpy(&v, p, 2);
    uint16_t swapped = CFSwapInt16(v);
    memcpy(p, &swapped, 2);
    return c->native ? v : swapped;
}

static uint32_t integer(Cursor *c) {
    uint8_t *p = take(c, 4);
    if (!p) {
        return 0;
    }
    uint32_t v;
    memcpy(&v, p, 4);
    uint32_t swapped = CFSwapInt32(v);
    memcpy(p, &swapped, 4);
    return c->native ? v : swapped;
}

static void string(Cursor *c) {
    uint8_t *n = take(c, 1);
    if (n) {
        take(c, *n);
    }
}

static void align_word(Cursor *c) {
    if (c->pos & 1) {
        take(c, 1);
    }
}

static void words(Cursor *c, size_t count) {
    while (count-- && !c->error) {
        word(c);
    }
}

static void integers(Cursor *c, size_t count) {
    while (count-- && !c->error) {
        integer(c);
    }
}

static void rectangle(Cursor *c) {
    if (c->length - c->pos < 8) {
        take(c, 8);
        return;
    }
    words(c, 4);
}

static void text_styles(Cursor *c) {
    unsigned count = word(c);
    while (count-- && !c->error) {
        integer(c);
        words(c, 3);
        take(c, 2);
        words(c, 4);
    }
}

static void terminology(Cursor *c) {
    take(c, 2);
    words(c, 2);
    unsigned suites = word(c);
    while (suites-- && !c->error) {
        string(c);
        string(c);
        align_word(c);
        integer(c);
        words(c, 2);
        unsigned events = word(c);
        while (events-- && !c->error) {
            string(c);
            string(c);
            align_word(c);
            integers(c, 2);
            for (int i = 0; i < 2; ++i) {
                integer(c);
                string(c);
                align_word(c);
                word(c);
            }
            unsigned parameters = word(c);
            while (parameters-- && !c->error) {
                string(c);
                align_word(c);
                integers(c, 2);
                string(c);
                align_word(c);
                word(c);
            }
        }
        unsigned classes = word(c);
        while (classes-- && !c->error) {
            string(c);
            align_word(c);
            integer(c);
            string(c);
            align_word(c);
            unsigned properties = word(c);
            while (properties-- && !c->error) {
                string(c);
                align_word(c);
                integers(c, 2);
                string(c);
                align_word(c);
                word(c);
            }
            unsigned elements = word(c);
            while (elements-- && !c->error) {
                integer(c);
                integers(c, word(c));
            }
        }
        unsigned comparisons = word(c);
        while (comparisons-- && !c->error) {
            string(c);
            align_word(c);
            integer(c);
            string(c);
            align_word(c);
        }
        unsigned enumerations = word(c);
        while (enumerations-- && !c->error) {
            integer(c);
            unsigned values = word(c);
            while (values-- && !c->error) {
                string(c);
                align_word(c);
                integer(c);
                string(c);
                align_word(c);
            }
        }
    }
}

static void apple_event(Cursor *c, OSType type) {
    switch (type) {
    case '****':
    case 'EPS ':
    case 'alis':
    case 'appa':
    case 'aprl':
    case 'bool':
    case 'cstr':
    case 'fals':
    case 'furl':
    case 'intl':
    case 'isot':
    case 'itxt':
    case 'null':
    case 'pstr':
    case 'tTXT':
    case 'tdta':
    case 'true':
    case 'utf8':
        break;
    case 'shor':
    case 'ushr':
        word(c);
        break;
    case 'QDpt':
    case 'ccel':
        words(c, 2);
        break;
    case 'cRGB':
        words(c, 3);
        break;
    case 'qdrt':
        words(c, 4);
        break;
    case 'exte':
        words(c, 5);
        break;
    case 'carc':
        words(c, 6);
        break;
    case 'comp':
    case 'doub':
    case 'ldt ': {
        uint8_t *bytes = take(c, 8);
        if (bytes) {
            uint64_t v;
            memcpy(&v, bytes, 8);
            v = CFSwapInt64(v);
            memcpy(bytes, &v, 8);
        }
        break;
    }
    case 'abso':
    case 'ccnt':
    case 'enum':
    case 'fixd':
    case 'inde':
    case 'insl':
    case 'keyw':
    case 'kpid':
    case 'lfxd':
    case 'logi':
    case 'long':
    case 'magn':
    case 'port':
    case 'prop':
    case 'ptr ':
    case 'sect':
    case 'sign':
    case 'sing':
    case 'type':
        integer(c);
        break;
    case 'fpnt':
    case 'psn ':
        integers(c, 2);
        break;
    case 'frct':
        integers(c, 4);
        break;
    case 'decm':
        take(c, 2);
        word(c);
        break;
    case 'fsrf':
        words(c, 2);
        integers(c, 3);
        take(c, 64);
        break;
    case 'fss ':
        word(c);
        integer(c);
        take(c, 64);
        break;
    default:
        c->error = handlerNotFoundErr;
    }
}

static void dialog_items(Cursor *c) {
    int count = (int16_t)word(c) + 1;
    while (count-- > 0 && !c->error) {
        integer(c);
        rectangle(c);
        uint8_t *header = take(c, 2);
        if (!header) {
            break;
        }
        switch (header[0] & 0x7f) {
        case 0:
        case 4:
        case 5:
        case 6:
        case 8:
        case 16:
            take(c, header[1]);
            break;
        case 7:
        case 32:
        case 64:
            word(c);
            break;
        case 1:
            if (header[1] == 1) {
                c->error = errCoreEndianDataDoesNotMatchFormat;
            }
            if (header[1] > 1) {
                unsigned kind = word(c);
                if (kind >= 1 && kind <= 3) {
                    word(c);
                }
                if (kind == 8) {
                    words(c, 2);
                }
            }
            break;
        }
        align_word(c);
    }
}

static void bundles(Cursor *c) {
    integer(c);
    word(c);
    int types = (int16_t)word(c) + 1;
    while (types-- > 0 && !c->error) {
        integer(c);
        int count = (int16_t)word(c) + 1;
        if (count > 0) {
            words(c, count * 2);
        }
    }
}

static void color_table(Cursor *c) {
    integer(c);
    word(c);
    int colors = (int16_t)word(c) + 1;
    if (colors > 0) {
        words(c, colors * 4);
    }
}

static void keyboard_caps(Cursor *c) {
    rectangle(c);
    rectangle(c);
    unsigned shapes = word(c);
    while (shapes-- && !c->error) {
        unsigned points = word(c) + 1;
        words(c, points * 2);
        unsigned keys = word(c) + 1;
        words(c, keys * 3);
    }
}

static void keyboard_chars(Cursor *c) {
    word(c);
    take(c, 256);
    take(c, 128 * word(c));
    unsigned dead_keys = word(c);
    while (dead_keys-- && !c->error) {
        take(c, 2);
        take(c, 2 * word(c));
        word(c);
    }
}

static void collection(Cursor *c, bool flat) {
    if (flat) {
        integers(c, 2);
    }
    unsigned n = integer(c);
    for (unsigned i = 0; i < n && !c->error; ++i) {
        integers(c, 2);
        words(c, 2);
        if (flat) {
            integer(c);
        } else {
            take(c, word(c));
            align_word(c);
        }
    }
    if (!flat) {
        return;
    }
    integer(c);
    while (n-- && !c->error) {
        take(c, integer(c));
        align_word(c);
    }
}

static void component(Cursor *c, bool alias) {
    if (alias && c->length < 64) {
        c->error = errCoreEndianDataTooShortForFormat;
        return;
    }
    integers(c, 5);
    for (unsigned i = 0; i < 4; ++i) {
        integer(c);
        word(c);
    }
    if (alias) {
        integers(c, 5);
        if (c->length >= 70) {
            integer(c);
            words(c, 2);
        }
    } else if (c->length >= 46) {
        integers(c, 2);
        word(c);
        unsigned platforms = integer(c);
        while (platforms-- && !c->error) {
            integers(c, 2);
            words(c, 2);
        }
        if (c->length - c->pos >= 6) {
            integer(c);
            word(c);
        }
    }
}

static void extended_items(Cursor *c, bool menu) {
    if (word(c) > (menu ? 1 : 0)) {
        return;
    }
    unsigned n = word(c);
    while (n-- && !c->error) {
        if (word(c) != 1) {
            continue;
        }
        if (menu) {
            integer(c);
            take(c, 2);
            integers(c, 4);
            words(c, 3);
        } else {
            words(c, 12);
            string(c);
        }
    }
}

// Embedded offsets in keyboard and international resources are relative to
// the start of the resource. Never allow a bad offset to escape the record.
static void seek(Cursor *c, size_t offset) {
    if (c->error) {
        return;
    }
    if (offset > c->length) {
        c->error = errCoreEndianDataTooShortForFormat;
    } else {
        c->pos = offset;
    }
}

static bool expect(Cursor *c, bool condition) {
    if (!condition && !c->error) {
        c->error = errCoreEndianDataDoesNotMatchFormat;
    }
    return !c->error;
}

static void keyboard_table(Cursor *c, unsigned kind) {
    if (!expect(c, word(c) == kind)) {
        return;
    }
    unsigned size = word(c);
    switch (kind) {
    case 0x2001:
    case 0x3001:
        integer(c);
        break;
    case 0x4001: { // Key-to-character tables
        unsigned tables = integer(c);
        while (tables-- && !c->error) {
            unsigned offset = integer(c);
            size_t saved = c->pos;
            seek(c, offset);
            words(c, size);
            seek(c, saved);
        }
        break;
    }
    case 0x5001: // Dead-key state records
        while (size-- && !c->error) {
            unsigned offset = integer(c);
            size_t saved = c->pos;
            seek(c, offset);
            words(c, 2);
            unsigned format = word(c);
            unsigned count = word(c);
            if (count && !expect(c, format == 1 || format == 2)) {
                return;
            }
            while (count-- && !c->error) {
                word(c);
                if (format == 2) {
                    take(c, 2);
                    word(c);
                }
                word(c);
            }
            seek(c, saved);
        }
        break;
    case 0x6001:
        words(c, size);
        break;
    case 0x7001: {
        unsigned start = word(c), end = start;
        while (size-- && !c->error) {
            end = word(c);
        }
        if (expect(c, end >= start)) {
            words(c, (end - start) / 2);
        }
        break;
    }
    }
}

static void keyboard_layout(Cursor *c) {
    words(c, 2);
    unsigned features = integer(c);
    unsigned types = integer(c);
    // Multiple keyboard types may share the same subtable.
    CFMutableSetRef visited = CFSetCreateMutable(NULL, 0, NULL);
    if (!visited) {
        c->error = memFullErr;
        return;
    }
    while (types-- && !c->error) {
        integers(c, 2);
        unsigned offsets[5];
        for (unsigned i = 0; i < 5; ++i) {
            offsets[i] = integer(c);
            if (i < 2 && !expect(c, offsets[i] != 0)) {
                break;
            }
        }
        size_t saved = c->pos;
        for (unsigned i = 0; i < 5 && !c->error; ++i) {
            const void *key = (const void *)(uintptr_t)offsets[i];
            if (!key || CFSetContainsValue(visited, key)) {
                continue;
            }
            CFSetAddValue(visited, key);
            seek(c, offsets[i]);
            keyboard_table(c, 0x3001 + 0x1000 * i);
        }
        seek(c, saved);
    }
    CFRelease(visited);
    if (features) {
        seek(c, features);
        keyboard_table(c, 0x2001);
    }
}

static void international_dates(Cursor *c) {
    take(c, 328);
    word(c);
    if (word(c) != 0xa89f) {
        return;
    }
    words(c, 3);
    integers(c, 10);
    for (int i = 0; i < 5; ++i) {
        unsigned count = word(c);
        while (count-- && !c->error) {
            string(c);
        }
        align_word(c);
    }
}

static void break_table(Cursor *c, unsigned offset) {
    seek(c, offset);
    uint8_t *version = take(c, 1);
    if (!version) {
        return;
    }
    if (*version) {
        take(c, 1);
        words(c, 7);
        for (int i = 0; i < 4; ++i) {
            string(c);
        }
    } else {
        take(c, 256);
        words(c, word(c));
    }
}

static void sorting_table(Cursor *c) {
    words(c, 4);
    if (!expect(c, word(c) == 0xffff)) {
        return;
    }
    words(c, 6);
    unsigned first = word(c);
    break_table(c, first);
    seek(c, 24);
    unsigned second = word(c);
    words(c, 2);
    if (!expect(c, word(c) == 1)) {
        return;
    }
    words(c, 4);
    unsigned base = word(c);
    words(c, 11);
    break_table(c, second);
    if (!base) {
        return;
    }
    seek(c, base);
    words(c, 2);
    integer(c);
    words(c, 2);
    if (!expect(c, integer(c) == 0)) {
        return;
    }
    words(c, 2);
    if (!expect(c, integer(c) == 0) || !expect(c, integer(c) == 0)) {
        return;
    }
    unsigned format = word(c);
    if (!expect(c, format == 4 || format == 5) || !expect(c, word(c) == 3)) {
        return;
    }
    integers(c, 2);
    if (format == 5) {
        integer(c);
        unsigned offset = integer(c);
        take(c, 8);
        integers(c, 256);
        if (!expect(c, offset == 0x438)) {
            return;
        }
        take(c, 256);
        words(c, (c->length - c->pos) / 2);
        return;
    }
    unsigned low = word(c), high = word(c);
    if (!expect(c, word(c) == 2)) {
        return;
    }
    take(c, 2);
    for (unsigned i = low; i <= high && !c->error; ++i) {
        uint8_t *code = take(c, 2);
        if (!code) {
            return;
        }
        if (!*code) {
            words(c, 3);
            continue;
        }
        take(c, 2);
        unsigned offset = integer(c);
        size_t saved = c->pos;
        seek(c, (size_t)base + offset);
        if (!expect(c, word(c) == 1)) {
            return;
        }
        unsigned n = word(c);
        while (n-- && !c->error) {
            take(c, 2);
            words(c, 3);
        }
        seek(c, saved);
    }
}

static void token_table(Cursor *c) {
    word(c);
    integer(c);
    words(c, 2);
    if (!expect(c, word(c) == 1)) {
        return;
    }
    word(c);
    integer(c);
    word(c);
    integers(c, 3);
    unsigned strings = integer(c), numbers = integer(c), identifiers = integer(c);
    seek(c, strings);
    word(c);
    words(c, word(c) + 1);
    seek(c, numbers);
    words(c, 32 + 4 * 11);
    seek(c, identifiers);
    word(c);
    words(c, word(c));
    seek(c, 44);
    integers(c, 2);
    words(c, 8);
}

static void encoding_table(Cursor *c) {
    integer(c);
    unsigned count = word(c);
    if (count) {
        take(c, 6);
    }
    while (count-- && !c->error) {
        unsigned type = integer(c);
        take(c, 4);
        unsigned offset = integer(c), length = integer(c);
        if (type == 'ctyp') {
            size_t saved = c->pos;
            seek(c, offset);
            words(c, length / 2);
            seek(c, saved);
        }
    }
}

static size_t pixel_size(Cursor *c, bool pixmap) {
    integer(c);
    unsigned stride = word(c);
    if (pixmap) {
        stride &= 0x1fff;
    }
    int top = (int16_t)word(c);
    word(c);
    int bottom = (int16_t)word(c);
    word(c);
    return bottom >= top ? stride * (size_t)(bottom - top) : SIZE_MAX;
}

static void color_icon(Cursor *c) {
    size_t pixels = pixel_size(c, true);
    words(c, 2);
    integers(c, 3);
    words(c, 4);
    integers(c, 3);
    size_t mask = pixel_size(c, false);
    size_t mono = pixel_size(c, false);
    integer(c);
    take(c, mask);
    take(c, mono);
    color_table(c);
    take(c, pixels);
}

static void sound_data(Cursor *c, unsigned offset) {
    size_t saved = c->pos;
    seek(c, offset);
    integer(c);
    unsigned channels = integer(c);
    integers(c, 3);
    uint8_t *format = take(c, 2);
    if (!format || (*format != 0xfe && *format != 0xff)) {
        seek(c, saved);
        return;
    }
    unsigned frames = integer(c);
    uint8_t *rate = take(c, 10);
    if (!rate) {
        return;
    }
    for (int i = 0; i < 5; ++i) {
        uint8_t tmp = rate[i];
        rate[i] = rate[9 - i];
        rate[9 - i] = tmp;
    }
    if (*format == 0xfe) {
        integers(c, 5);
        words(c, 4);
    } else {
        integers(c, 3);
        unsigned bits = word(c);
        word(c);
        integers(c, 3);
        size_t samples = (size_t)channels * frames;
        switch (bits) {
        case 8:
            take(c, samples);
            break;
        case 16:
            words(c, samples);
            break;
        case 32:
            integers(c, samples);
            break;
        default:
            expect(c, false);
        }
    }
    seek(c, saved);
}

static void sound(Cursor *c) {
    unsigned format = word(c);
    if (!expect(c, format == 1 || format == 2)) {
        return;
    }
    unsigned modifiers = word(c);
    if (format == 1 && modifiers) {
        word(c);
        integer(c);
    }
    int count = (int16_t)word(c);
    while (count-- > 0 && !c->error) {
        unsigned cmd = word(c);
        word(c);
        unsigned arg = integer(c);
        if (cmd & 0x8000) {
            if (!expect(c, cmd != 0x803c)) {
                return;
            }
            sound_data(c, arg);
        }
    }
}

static void text_record(Cursor *c) {
    unsigned length = integer(c);
    if (!expect(c, length != 'mlte')) {
        return;
    }
    integer(c);
    words(c, integer(c) / 2);
    integer(c);
    unsigned runs = integer(c);
    while (runs && !c->error) {
        size_t start = c->pos;
        integers(c, 3);
        words(c, 2);
        take(c, 1);
        string(c);
        word(c);
        integer(c);
        words(c, 3);
        integer(c);
        take(c, integer(c));
        runs -= c->pos - start;
    }
    if (c->pos + 8 <= (size_t)length + 4) {
        integer(c);
        unsigned objects = integer(c);
        while (objects && !c->error) {
            integer(c);
            unsigned type = integer(c);
            integer(c);
            take(c, 1);
            objects -= 13;
            if (type == 'brlr') {
                integers(c, 3);
                word(c);
                objects -= 14;
            }
        }
    }
    if (c->length >= (size_t)length + 20) {
        integers(c, 4);
    }
}

// A phfs entry declares another resource type whose payload is an FSSpec.
// Consult these registrations only for types with no built-in converter.
static bool file_spec_type(OSType type, bool install) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static CFMutableSetRef types;
    const void *key = (const void *)((uintptr_t)type + 1);
    pthread_mutex_lock(&lock);
    if (install && !types) {
        types = CFSetCreateMutable(NULL, 0, NULL);
    }
    if (install && types) {
        CFSetAddValue(types, key);
    }
    bool found = types && CFSetContainsValue(types, key);
    pthread_mutex_unlock(&lock);
    return found;
}

static void resource(Cursor *c, OSType type, int16_t id) {
    switch (type) {
    case 'FOND':
    case 'FONT':
    case 'FRSV':
    case 'FWID':
    case 'ICN#':
    case 'ICON':
    case 'KMAP':
    case 'KSWP':
    case 'NFNT':
    case 'PAT ':
    case 'PAT#':
    case 'PICT':
    case 'SICN':
    case 'STR ':
    case 'TEXT':
    case 'alis':
    case 'atms':
    case 'avvc':
    case 'avvd':
    case 'back':
    case 'brws':
    case 'ccha':
    case 'ccol':
    case 'ccop':
    case 'cdec':
    case 'cdrw':
    case 'cfrg':
    case 'cgtx':
    case 'clrt':
    case 'covl':
    case 'cpgn':
    case 'cpic':
    case 'crec':
    case 'crow':
    case 'crrc':
    case 'ctbl':
    case 'dlle':
    case 'elin':
    case 'epcf':
    case 'fdes':
    case 'finf':
    case 'fore':
    case 'fwin':
    case 'glin':
    case 'icl4':
    case 'icl8':
    case 'icm#':
    case 'icm4':
    case 'icm8':
    case 'icns':
    case 'ics#':
    case 'ics4':
    case 'ics8':
    case 'ldbl':
    case 'lfpt':
    case 'lfrc':
    case 'lpnt':
    case 'lrct':
    case 'mLoc':
    case 'mcfg':
    case 'mcky':
    case 'mgrp':
    case 'mime':
    case 'mitq':
    case 'moov':
    case 'mp4a':
    case 'osiz':
    case 'otdr':
    case 'pcki':
    case 'pinf':
    case 'pmin':
    case 'ppat':
    case 'ppt#':
    case 'prfl':
    case 'qter':
    case 'rdes':
    case 'resf':
    case 'rsmi':
    case 'sdes':
    case 'snfo':
    case 'src#':
    case 'stri':
    case 'strn':
    case 'tpmm':
    case 'tr16':
    case 'tr96':
    case 'trot':
    case 'tsty':
        break;
    case 'itl1':
        international_dates(c);
        break;
    case 'itl2':
        sorting_table(c);
        break;
    case 'itl4':
        token_table(c);
        break;
    case 'itl5':
        encoding_table(c);
        break;
    case 'uchr':
        keyboard_layout(c);
        break;
    case 'txtn':
        text_record(c);
        break;
    case 'snd ':
        sound(c);
        break;
    case 'cicn':
        color_icon(c);
        break;
    case 'hfs ':
    case 'phfs':
        while (c->pos < c->length && !c->error) {
            integers(c, 2);
            word(c);
            if (type == 'phfs') {
                OSType alias = integer(c);
                take(c, 2);
                if (!c->error && !file_spec_type(alias, true)) {
                    c->error = memFullErr;
                }
            } else {
                word(c);
                integer(c);
                take(c, 64);
            }
        }
        break;
    case 'KCAP':
        keyboard_caps(c);
        break;
    case 'KCHR':
        keyboard_chars(c);
        break;
    case 'accl': {
        integer(c);
        int n = (int16_t)word(c);
        while (n-- > 0 && !c->error) {
            integer(c);
            int entries = (int16_t)word(c);
            if (entries > 0) {
                integers(c, entries * 2);
            }
        }
        break;
    }
    case 'alrx': {
        unsigned version = word(c);
        if (version > 1) {
            break;
        }
        integers(c, 2);
        take(c, 2);
        if (version == 0 && c->length >= 29 && c->length >= 29 + c->data[28]) {
            integers(c, 4);
        }
        string(c);
        break;
    }
    case 'badg':
        if (c->length >= 2 && (c->data[0] || c->data[1])) {
            c->error = errCoreEndianDataDoesNotMatchFormat;
            break;
        }
        words(c, 2);
        integers(c, 6);
        break;
    case 'cdci':
        take(c, 32);
        words(c, 2);
        integers(c, 4);
        take(c, 2);
        words(c, 2);
        take(c, 2);
        words(c, 4);
        integer(c);
        break;
    case 'cltn':
    case 'flac':
    case 'wind':
        collection(c, type != 'cltn');
        break;
    case 'dftb':
    case 'xmnu':
        extended_items(c, type == 'xmnu');
        break;
    case 'fttl':
        while (!c->error && c->pos < c->length && integer(c)) {
            integers(c, 2);
        }
        break;
    case 'itlb':
        words(c, 7);
        take(c, 2);
        words(c, 2);
        integer(c);
        words(c, 13);
        break;
    case 'itlm':
        words(c, 3);
        integers(c, 6);
        for (int i = 0; i < 3; ++i) {
            words(c, 2);
            words(c, word(c) * 2);
        }
        break;
    case 'kind': {
        integer(c);
        words(c, 2);
        int n = (int16_t)word(c);
        while (n-- > 0 && !c->error) {
            integer(c);
            string(c);
            align_word(c);
        }
        break;
    }
    case 'mctb':
        words(c, word(c) * 15);
        break;
    case 'open': {
        if (c->length < 8) {
            c->error = errCoreEndianDataTooShortForFormat;
            break;
        }
        integer(c);
        word(c);
        unsigned n = word(c);
        if (c->length != 8 + 4 * n) {
            c->error = errCoreEndianDataTooShortForFormat;
        } else {
            integers(c, n);
        }
        break;
    }
    case 'pNot':
    case 'pnot': {
        if (c->length < 12) {
            c->error = errCoreEndianDataTooShortForFormat;
            break;
        }
        integer(c);
        word(c);
        integer(c);
        word(c);
        if (c->length == 12) {
            break;
        }
        int n = (int16_t)word(c);
        while (n-- > 0 && !c->error) {
            integers(c, 3);
            words(c, 2);
            integer(c);
        }
        break;
    }
    case 'qfmt':
    case 'qmtr': {
        unsigned n = integer(c);
        while (n-- && !c->error) {
            if (type == 'qfmt') {
                word(c);
                string(c);
                string(c);
            } else {
                string(c);
                integers(c, 4);
            }
        }
        break;
    }
    case 'qtet': {
        integers(c, 3);
        unsigned first = integer(c);
        unsigned second = integer(c);
        take(c, first);
        take(c, second);
        break;
    }
    case 'rout':
        while (!c->error && c->pos < c->length) {
            integers(c, 4);
            uint8_t *reserved = take(c, 4);
            if (reserved && memcmp(reserved, "\0\0\0\0", 4)) {
                c->error = errCoreEndianDataDoesNotMatchFormat;
            }
        }
        break;
    case 'stg#': {
        integer(c);
        unsigned n = integer(c);
        integer(c);
        while (n-- && !c->error) {
            integers(c, 3);
            words(c, 6);
        }
        break;
    }
    case 'stgp': {
        integers(c, 2);
        word(c);
        int n = (int16_t)word(c);
        while (n-- > 0 && !c->error) {
            integers(c, 2);
            words(c, 2);
        }
        break;
    }
    case 'thar':
    case 'thnr':
        while (!c->error && c->pos < c->length) {
            integer(c);
            words(c, 2);
            integer(c);
            words(c, 2);
        }
        break;
    case 'thga':
    case 'thng':
        component(c, type == 'thga');
        break;
    case 'thnd': {
        int32_t n = integer(c);
        if (n > 0) {
            integers(c, (size_t)n * 5);
        }
        break;
    }
    case 'STR#':
        word(c);
        break;
    case 'SIZE':
        word(c);
        integers(c, 2);
        break;
    case 'MENU':
        words(c, 5);
        integer(c);
        break;
    case 'ALRT':
        rectangle(c);
        word(c);
        take(c, 2);
        if (c->pos < c->length) {
            word(c);
        }
        break;
    case 'DLOG':
    case 'WIND':
        rectangle(c);
        word(c);
        take(c, 4);
        integer(c);
        if (type == 'DLOG') {
            word(c);
        }
        string(c);
        if (c->pos < c->length) {
            align_word(c);
            word(c);
        }
        break;
    case 'CNTL':
        rectangle(c);
        word(c);
        take(c, 2);
        words(c, 3);
        integer(c);
        string(c);
        break;
    case 'CURS':
        take(c, 64);
        words(c, 2);
        break;
    case 'crsr':
        take(c, 84);
        words(c, 2);
        break;
    case 'RECT':
        rectangle(c);
        break;
    case 'DITL':
    case 'dito':
        dialog_items(c);
        break;
    case 'BNDL':
        bundles(c);
        break;
    case 'DRVR':
        take(c, 2);
        words(c, 8);
        string(c);
        break;
    case 'FREF':
        integer(c);
        word(c);
        string(c);
        break;
    case 'MENA': {
        unsigned n = word(c);
        integer(c);
        take(c, n);
        break;
    }
    case 'MBAR':
    case 'RID_':
        words(c, word(c));
        break;
    case 'Mcmd':
    case 'RidL':
        integers(c, word(c));
        break;
    case 'acur': {
        unsigned count = word(c);
        take(c, 2);
        while (count-- && !c->error) {
            word(c);
            take(c, 2);
        }
        break;
    }
    case 'actb':
    case 'cctb':
    case 'clut':
    case 'dctb':
    case 'wctb':
        color_table(c);
        break;
    case 'cpix':
    case 'isr2':
    case 'wxim':
        while (!c->error && c->pos < c->length) {
            integer(c);
        }
        break;
    case 'isrv':
    case 'thn#':
        while (!c->error && c->pos < c->length) {
            integer(c);
            word(c);
        }
        break;
    case 'utx#': {
        unsigned count = word(c);
        while (count-- && !c->error) {
            words(c, word(c));
        }
        break;
    }
    case 'uclf':
    case 'ucln':
        while (!c->error && c->pos < c->length) {
            word(c);
        }
        break;
    case 'usro':
        integer(c);
        break;
    case 'vers':
        if (c->length < 8) {
            c->error = errCoreEndianDataTooLongForFormat;
            break;
        }
        integer(c);
        word(c);
        string(c);
        string(c);
        break;
    case 'mach':
        words(c, 2);
        break;
    case 'nini':
        integers(c, 2);
        word(c);
        break;
    case 'nrct': {
        unsigned n = word(c);
        while (n-- && !c->error) {
            rectangle(c);
        }
        break;
    }
    case 'tab#':
        word(c);
        take(c, 2);
        break;
    case 'dlgx':
        word(c);
        take(c, 4);
        break;
    case 'ldes':
        if (!word(c)) {
            words(c, 4);
            take(c, 4);
            word(c);
            take(c, 2);
        }
        break;
    case 'Txtr':
        words(c, 8);
        break;
    case 'pltt': {
        unsigned colors = word(c);
        integer(c);
        word(c);
        integer(c);
        take(c, 4);
        words(c, colors * 8);
        break;
    }
    case 'scsz':
        if (c->length < 26) {
            c->error = errCoreEndianDataTooShortForFormat;
        } else {
            word(c);
            integers(c, 6);
        }
        break;
    case 'drag': {
        integers(c, 3);
        word(c);
        unsigned count = word(c);
        while (count-- && !c->error) {
            integer(c);
            words(c, 2);
            integers(c, 2);
        }
        break;
    }
    case 'INTL':
        if (id != 0) {
            c->error = paramErr;
            break;
        }
        // fall through
    case 'itl0':
        take(c, 30);
        word(c);
        break;
    case 'itlc':
        words(c, 2);
        take(c, 4);
        word(c);
        take(c, 2);
        words(c, 2);
        take(c, 32);
        break;
    case 'itlk':
        words(c, 4 * word(c));
        break;
    default:
        if (!file_spec_type(type, false)) {
            c->error = handlerNotFoundErr;
            break;
        }
        // fall through
    case 'fssP':
        word(c);
        integer(c);
        string(c);
        break;
    }
}

SWIPTERM_EXPORT OSStatus CoreEndianFlipData(OSType domain, OSType type, SInt16 id, void *data, ByteCount length,
                                            Boolean native) {
    // CarbonCore treats every other domain as Apple Event data and accepts
    // empty buffers even if the type has no handler.
    if (!length) {
        return noErr;
    }
    if (!data) {
        return paramErr;
    }
    Cursor c = {.data = data, .length = length, .native = native};
    switch (type) {
    case 'aete':
    case 'aeut':
        terminology(&c);
        break;
    case 'aedt':
        while (!c.error && c.pos < length) {
            integer(&c);
        }
        break;
    case 'utxt':
        while (!c.error && c.pos < length) {
            word(&c);
        }
        break;
    case 'styl':
        text_styles(&c);
        break;
    default:
        if (domain == kCoreEndianResourceManagerDomain) {
            resource(&c, type, id);
        } else {
            apple_event(&c, type);
        }
    }
    return c.error;
}
