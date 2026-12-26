#import "package_writer.h"
#import "productbuild.h"
#import "signature.h"

[[noreturn]] static void give_up(NSString *output, NSString *reason) {
    unlink(output.fileSystemRepresentation);
    fail(@"Cannot write product to \"%@\". (%@)", output, reason);
}

static void add_packages(xar_t archive, NSArray<BundleComponent *> *components) {
    for (BundleComponent *component in components) {
        xar_file_t folder = add_folder(archive, NULL, component.packageName);
        add_file(archive, folder, @"Bom", component.bomPath);
        add_uncompressed(archive, folder, @"Payload", component.payloadPath);
        add_data(archive, folder, @"PackageInfo", component.packageInfo);
    }
}

static void add_resources(xar_t archive, NSDictionary<NSString *, NSDictionary *> *localizations) {
    xar_file_t resources = NULL;
    for (NSString *localization in localizations) {
        NSDictionary *texts = localizations[localization];
        if (!texts.count) {
            continue;
        }
        resources = resources ?: add_folder(archive, NULL, @"Resources");
        xar_file_t folder = add_folder(archive, resources, [localization stringByAppendingPathExtension:@"lproj"]);
        add_data(archive, folder, @"Localizable.strings",
                 [texts.descriptionInStringsFileFormat dataUsingEncoding:NSUTF8StringEncoding]);
    }
}

// Does nothing without a directory at the path.
static void add_directory(xar_t archive, NSString *name, NSString *path) {
    NSDirectoryEnumerator<NSString *> *items = path ? [NSFileManager.defaultManager enumeratorAtPath:path] : nil;
    NSMutableDictionary<NSString *, NSValue *> *folders = [NSMutableDictionary dictionary];
    for (NSString *item in items) {
        if (!folders.count) {
            folders[@""] = [NSValue valueWithPointer:add_folder(archive, NULL, name)];
        }
        xar_file_t file = add_file(archive, folders[item.stringByDeletingLastPathComponent].pointerValue,
                                   item.lastPathComponent, [path stringByAppendingPathComponent:item]);
        folders[item] = [NSValue valueWithPointer:file];
    }
}

// Scripts keep their owner.
static void add_scripts(xar_t archive, NSString *output, NSString *name, NSString *path) {
    if (!path) {
        return;
    }
    if (access(path.fileSystemRepresentation, F_OK) != 0) {
        give_up(output, [NSString stringWithFormat:@"The file “%@” doesn’t exist.", path.lastPathComponent]);
    }
    NSString *packed = temporary_path(name);
    packing options = {
        .root = path.fileSystemRepresentation,
        .encoding = ENCODING_GZIP,
        .preserve_owner = true,
        .attributes = true,
    };
    NSString *reason = write_payload(&options, packed);
    if (reason) {
        give_up(output, reason);
    }
    add_uncompressed(archive, NULL, name, packed);
}

void write_product(NSString *path, Product *product, NSData *distribution, const product_content *content,
                   const product_signature *signature) {
    xar_t archive = create_package(path);
    if (!archive) {
        give_up(path, @(strerror(errno)));
    }
    if (signature->identity) {
        NSString *reason = add_signatures(archive, signature);
        if (reason) {
            give_up(path, reason);
        }
    }
    add_packages(archive, product.components);
    add_resources(archive, product.localizations);
    add_directory(archive, @"Symbolication", content->symbolication);
    add_directory(archive, @"SourceControlInfo", content->source_control_info);
    add_directory(archive, @"ExtraSignatures", content->extra_signatures);
    add_data(archive, NULL, @"Distribution", distribution);
    add_scripts(archive, path, @"Scripts", content->scripts);
    add_scripts(archive, path, @"PlugIns", content->plugins);
    if (xar_close(archive) != 0) {
        if (signature->identity) {
            unlink(path.fileSystemRepresentation);
            fail(@"Could not sign product at \"%@\".", path);
        }
        give_up(path, @(strerror(errno)));
    }
}
