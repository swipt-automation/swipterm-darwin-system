#pragma once

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>

// Parses [-][BE|LE]{F|[U]I}{8|16|24|32|64} or a format identifier, then
// [@sample_rate][/format_flags][#frames_per_packet]. What the text leaves open is zero; `has_order` is whether it names
// a byte order.
typedef struct {
    AudioStreamBasicDescription description;
    bool has_order;
} data_format;

typedef struct {
    char text[20];
} code_text;

bool parse_data_format(const char *text, data_format *format);
bool parse_code(const char *text, UInt32 *code);

// Fills in what `format` leaves open from the source and from what the file type can hold.
OSStatus resolve_data_format(AudioFileTypeID type, const data_format *format, const AudioStreamBasicDescription *source,
                             UInt32 source_depth, AudioStreamBasicDescription *result);

// The type for the extension of a path, or 0.
AudioFileTypeID type_for_path(const char *path, const data_format *format);

// Each returns an array to release, of `count` elements.
UInt32 *copy_file_types(UInt32 *count);
UInt32 *copy_data_formats(AudioFileTypeID type, UInt32 *count);
AudioStreamBasicDescription *copy_descriptions(AudioFileTypeID type, UInt32 format, UInt32 *count);
void file_type_name(AudioFileTypeID type, char *name, size_t size);
// Extensions with their dots, separated by `separator`; the first of them alone without one.
void file_type_extensions(AudioFileTypeID type, const char *separator, char *extensions, size_t size);

void describe_format(const AudioStreamBasicDescription *format, char *text, size_t size);
// PCM as parse_data_format() takes it.
void name_pcm(const AudioStreamBasicDescription *format, char *text, size_t size);
code_text code_name(UInt32 code);
// 'code' for a status made of characters, the number for others.
code_text status_name(OSStatus status);
