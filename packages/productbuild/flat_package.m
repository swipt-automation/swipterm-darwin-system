#import "component.h"
#import "package_writer.h"

static NSArray<NSString *> *member_names(void) {
    return @[ @"Bom", @"Payload", @"LargeSegmentedPayload", @"Scripts", @"PackageInfo" ];
}

@implementation PackageComponent {
    NSString *_path;
    // The paths of the extracted members.
    NSMutableDictionary<NSString *, NSString *> *_members;
}

- (bool)extractMembers {
    xar_t archive = xar_open(_path.fileSystemRepresentation, READ);
    if (!archive) {
        return false;
    }
    bool valid = true, product = false;
    NSString *prefix = NSUUID.UUID.UUIDString;
    for (NSString *name in [member_names() arrayByAddingObject:@"Distribution"]) {
        xar_file_t file = archive_find(archive, name.UTF8String);
        if (!file) {
            continue;
        }
        if ([name isEqualToString:@"Distribution"]) {
            product = true;
            break;
        }
        NSString *path = temporary_path([prefix stringByAppendingPathExtension:name]);
        valid = valid && xar_extract_tofile(archive, file, path.fileSystemRepresentation) == 0;
        _members[name] = path;
    }
    xar_close(archive);
    if (product) {
        fail(@"\"%@\" is a product archive, not a component package.", _packageName);
    }
    return valid;
}

- (bool)readInformation {
    NSString *path = _members[@"PackageInfo"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    NSXMLElement *info = data ? [[NSXMLDocument alloc] initWithData:data options:0 error:nil].rootElement : nil;
    _identifier = [info attributeForName:@"identifier"].stringValue;
    _packageVersion = [info attributeForName:@"version"].stringValue ?: @"0";
    NSString *size = [[info elementsForName:@"payload"].firstObject attributeForName:@"installKBytes"].stringValue;
    _installSize = (uint64_t)size.longLongValue;
    NSMutableArray *bundles = [NSMutableArray array];
    for (NSXMLElement *element in [info elementsForName:@"bundle"]) {
        NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
        for (NSXMLNode *attribute in element.attributes) {
            attributes[attribute.name] = attribute.stringValue;
        }
        NSString *bundle = attributes[@"path"];
        if (bundle) {
            attributes[@"path"] = [bundle hasPrefix:@"./"] ? [bundle substringFromIndex:2] : bundle;
            [bundles addObject:attributes];
        }
    }
    _bundles = bundles;
    return _identifier != nil;
}

- (instancetype)initWithPath:(NSString *)path location:(NSString *)location {
    self = [super init];
    _path = path;
    _packageName = path.lastPathComponent;
    _location = location;
    _members = [NSMutableDictionary dictionary];
    if (![self extractMembers] || ![self readInformation]) {
        fail(@"Package at \"%@\" is not valid.", path);
    }
    _segmented = _members[@"LargeSegmentedPayload"] != nil;
    return self;
}

- (NSString *)addToArchive:(xar_t)archive {
    xar_file_t folder = add_folder(archive, NULL, _packageName);
    for (NSString *name in member_names()) {
        NSString *path = _members[name];
        bool packed = ![@[ @"Bom", @"PackageInfo" ] containsObject:name];
        if (path && !(packed ? add_uncompressed : add_file)(archive, folder, name, path)) {
            return [NSString stringWithFormat:@"%@: %s", name, strerror(errno)];
        }
    }
    return nil;
}

@end
