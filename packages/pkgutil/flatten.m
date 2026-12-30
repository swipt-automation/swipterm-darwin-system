#include <dirent.h>
#include <sys/param.h>
#include <sys/xattr.h>
#import "expand.h"
#import "package_writer.h"
#import "pkgutil.h"

// Lets an action write to a temporary file.
static NSString *with_temporary_file(NSString *(^action)(NSString *path)) {
    NSString *path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[@"pkgutil." stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *reason = action(path);
    unlink(path.fileSystemRepresentation);
    return reason;
}

static NSString *add_scripts(xar_t archive, xar_file_t folder, NSString *directory, bool attributes) {
    return with_temporary_file(^(NSString *packed) {
        packing options = {
            .root = directory.fileSystemRepresentation,
            .encoding = ENCODING_GZIP,
            .preserve_owner = true,
            .attributes = attributes,
        };
        NSString *reason = write_payload(&options, packed);
        if (!reason) {
            add_uncompressed(archive, folder, @"Scripts", packed);
        }
        return reason;
    });
}

static bool add_directory(xar_t archive, xar_file_t folder, NSString *directory) {
    DIR *items = opendir(directory.fileSystemRepresentation);
    if (!items) {
        return fail(@"Could not open directory: %@", directory);
    }
    bool added = true;
    for (struct dirent *item; added && (item = readdir(items));) {
        NSString *name = @(item->d_name);
        if ([@[ @".", @"..", @"Scripts.tmp" ] containsObject:name]) {
            continue;
        }
        NSString *path = [directory stringByAppendingFormat:@"/%@", name];
        struct stat info;
        if (stat(path.fileSystemRepresentation, &info) != 0) {
            added = fail(@"Could not gather information on %@. Error %d: %s", path, errno, strerror(errno));
        } else if (S_ISDIR(info.st_mode) && [name isEqualToString:@"Scripts"]) {
            NSString *reason = add_scripts(archive, folder, path, false);
            added = !reason || fail(@"Error encountered while adding scripts to package. (%@)", reason);
        } else if (S_ISDIR(info.st_mode)) {
            // A directory that cannot be read to its end does not stop the others.
            add_directory(archive, xar_add_folder(archive, folder, item->d_name, &info), path);
        } else {
            bool packed = is_payload(name);
            xar_opt_set(archive, XAR_OPT_COMPRESSION, packed ? XAR_OPT_VAL_NONE : XAR_OPT_VAL_BZIP);
            added = add_file(archive, folder, name, path) ||
                    fail(@"Error encountered while adding file to package: %@", path);
        }
    }
    closedir(items);
    return added;
}

bool flatten(NSString *directory, NSString *package) {
    xar_t archive = xar_open(package.fileSystemRepresentation, WRITE);
    if (!archive) {
        return fail(@"Could not open package for creation: %@", package);
    }
    return add_directory(archive, NULL, directory) && xar_close(archive) == 0;
}

static bool is_directory(NSString *path) {
    BOOL directory;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] && directory;
}

static NSString *payload_path(NSString *directory) {
    NSString *segmented = [directory stringByAppendingPathComponent:@"LargeSegmentedPayload"];
    return [NSFileManager.defaultManager fileExistsAtPath:segmented]
               ? segmented
               : [directory stringByAppendingPathComponent:@"Payload"];
}

// All payloads get the encoding that the first one had before it was expanded.
static payload_encoding original_encoding(NSString *product) {
    NSString *package = nil;
    if (is_directory(payload_path(product))) {
        package = product;
    } else {
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:product error:nil]) {
            if ([name.pathExtension isEqualToString:@"pkg"]) {
                package = [product stringByAppendingPathComponent:name];
                break;
            }
        }
    }
    payload_encoding encoding = ENCODING_GZIP;
    if (package && getxattr(package.fileSystemRepresentation, PAYLOAD_ENCODING_ATTRIBUTE, &encoding, sizeof(encoding),
                            0, 0) < 0 &&
        errno != ENOATTR) {
        fail(@"Warning: Could not read payload encoding for %@: %s\n  The payload will be re-compressed with the "
             @"default encoding.",
             package, strerror(errno));
    }
    return encoding;
}

static void set_payload_size(NSXMLDocument *info, uint64_t count, uint64_t size) {
    NSXMLElement *payload = [info.rootElement elementsForName:@"payload"].firstObject;
    if (!payload) {
        payload = [NSXMLElement elementWithName:@"payload"];
        [info.rootElement insertChild:payload atIndex:0];
    }
    for (NSString *name in @[ @"numberOfFiles", @"installKBytes" ]) {
        [payload removeAttributeForName:name];
    }
    [payload addAttribute:[NSXMLNode attributeWithName:@"numberOfFiles" stringValue:@(count).stringValue]];
    [payload addAttribute:[NSXMLNode attributeWithName:@"installKBytes" stringValue:@(size / 1024).stringValue]];
}

