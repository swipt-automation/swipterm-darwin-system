#pragma once

#import <Foundation/Foundation.h>

// Prints a message and returns false.
bool fail(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

bool flatten(NSString *directory, NSString *package);
// Packs the files of the payloads and scripts of a package again.
bool flatten_payloads(NSString *directory, NSString *package);
