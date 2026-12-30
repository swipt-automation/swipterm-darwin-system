#import "foundation.h"

#import <objc/runtime.h>
#include <errno.h>
#include <stdlib.h>

// MARK: - Streams

static void stream_results_init(void) {
    NSArray<Class> *classes =
        [NSOrderedSet orderedSetWithObjects:NSStream.class, NSInputStream.class, NSOutputStream.class,
                                            object_getClass([NSInputStream inputStreamWithData:NSData.data]),
                                            object_getClass([NSOutputStream outputStreamToMemory]), nil]
            .array;
    hook_cluster(classes, @selector(streamError), false, ^id(IMP original) {
        return ^NSError *(id self) {
            return guest_file_error(((NSError * (*)(id, SEL)) original)(self, @selector(streamError)));
        };
    });
    hook_cluster(classes, @selector(propertyForKey:), false, ^id(IMP original) {
        return ^id(id self, NSStreamPropertyKey key) {
            return guest_result(((id (*)(id, SEL, NSString *))original)(self, @selector(propertyForKey:), key));
        };
    });
}

// MARK: - Cache

static NSURL *cache_directory(NSString *subpath) {
    NSString *base = guest_search_paths(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *name = NSBundle.mainBundle.bundleIdentifier ?: @(getprogname());
    NSString *path = [base stringByAppendingPathComponent:name];
    // CFNetwork appends diskPath to the application's cache directory. Only directoryURL is an absolute location.
    if (subpath.length != 0) {
        path = [path stringByAppendingPathComponent:subpath];
    }
    return url_for_host_path(host_path(path, true), YES);
}

static void url_cache_init(void) {
    typedef void *(*initializer)(void *, SEL, NSUInteger, NSUInteger, id);
    Class cache = objc_lookUpClass("NSURLCache");
    SEL directory = @selector(initWithMemoryCapacity:diskCapacity:directoryURL:);
    initializer init_directory = (initializer)method_getImplementation(class_getInstanceMethod(cache, directory));
    SEL selectors[] = { directory, @selector(initWithMemoryCapacity:diskCapacity:diskPath:) };
    for (size_t i = 0; i < sizeof(selectors) / sizeof(*selectors); ++i) {
        SEL selector = selectors[i];
        Method method = class_getInstanceMethod(cache, selector);
        initializer original = (initializer)method_getImplementation(method);
        // CFNetwork creates the shared cache itself, so a route limited to guest callers misses its initializer.
        IMP replacement = imp_implementationWithBlock(^void *(void *self, NSUInteger memory, NSUInteger disk, id path) {
            if (disk == 0 || path != nil) {
                return original(self, selector, memory, disk, path);
            }
            NSURL *url = cache_directory(nil);
            return init_directory(self, directory, memory, url == nil ? 0 : disk, url);
        });
        method_setImplementation(method, replacement);
        hook(cache, selector, false, ^id(IMP shared) {
            return ^void *(void *self, NSUInteger memory, NSUInteger disk, id path) {
                if (path == nil) {
                    return ((initializer)shared)(self, selector, memory, disk, path);
                }
                NSURL *url = selector == directory ? resource_url(path, true) : cache_directory(path);
                return init_directory(self, directory, memory, url == nil ? 0 : disk, url);
            };
        });
    }
    for (NSString *name in @[ @"_cacheDirectory", @"_diskCacheDefaultPath" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(cache, selector, false, ^id(IMP original) {
            return ^id(id self) { return guest_result(((id (*)(id, SEL))original)(self, selector)); };
        });
    }
}

// MARK: - Requests and responses

static NSURLRequest *file_request(NSURLRequest *request, bool host) {
    NSURL *url = request.URL;
    if (!url.isFileURL) {
        return request;
    }
    NSURL *mapped = host ? resource_url(url, true) : guest_url(url);
    if (mapped == nil) {
        return nil;
    }
    if (url == mapped) {
        return request;
    }
    NSMutableURLRequest *copy = request.mutableCopy;
    copy.URL = mapped;
    return copy.copy;
}

static id task_input(id input) {
    if ([input isKindOfClass:NSURLRequest.class]) {
        return file_request(input, true);
    }
    if ([input isKindOfClass:NSURL.class]) {
        return resource_url(input, true);
    }
    if ([input isKindOfClass:NSString.class]) {
        return host_path(input, true);
    }
    return input;
}

static NSURLResponse *guest_response(NSURLResponse *response) {
    NSURL *url = response.URL;
    NSURL *guest = guest_url(url);
    if (url == guest) {
        return response;
    }
    return [[NSURLResponse alloc] initWithURL:guest
                                     MIMEType:response.MIMEType
                        expectedContentLength:response.expectedContentLength
                             textEncodingName:response.textEncodingName];
}

// MARK: - Session delegates

@interface SwiptermSessionDelegate : NSObject
@property(nonatomic, strong) id delegate;
- (id)_URLSession:(NSURLSession *)session downloadTaskNeedsDownloadDirectory:(NSURLSessionDownloadTask *)task;
@end

@implementation SwiptermSessionDelegate

- (BOOL)respondsToSelector:(SEL)selector {
    return [_delegate respondsToSelector:selector];
}

- (BOOL)conformsToProtocol:(Protocol *)protocol {
    return [_delegate conformsToProtocol:protocol];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return _delegate;
}

- (id)_URLSession:(NSURLSession *)session downloadTaskNeedsDownloadDirectory:(NSURLSessionDownloadTask *)task {
    return task_input([_delegate _URLSession:session downloadTaskNeedsDownloadDirectory:task]);
}

- (void)URLSession:(NSURLSession *)session
                 downloadTask:(NSURLSessionDownloadTask *)task
    didFinishDownloadingToURL:(NSURL *)url {
    [_delegate URLSession:session downloadTask:task didFinishDownloadingToURL:guest_url(url)];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [_delegate URLSession:session task:task didCompleteWithError:guest_file_error(error)];
}

- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error {
    [_delegate URLSession:session didBecomeInvalidWithError:guest_file_error(error)];
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    [_delegate URLSession:session
                  dataTask:task
        didReceiveResponse:guest_response(response)
         completionHandler:completion];
}

- (void)URLSession:(NSURLSession *)session
                       task:(NSURLSessionTask *)task
    willBeginDelayedRequest:(NSURLRequest *)request
          completionHandler:(void (^)(NSURLSessionDelayedRequestDisposition, NSURLRequest *))completion {
    [_delegate URLSession:session
                           task:task
        willBeginDelayedRequest:file_request(request, false)
              completionHandler:^(NSURLSessionDelayedRequestDisposition disposition, NSURLRequest *replacement) {
                  completion(disposition, file_request(replacement, true));
              }];
}

- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completion {
    [_delegate URLSession:session
                              task:task
        willPerformHTTPRedirection:response
                        newRequest:file_request(request, false)
                 completionHandler:^(NSURLRequest *replacement) { completion(file_request(replacement, true)); }];
}

@end

static id session_delegate(id delegate) {
    if (delegate == nil || object_getClass(delegate) == SwiptermSessionDelegate.class) {
        return delegate;
    }
    SwiptermSessionDelegate *wrapper = [SwiptermSessionDelegate new];
    wrapper.delegate = delegate;
    return wrapper;
}

static void task_results_init(void) {
    Class task = NSURLSessionTask.class;
    Class metrics = NSURLSessionTaskTransactionMetrics.class;
    for (NSString *name in @[ @"originalRequest", @"currentRequest", @"request" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(selector == @selector(request) ? metrics : task, selector, false, ^id(IMP original) {
            return ^NSURLRequest *(id self) {
                return file_request(((NSURLRequest * (*)(id, SEL)) original)(self, selector), false);
            };
        });
    }
    hook_cluster(@[ task, metrics, NSCachedURLResponse.class ], @selector(response), false, ^id(IMP original) {
        return ^NSURLResponse *(id self) {
            return guest_response(((NSURLResponse * (*)(id, SEL)) original)(self, @selector(response)));
        };
    });
    hook(task, @selector(error), false, ^id(IMP original) {
        return ^NSError *(id self) {
            return guest_file_error(((NSError * (*)(id, SEL)) original)(self, @selector(error)));
        };
    });
    SEL path = sel_registerName("_pathToDownloadTaskFile");
    hook(task, path, false,
         ^id(IMP original) { return ^id(id self) { return guest_result(((id (*)(id, SEL))original)(self, path)); }; });
    SEL set_path = sel_registerName("set_pathToDownloadTaskFile:");
    hook(task, set_path, false, ^id(IMP original) {
        return ^(id self, id value) { ((void (*)(id, SEL, id))original)(self, set_path, task_input(value)); };
    });
    hook_cluster(@[ NSURLSession.class, task ], @selector(delegate), false, ^id(IMP original) {
        return ^id(id self) {
            id delegate = ((id (*)(id, SEL))original)(self, @selector(delegate));
            if (object_getClass(delegate) == SwiptermSessionDelegate.class) {
                return [(SwiptermSessionDelegate *)delegate delegate];
            }
            return delegate;
        };
    });
    hook(task, @selector(setDelegate:), false, ^id(IMP original) {
        return ^(id self, id delegate) {
            ((void (*)(id, SEL, id))original)(self, @selector(setDelegate:), session_delegate(delegate));
        };
    });
}

// MARK: - Sessions

@interface NSURLSessionConfiguration (SwiptermDownloads)
@property(nonatomic, copy) NSURL *_directoryForDownloadedFiles;
@end

static NSURLSessionConfiguration *download_configuration(NSURLSessionConfiguration *configuration, id delegate) {
    if (![configuration respondsToSelector:@selector(_directoryForDownloadedFiles)] ||
        ![configuration respondsToSelector:@selector(set_directoryForDownloadedFiles:)]) {
        return configuration;
    }
    NSURL *directory = configuration._directoryForDownloadedFiles;
    if (directory == nil) {
        SEL needs_directory = @selector(_URLSession:downloadTaskNeedsDownloadDirectory:);
        if (configuration.identifier != nil || [delegate respondsToSelector:needs_directory]) {
            return configuration;
        }
        directory = [NSURL fileURLWithPath:guest_temporary_directory() isDirectory:YES];
    }
    // CFNetwork creates the file in the host namespace before handing its URL to the guest.
    NSURLSessionConfiguration *copy = configuration.copy;
    copy._directoryForDownloadedFiles = resource_url(directory, true);
    return copy;
}

static void sessions_init(void) {
    static const char shared_session;
    hook(NSURLSessionConfiguration.class, @selector(_directoryForDownloadedFiles), false, ^id(IMP original) {
        return ^NSURL *(id self) {
            return guest_url(((NSURL * (*)(id, SEL)) original)(self, @selector(_directoryForDownloadedFiles)));
        };
    });
    hook(NSURLSession.class, @selector(sessionWithConfiguration:), true, ^id(IMP original) {
        return ^NSURLSession *(id self, NSURLSessionConfiguration *configuration) {
            return ((NSURLSession * (*)(id, SEL, NSURLSessionConfiguration *)) original)(
                self, @selector(sessionWithConfiguration:), download_configuration(configuration, nil));
        };
    });
    hook(NSURLSession.class, @selector(sessionWithConfiguration:delegate:delegateQueue:), true, ^id(IMP original) {
        typedef NSURLSession *(*method)(id, SEL, NSURLSessionConfiguration *, id, NSOperationQueue *);
        return ^NSURLSession *(id self, NSURLSessionConfiguration *configuration, id delegate,
                               NSOperationQueue *queue) {
            return ((method)original)(self, @selector(sessionWithConfiguration:delegate:delegateQueue:),
                                      download_configuration(configuration, delegate), session_delegate(delegate),
                                      queue);
        };
    });
    hook(NSURLSession.class, @selector(sharedSession), true, ^id(IMP original) {
        return ^NSURLSession *(id self) {
            static dispatch_once_t once;
            static NSURLSession *session;
            dispatch_once(&once, ^{
                session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration];
                objc_setAssociatedObject(session, &shared_session, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            });
            return session;
        };
    });
    for (NSString *name in @[ @"invalidateAndCancel", @"finishTasksAndInvalidate" ]) {
        SEL selector = NSSelectorFromString(name);
        hook(NSURLSession.class, selector, false, ^id(IMP original) {
            return ^(id self) {
                if (objc_getAssociatedObject(self, &shared_session) == nil) {
                    ((void (*)(id, SEL))original)(self, selector);
                }
            };
        });
    }
}

// MARK: - Tasks

typedef void (^task_completion)(id, NSURLResponse *, NSError *);

static task_completion file_completion(task_completion completion) {
    if (completion == nil) {
        return nil;
    }
    return ^(id result, NSURLResponse *response, NSError *error) {
        id guest = [result isKindOfClass:NSURL.class] ? guest_url(result) : result;
        completion(guest, guest_response(response), guest_file_error(error));
    };
}

static id failed_task(NSURLSession *session, id input, task_completion completion) {
    int failure = errno;
    if (completion != nil) {
        NSURL *url = [input isKindOfClass:NSURLRequest.class] ? [input URL] : input;
        NSError *cause = [NSError errorWithDomain:NSPOSIXErrorDomain code:failure userInfo:nil];
        NSInteger code = NSURLErrorCannotOpenFile;
        if (failure == ENOENT || failure == ENOTDIR) {
            code = NSURLErrorFileDoesNotExist;
        } else if (failure == EACCES || failure == EPERM) {
            code = NSURLErrorNoPermissionsToReadFile;
        }
        NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                             code:code
                                         userInfo:@{NSURLErrorFailingURLErrorKey : url, NSUnderlyingErrorKey : cause}];
        [session.delegateQueue addOperationWithBlock:^{ completion(nil, nil, error); }];
    }
    return nil;
}

static void tasks_init(void) {
    Class session = NSURLSession.class;
    for (NSString *name in @[
             @"dataTaskWithURL:", @"dataTaskWithRequest:", @"downloadTaskWithURL:", @"downloadTaskWithRequest:",
             @"downloadTaskWithResumeData:", @"uploadTaskWithResumeData:", @"uploadTaskWithStreamedRequest:"
         ]) {
        SEL selector = NSSelectorFromString(name);
        hook(session, selector, false, ^id(IMP original) {
            return ^id(id self, id input) {
                id mapped = task_input(input);
                return mapped == nil ? nil : ((id (*)(id, SEL, id))original)(self, selector, mapped);
            };
        });
        bool transfers_file = [name hasPrefix:@"downloadTask"] || [name hasSuffix:@"WithResumeData:"];
        SEL handler = NSSelectorFromString([name stringByAppendingString:@"completionHandler:"]);
        hook(session, handler, false, ^id(IMP original) {
            return ^id(id self, id input, task_completion completion) {
                id mapped = task_input(input);
                if (mapped == nil) {
                    return failed_task(self, input, completion);
                }
                if (transfers_file || mapped != input) {
                    completion = file_completion(completion);
                }
                return ((id (*)(id, SEL, id, task_completion))original)(self, handler, mapped, completion);
            };
        });
    }
    for (NSString *name in @[
             @"uploadTaskWithRequest:fromFile:", @"uploadTaskWithRequest:fromData:",
             @"_downloadTaskWithRequest:downloadFilePath:"
         ]) {
        SEL selector = NSSelectorFromString(name);
        hook(session, selector, false, ^id(IMP original) {
            return ^id(id self, NSURLRequest *request, id body) {
                NSURLRequest *mapped = file_request(request, true);
                id source = task_input(body);
                if (mapped == nil || (body != nil && source == nil)) {
                    return nil;
                }
                return ((id (*)(id, SEL, id, id))original)(self, selector, mapped, source);
            };
        });
        SEL handler = NSSelectorFromString([name stringByAppendingString:@"completionHandler:"]);
        hook(session, handler, false, ^id(IMP original) {
            return ^id(id self, NSURLRequest *request, id body, task_completion completion) {
                NSURLRequest *mapped = file_request(request, true);
                if (mapped == nil) {
                    return failed_task(self, request, completion);
                }
                id source = task_input(body);
                if (body != nil && source == nil) {
                    return failed_task(self, body, completion);
                }
                if (mapped != request || source != body) {
                    completion = file_completion(completion);
                }
                return ((id (*)(id, SEL, id, id, task_completion))original)(self, handler, mapped, source, completion);
            };
        });
    }
}

void url_loading_init(void) {
    stream_results_init();
    url_cache_init();
    sessions_init();
    tasks_init();
    task_results_init();
}
