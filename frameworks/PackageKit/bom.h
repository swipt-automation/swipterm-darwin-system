#pragma once

#import <Foundation/Foundation.h>

typedef NS_ENUM(uint8_t, BOMFileType) {
    BOMFileTypeFile = 1,
    BOMFileTypeDirectory = 2,
    BOMFileTypeLink = 3,
    BOMFileTypeDevice = 4,
};

@interface BOMFile : NSObject
// Relative to the root of the bill of materials, whose own path is empty.
@property(copy) NSString *path;
@property BOMFileType type;
@property uint16_t mode;
@property uint32_t uid;
@property uint32_t gid;
@property uint32_t modificationTime;
@property uint32_t size;
@property uint32_t checksum;
@property(copy) NSString *linkTarget;
@end

// Returns the files that a bill of materials lists, each directory before its content, or nil when it is damaged.
NSArray<BOMFile *> *bom_files(NSData *data);
