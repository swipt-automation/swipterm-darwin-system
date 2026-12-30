#pragma once

#import <Foundation/Foundation.h>
#include "payload.h"

// Visits the members of an archive, each folder before its content.
void each_member(xar_t archive, void (^action)(xar_file_t file, NSString *path));

// Whether the member packs the files that its package installs.
bool is_payload(NSString *path);

// Extracts a member to a new path. With a place for the encoding, extracts the files that the member packs to a new
// directory instead. Returns the reason of a failure.
NSString *extract_member(xar_t archive, xar_file_t file, NSString *target, payload_encoding *unpacked);