static NSString *add_payload(xar_t archive, xar_file_t folder, NSString *directory, payload_encoding encoding,
                             NSXMLDocument *info) {
    return with_temporary_file(^(NSString *payload) {
        return with_temporary_file(^(NSString *bom) {
            __block uint64_t count = 0, size = 0;
            packing options = {
                .root = directory.fileSystemRepresentation,
                .encoding = encoding,
                .segments = [directory.lastPathComponent isEqualToString:@"LargeSegmentedPayload"],
                .preserve_owner = true,
                .attributes = true,
                .visit =
                    ^(const char *, const struct stat *status, bool attributes) {
                        ++count;
                        // Directories and links take up a block.
                        size += attributes                    ? 0
                                : S_ISREG(status->st_mode) ? roundup((uint64_t)status->st_size, 512)
                                                             : 512;
                    },
            };
            NSString *reason = write_contents(&options, payload, bom);
            if (!reason) {
                add_file(archive, folder, @"Bom", bom);
                add_uncompressed(archive, folder, directory.lastPathComponent, payload);
                set_payload_size(info, count, size);
            }
            return reason;
        });
    });
}

static NSString *add_package(xar_t archive, xar_file_t folder, NSString *directory, payload_encoding encoding) {
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"PackageInfo"]
                                          options:0
                                            error:&error];
    NSXMLDocument *info =
        data ? [[NSXMLDocument alloc] initWithData:data options:0 error:&error] : nil;
    if (!info) {
        return error.localizedDescription;
    }
    NSString *reason = nil;
    NSString *payload = payload_path(directory);
    NSString *scripts = [directory stringByAppendingPathComponent:@"Scripts"];
    if (is_directory(payload)) {
        reason = add_payload(archive, folder, payload, encoding, info);
    } else if ([NSFileManager.defaultManager fileExistsAtPath:payload]) {
        reason = [payload stringByAppendingString:@" is not a directory"];
    }
    if (!reason && is_directory(scripts)) {
        reason = add_scripts(archive, folder, scripts, true);
    }
    add_data(archive, folder, @"PackageInfo",
             [info XMLDataWithOptions:NSXMLNodePrettyPrint | NSXMLNodeCompactEmptyElement]);
    return reason;
}

// The archive only gets the folders that contain something.
static xar_file_t folder_at(xar_t archive, NSMutableDictionary<NSString *, NSValue *> *folders, NSString *path) {
    if (!path.length) {
        return NULL;
    }
    if (!folders[path]) {
        xar_file_t parent = folder_at(archive, folders, path.stringByDeletingLastPathComponent);
        folders[path] = [NSValue valueWithPointer:add_folder(archive, parent, path.lastPathComponent)];
    }
    return folders[path].pointerValue;
}

static NSString *add_product(xar_t archive, NSString *directory, payload_encoding encoding) {
    NSMutableDictionary<NSString *, NSValue *> *folders = [NSMutableDictionary dictionary];
    NSDirectoryEnumerator<NSString *> *items = [NSFileManager.defaultManager enumeratorAtPath:directory];
    for (NSString *item in items) {
        NSString *path = [directory stringByAppendingPathComponent:item];
        bool is_file = ![items.fileAttributes.fileType isEqualToString:NSFileTypeDirectory];
        NSString *reason = nil;
        if (is_file) {
            xar_file_t folder = folder_at(archive, folders, item.stringByDeletingLastPathComponent);
            if (!add_file(archive, folder, item.lastPathComponent, path)) {
                reason = [NSString stringWithFormat:@"%@: %s", path, strerror(errno)];
            }
        } else if ([item isEqualToString:@"Scripts"]) {
            reason = add_scripts(archive, NULL, path, true);
            [items skipDescendants];
        } else if ([item.pathExtension isEqualToString:@"pkg"]) {
            reason = add_package(archive, folder_at(archive, folders, item), path, encoding);
            [items skipDescendants];
        }
        if (reason) {
            return reason;
        }
    }
    return nil;
}

bool flatten_payloads(NSString *directory, NSString *package) {
    if (!is_directory(directory)) {
        return fail(@"Could not read product archive: %@", directory);
    }
    payload_encoding encoding = original_encoding(directory);
    xar_t archive = create_package(package);
    if (!archive) {
        return fail(@"Could not write archive to %@ (%s)", package, strerror(errno));
    }
    NSString *info = [directory stringByAppendingPathComponent:@"PackageInfo"];
    NSString *reason = [NSFileManager.defaultManager fileExistsAtPath:info]
                           ? add_package(archive, NULL, directory, encoding)
                           : add_product(archive, directory, encoding);
    if (xar_close(archive) != 0 && !reason) {
        reason = @(strerror(errno));
    }
    return !reason || fail(@"Error flattening %@ (%@)", directory, reason);
}
