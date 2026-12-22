/*
 This file is part of Darling.

 Copyright (C) 2026 redminote11tech

 Darling is free software: you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation, either version 3 of the License, or
 (at your option) any later version.

 Darling is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with Darling.  If not, see <http://www.gnu.org/licenses/>.
*/

// Adapted from darling-foundation 2a40b6c8aaa01c6a18985d5c9027ac88a31d088e
// for ARC and macOS lock date behavior on 2026-12-21.
#import "foundation.h"

#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

@interface SwiptermDistributedLock : NSObject
- (instancetype)initWithPath:(NSString *)path;
- (void)unlock;
@end

@implementation SwiptermDistributedLock {
    NSString *_path;
    BOOL _isLocked;
}

+ (instancetype)lockWithPath:(NSString *)path {
    return [[self alloc] initWithPath:path];
}

- (instancetype)initWithPath:(NSString *)path {
    if (!path.isAbsolutePath) {
        return nil;
    }
    if ((self = [super init])) {
        _path = [path copy];
    }
    return self;
}

- (void)dealloc {
    if (_isLocked) {
        [self unlock];
    }
}

- (BOOL)tryLock {
    if (_isLocked || mkdir(_path.fileSystemRepresentation, 0777) != 0) {
        return NO;
    }
    _isLocked = YES;
    return YES;
}

- (void)unlock {
    if (!_isLocked) {
        return;
    }
    rmdir(_path.fileSystemRepresentation);
    _isLocked = NO;
}

- (void)breakLock {
    const char *path = _path.fileSystemRepresentation;
    if (rmdir(path) == 0 || (errno == ENOTDIR && unlink(path) == 0)) {
        _isLocked = NO;
    }
}

- (NSDate *)lockDate {
    struct stat st;
    if (stat(_path.fileSystemRepresentation, &st) != 0) {
        return [NSDate dateWithTimeIntervalSinceReferenceDate:0];
    }
    return [NSDate dateWithTimeIntervalSince1970:st.st_mtimespec.tv_sec + st.st_mtimespec.tv_nsec / 1e9];
}

@end
