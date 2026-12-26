#import "storaged.h"
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

static NSURLSessionConfiguration *configuration(NSDictionary *options) {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.HTTPCookieStorage = nil;
    config.URLCredentialStorage = nil;
    config.URLCache = nil;
    config.HTTPAdditionalHeaders = @{@"User-Agent" : @"MobileAsset"};
    config.allowsCellularAccess = [options[@"allowsCellularAccess"] boolValue];
    config.allowsExpensiveNetworkAccess = [options[@"allowsExpensive"] boolValue];
    if (options[@"allowsConstrained"]) {
        config.allowsConstrainedNetworkAccess = [options[@"allowsConstrained"] boolValue];
    }
    config.discretionary = [options[@"discretionary"] boolValue];
    int64_t timeout = [options[@"timeoutIntervalForResource"] longLongValue];
    if (timeout > 0) {
        config.timeoutIntervalForResource = timeout;
    }
    return config;
}

static asset_status transfer_error(NSError *error) {
    if ([error.domain isEqual:NSURLErrorDomain]) {
        switch (error.code) {
        case NSURLErrorNotConnectedToInternet:
            return ASSET_OFFLINE;
        case NSURLErrorCannotConnectToHost:
            return ASSET_NO_CONNECTION;
        case NSURLErrorCannotFindHost:
            return ASSET_NO_HOST;
        case NSURLErrorNetworkConnectionLost:
            return ASSET_CONNECTION_LOST;
        case NSURLErrorTimedOut:
            return ASSET_TIMED_OUT;
        case NSURLErrorCancelled:
            return ASSET_CANCELLED;
        default:
            return ASSET_NETWORK_ERROR;
        }
    }
    return ASSET_FAILED;
}

static NSMutableDictionary *running_tasks(void) {
    static NSMutableDictionary *tasks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tasks = [NSMutableDictionary dictionary]; });
    return tasks;
}

static void run_transfer(NSString *key, NSURLSessionTask *task, dispatch_semaphore_t done) {
    NSMutableDictionary *tasks = running_tasks();
    @synchronized(tasks) {
        tasks[key] = task;
        [task resume];
    }
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    @synchronized(tasks) {
        [tasks removeObjectForKey:key];
    }
}

bool transfer_cancel(NSString *path) {
    NSDictionary *tasks = running_tasks();
    @synchronized(tasks) {
        NSURLSessionTask *task = tasks[path];
        if (!task || task.state != NSURLSessionTaskStateRunning) {
            return false;
        }
        [task cancel];
        return true;
    }
}

asset_status catalog_fetch(NSString *type, NSDictionary *request, NSString *path, NSError **error) {
    NSMutableDictionary *parameters = [@{
        @"AssetType" : type,
        @"ProductName" : @"macOS",
        @"ClientVersion" : @2,
        @"AssetAudience" : request[@"audience"] ?: @"02d8e57e-dd1c-4090-aa50-b4ed2aef0062"
    } mutableCopy];
    NSDictionary *options = request[@"options"];
    [parameters addEntriesFromDictionary:options[@"AdditionalServerParams"] ?: @{}];
    if (![NSJSONSerialization isValidJSONObject:parameters]) {
        return ASSET_BAD_REQUEST;
    }
    NSString *server = request[@"server"] ?: @"https://gdmf.apple.com/v2/assets";
    NSURL *url = [NSURL URLWithString:server];
    if (!url) {
        return ASSET_BAD_URL;
    }
    NSMutableURLRequest *post = [NSMutableURLRequest requestWithURL:url];
    post.HTTPMethod = @"POST";
    post.HTTPBody = [NSJSONSerialization dataWithJSONObject:parameters options:0 error:error];
    [post setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *body;
    __block NSError *failure;
    __block NSInteger status;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration(options)];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:post
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *issue) {
                                                status = [(NSHTTPURLResponse *)response statusCode];
                                                body = data;
                                                failure = issue;
                                                dispatch_semaphore_signal(done);
                                            }];
    run_transfer(NSUUID.UUID.UUIDString, task, done);
    [session finishTasksAndInvalidate];
    if (failure) {
        *error = failure;
        return transfer_error(failure);
    }
    if (status != 200) {
        return ASSET_BAD_RESPONSE;
    }
    NSDictionary *catalog = asset_catalog(body, type, server);
    if (!catalog) {
        return ASSET_BAD_CATALOG;
    }
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:catalog
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:error];
    if (!xml) {
        return ASSET_IO_ERROR;
    }
    NSData *previous = [NSData dataWithContentsOfFile:path];
    NSString *purged = [path stringByAppendingString:@".purged"];
    if (previous && ![previous writeToFile:purged options:NSDataWritingAtomic error:error]) {
        return ASSET_IO_ERROR;
    }
    return [xml writeToFile:path options:NSDataWritingAtomic error:error] ? ASSET_OK : ASSET_IO_ERROR;
}

