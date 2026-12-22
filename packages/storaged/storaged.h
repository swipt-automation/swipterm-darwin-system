#pragma once
#import <Foundation/Foundation.h>

#define ASSET_ROOT @"/System/Library/AssetsV2"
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

// The attached disk images by source. Its lock also covers the installed assets, whose images can be attached.
extern NSMutableDictionary *images;

bool images_start(NSError **error);
id image_request(NSDictionary *request, uid_t uid, NSError **error);
int image_extract(NSString *source, NSString *volume, int (^measured)(uint64_t, NSError **), NSError **error);
id image_mount(NSString *source, NSString *volume, NSString *path, uid_t uid, NSError **error);
bool image_attached(NSString *volume);

id component_request(NSDictionary *request, uid_t uid, NSError **error);
NSData *component_digest(NSString *path, NSError **error);
NSDictionary *component_verify(NSString *data, NSError **error);

id asset_request(NSDictionary *request, uid_t uid, bool (^progress)(uint64_t), NSError **error);
int assets_recover(void);
NSDictionary *asset_record(NSString *receipt, NSString *asset, NSError **error);
NSDictionary *asset_catalog(NSData *data, NSString *type);
NSString *asset_identifier(NSDictionary *attributes);
asset_status asset_extract(NSDictionary *record, NSString *archive, NSString *destination);

asset_status catalog_fetch(NSString *type, NSDictionary *request, NSString *path, NSString *original, NSError **error);
asset_status asset_transfer(NSDictionary *record, NSString *path, NSDictionary *network, bool (^progress)(uint64_t),
                            NSError **error);
bool transfer_cancel(NSString *path);
