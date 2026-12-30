#pragma once
#import <Foundation/Foundation.h>
#include <sys/stat.h>

#define ASSET_ROOT @"/System/Library/AssetsV2"
#define ASSET_STAGING ASSET_ROOT @"/staging"
#define ASSET_STATE @"/private/var/db/storaged/assets"
#define IMAGE_STATE @"/private/var/db/storaged/images"
#define CRYPTEX_MOUNTS @"/private/var/run/com.apple.security.cryptexd/mnt"

// The download results of MobileAsset.
typedef NS_ENUM(NSInteger, asset_status) {
    ASSET_OK = 0,
    ASSET_FAILED = 3,
    ASSET_IO_ERROR = 4,
    ASSET_BAD_CATALOG = 5,
    ASSET_PUBLISH_FAILED = 7,
    ASSET_BAD_REQUEST = 22,
    ASSET_BAD_FORMAT = 23,
    ASSET_INCOMPLETE = 32,
    ASSET_NOT_IN_CATALOG = 36,
    ASSET_NO_SPACE = 37,
    ASSET_CORRUPT = 46,
    ASSET_NETWORK_ERROR = 47,
    ASSET_CANCELLED = 48,
    ASSET_BAD_URL = 49,
    ASSET_BAD_RESPONSE = 50,
    ASSET_TIMED_OUT = 51,
    ASSET_NO_HOST = 59,
    ASSET_NO_CONNECTION = 60,
    ASSET_CONNECTION_LOST = 61,
    ASSET_OFFLINE = 65,
    ASSET_NO_KEY = 84,
    ASSET_BAD_ARCHIVE = 85,
    ASSET_EXTRACT_FAILED = 87,
    // The result of cancelling or purging what is not there.
    ASSET_ABSENT = 3,
};

static inline id failure(NSError **error, int code) {
    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
    return nil;
}

bool valid_string(id value);
bool valid_name(id value);
int check_space(NSString *path, uint64_t required, uint64_t *shortfall, NSError **error);
bool remove_if_present(NSString *path, NSError **error);

// Fills in `info`. Returns an error number if `file` is not a file that `uid` may read.
int check_readable(NSString *file, uid_t uid, struct stat *info);

// The algorithms of CommonDigestSPI.h.
typedef NS_ENUM(uint32_t, digest_algorithm) { DIGEST_SHA1 = 8, DIGEST_SHA256 = 10, DIGEST_SHA384 = 11 };
NSData *file_digest(NSString *path, digest_algorithm algorithm, NSError **error);
NSData *data_digest(NSData *data);
NSString *hex_string(NSData *data);

// A connection to storaged, which keeps the images attached that it attached as managed.
@interface StorageClient : NSObject
@property pid_t pid;
@property bool closed;
@end

bool images_start(NSError **error);
id image_request(NSDictionary *request, uid_t uid, StorageClient *client, NSError **error);
void images_close(StorageClient *client);
int image_extract(NSString *source, NSString *volume, NSError **error);
id image_mount(NSString *source, NSString *volume, NSDictionary *component, uid_t uid, NSError **error);
bool image_attached(NSString *source);

bool components_start(NSError **error);
id component_request(NSDictionary *request, uid_t uid, NSError **error);
// Ejects and forgets the components whose cryptex bundles are in `directory`.
bool components_purge(NSString *directory, uid_t uid, NSError **error);

bool assets_start(NSError **error);
id asset_request(NSDictionary *request, uid_t uid, bool (^progress)(uint64_t), NSError **error);
NSDictionary *asset_catalog(NSData *data, NSString *type, NSString *server);
NSString *asset_identifier(NSDictionary *attributes);
asset_status asset_extract(NSDictionary *record, NSString *archive, NSString *destination, NSError **error);

asset_status catalog_fetch(NSString *type, NSDictionary *request, NSString *path, NSError **error);
asset_status asset_transfer(NSDictionary *record, NSString *path, NSDictionary *options, bool (^progress)(uint64_t),
                            NSError **error);
bool transfer_cancel(NSString *path);