@interface AssetTransfer : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) int file;
@property(nonatomic) uint64_t received;
@property(nonatomic) uint64_t size;
@property(nonatomic) asset_status status;
@property(nonatomic) dispatch_semaphore_t done;
@property(nonatomic, copy) bool (^progress)(uint64_t);
@property(nonatomic) NSTimeInterval lastUpdate;
@property(nonatomic, strong) NSError *error;
@end

@implementation AssetTransfer

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSHTTPURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    (void)session;
    (void)task;
    if (response.statusCode == 200) {
        if (ftruncate(_file, 0) || lseek(_file, 0, SEEK_SET) < 0) {
            _status = ASSET_IO_ERROR;
        }
        _received = 0;
    } else {
        NSString *range = [response valueForHTTPHeaderField:@"Content-Range"];
        NSString *expected = [NSString stringWithFormat:@"bytes %llu-", _received];
        if (response.statusCode != 206 || ![range hasPrefix:expected]) {
            _status = ASSET_BAD_RESPONSE;
        }
    }
    completion(_status ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    if (_status) {
        return;
    }
    if (_received + data.length > _size) {
        _status = ASSET_CORRUPT;
    }
    for (size_t i = 0; !_status && i < data.length;) {
        ssize_t n = write(_file, (const char *)data.bytes + i, data.length - i);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            _status = errno == ENOSPC ? ASSET_NO_SPACE : ASSET_IO_ERROR;
            break;
        }
        _received += n;
        i += n;
    }
    NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (!_status && (now - _lastUpdate >= 0.5 || _received == _size)) {
        if (!_progress(_received)) {
            _status = ASSET_CANCELLED;
        }
        _lastUpdate = now;
    }
    if (_status) {
        [task cancel];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    if (!_status && error) {
        _error = error;
        _status = transfer_error(error);
    }
    dispatch_semaphore_signal(_done);
}

@end

asset_status asset_transfer(NSDictionary *record, NSString *path, NSDictionary *options, bool (^progress)(uint64_t),
                            NSError **error) {
    NSURL *url = [NSURL URLWithString:[record[@"__BaseURL"] stringByAppendingString:record[@"__RelativePath"]]];
    if (![url.scheme isEqual:@"https"]) {
        return ASSET_BAD_URL;
    }
    AssetTransfer *transfer = [AssetTransfer new];
    transfer.size = [record[@"_DownloadSize"] unsignedLongLongValue];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        return errno == ENOSPC ? ASSET_NO_SPACE : ASSET_IO_ERROR;
    }
    off_t offset = lseek(fd, 0, SEEK_END);
    if (offset < 0 || (uint64_t)offset > transfer.size) {
        close(fd);
        return ASSET_CORRUPT;
    }
    transfer.file = fd;
    transfer.received = offset;
    if (transfer.received < transfer.size) {
        transfer.progress = progress;
        transfer.done = dispatch_semaphore_create(0);
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        if (offset) {
            [request setValue:[NSString stringWithFormat:@"bytes=%lld-", offset] forHTTPHeaderField:@"Range"];
        }
        NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration(options)
                                                              delegate:transfer
                                                         delegateQueue:nil];
        run_transfer(path, [session dataTaskWithRequest:request], transfer.done);
        [session finishTasksAndInvalidate];
        *error = transfer.error;
    }
    close(fd);
    return transfer.status ?: (transfer.received == transfer.size ? ASSET_OK : ASSET_INCOMPLETE);
}
