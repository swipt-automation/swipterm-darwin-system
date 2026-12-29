#import "PackageKit.h"

@implementation PKInstallClient {
    id<PKInstallClientDelegate> _delegate;
    PKInstallOperation *_operation;
    dispatch_source_t _timer;
    double _progress;
}

+ (BOOL)registerAuthorization:(void *)authorization {
    return authorization != NULL;
}

- (instancetype)initWithRequest:(PKInstallRequest *)request
                       delegate:(id<PKInstallClientDelegate>)delegate
                          error:(NSError **)error {
    return [self initWithRequest:request delegate:delegate options:0 error:error];
}

- (instancetype)initWithRequest:(PKInstallRequest *)request
                       delegate:(id<PKInstallClientDelegate>)delegate
                        options:(NSUInteger)options
                          error:(NSError **)error {
    (void)options;
    if (!request) {
        if (error) {
            *error = install_error(PKInstallErrorNoPackages, nil, nil);
        }
        return nil;
    }
    if ((self = [super init])) {
        _request = request;
        _delegate = delegate;
        _installToken = NSUUID.UUID.UUIDString;
        _operation = [[PKInstallOperation alloc] initWithRequest:request token:_installToken];
        // Delegates live on the main thread, as they do on macOS.
        dispatch_async(dispatch_get_main_queue(), ^{ [self start]; });
    }
    return self;
}

- (void)start {
    if ([_delegate respondsToSelector:@selector(installClientDidBegin:)]) {
        [_delegate installClientDidBegin:self];
    }
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(_timer, ^{ [self reportProgress]; });
    dispatch_activate(_timer);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL installed = [self->_operation run:&error];
        dispatch_async(dispatch_get_main_queue(), ^{ [self finish:installed error:error]; });
    });
}

- (void)reportProgress {
    if (![_delegate respondsToSelector:@selector(installClient:currentState:package:progress:timeRemaining:)]) {
        return;
    }
    int state;
    PKPackage *package;
    @synchronized(_operation) {
        state = _operation.state;
        package = _operation.package;
    }
    _progress = MAX(_progress, MIN(_operation.progress, 99.5));
    [_delegate installClient:self
                currentState:state
                     package:package
                    progress:state == 0 && _progress == 0 ? -1 : _progress
               timeRemaining:-1];
}

- (void)finish:(BOOL)installed error:(NSError *)error {
    dispatch_source_cancel(_timer);
    _timer = nil;
    id<PKInstallClientDelegate> delegate = _delegate;
    _delegate = nil;
    if (!installed) {
        if ([delegate respondsToSelector:@selector(installClient:didFailWithError:)]) {
            [delegate installClient:self didFailWithError:error];
        }
    } else if ([delegate respondsToSelector:@selector(installClientDidFinish:)]) {
        [delegate installClientDidFinish:self];
    }
}

@end
