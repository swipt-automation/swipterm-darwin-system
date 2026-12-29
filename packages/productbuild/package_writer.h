#pragma once

#import <Foundation/Foundation.h>
#include "pack.h"

// These write the archive of a package, whose members are compressed and whose folders belong to root.
xar_t create_package(NSString *path);
xar_file_t add_folder(xar_t archive, xar_file_t folder, NSString *name);
xar_file_t add_file(xar_t archive, xar_file_t folder, NSString *name, NSString *path);
xar_file_t add_uncompressed(xar_t archive, xar_file_t folder, NSString *name, NSString *path);
xar_file_t add_data(xar_t archive, xar_file_t folder, NSString *name, NSData *data);

// Write a payload, and optionally the bill of materials that lists its files. Return the reason of a failure.
NSString *write_payload(const packing *options, NSString *payload);
NSString *write_contents(const packing *options, NSString *payload, NSString *bom);
