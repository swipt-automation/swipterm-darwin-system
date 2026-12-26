#pragma once

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

#include "swipterm.h"

// An MDItem is the dictionary of the attributes read so far, which has at least those of the file system.
NSMutableDictionary *metadata_item(NSString *path);
id metadata_attribute(NSMutableDictionary *item, NSString *key);
// Whether Spotlight takes the directory for a single item.
BOOL metadata_is_package(NSString *path);

typedef BOOL (^metadata_condition)(NSMutableDictionary *item);

// Parses a query in the format of mdfind(1), or returns nil.
metadata_condition metadata_parse(NSString *query);
