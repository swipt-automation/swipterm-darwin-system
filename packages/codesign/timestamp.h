#pragma once

#import <Foundation/Foundation.h>

OSStatus signing_timestamp(NSData *cms, NSArray *certificates, NSDate **timestamp);
