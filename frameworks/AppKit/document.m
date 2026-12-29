#import "appkit.h"
#import <CoreServices/CoreServices.h>

SWIPTERM_EXPORT
@interface NSDocument : NSObject
@property(nonatomic, copy) NSString *fileType;
@property(nonatomic, copy) NSURL *fileURL;
@property(nonatomic, copy) NSDate *fileModificationDate;
@property(nonatomic, strong) NSUndoManager *undoManager;
@property(nonatomic) BOOL hasUndoManager;
@property(nonatomic, strong) NSUserActivity *userActivity;
@end

SWIPTERM_EXPORT
@interface NSDocumentController : NSObject
+ (instancetype)sharedDocumentController;
- (void)removeDocument:(NSDocument *)document;
- (NSArray<NSString *> *)fileExtensionsFromType:(NSString *)type;
@end

@implementation NSDocumentController {
    NSMutableArray<NSDocument *> *_documents;
}

+ (instancetype)sharedDocumentController {
    static dispatch_once_t once;
    static NSDocumentController *controller;
    dispatch_once(&once, ^{ controller = [self new]; });
    return controller;
}

- (instancetype)init {
    if ((self = [super init])) {
        _documents = [NSMutableArray new];
    }
    return self;
}

- (NSArray *)documents {
    return _documents.copy;
}

- (void)addDocument:(NSDocument *)document {
    if (![_documents containsObject:document]) {
        [_documents addObject:document];
    }
}

- (void)removeDocument:(NSDocument *)document {
    [_documents removeObjectIdenticalTo:document];
}

- (NSArray<NSString *> *)fileExtensionsFromType:(NSString *)type {
    for (NSDictionary *entry in NSBundle.mainBundle.infoDictionary[@"CFBundleDocumentTypes"]) {
        if ([entry[@"CFBundleTypeName"] isEqual:type] || [entry[@"LSItemContentTypes"] containsObject:type]) {
            return entry[@"CFBundleTypeExtensions"];
        }
    }
    return nil;
}

@end

@implementation NSDocument {
    NSInteger _changes;
    NSRecursiveLock *_fileAccess;
    NSTimer *_autosaveTimer;
}

- (instancetype)init {
    if ((self = [super init])) {
        _hasUndoManager = YES;
        _fileAccess = [NSRecursiveLock new];
    }
    return self;
}

- (instancetype)initWithType:(NSString *)type error:(NSError **)error {
    if ((self = [self init])) {
        self.fileType = type;
    }
    return self;
}

// Subclasses see the destination and its modification date while reading from a different source URL.
- (instancetype)initWithDocumentURL:(NSURL *)url source:(NSURL *)source type:(NSString *)type error:(NSError **)error {
    if (!(self = [self init])) {
        return nil;
    }
    self.fileURL = url;
    self.fileType = type;
    if (url) {
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
        self.fileModificationDate = attributes.fileModificationDate;
    }
    return [self readFromURL:source ofType:type error:error] ? self : nil;
}

- (instancetype)initForURL:(NSURL *)url
         withContentsOfURL:(NSURL *)source
                    ofType:(NSString *)type
                     error:(NSError **)error {
    return [self initWithDocumentURL:url source:source type:type error:error];
}

- (instancetype)initWithContentsOfURL:(NSURL *)url ofType:(NSString *)type error:(NSError **)error {
    return [self initWithDocumentURL:url source:url type:type error:error];
}

- (BOOL)readFromURL:(NSURL *)url ofType:(NSString *)type error:(NSError **)error {
    NSFileWrapper *wrapper = [[NSFileWrapper alloc] initWithURL:url options:0 error:error];
    return wrapper && [self readFromFileWrapper:wrapper ofType:type error:error];
}

- (BOOL)readFromFileWrapper:(NSFileWrapper *)wrapper ofType:(NSString *)type error:(NSError **)error {
    if (!wrapper.isRegularFile) {
        if (error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnsupportedSchemeError userInfo:nil];
        }
        return NO;
    }
    return [self readFromData:wrapper.regularFileContents ofType:type error:error];
}

- (BOOL)readFromData:(NSData *)data ofType:(NSString *)type error:(NSError **)error {
    if (error) {
        *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
    }
    return NO;
}

- (NSData *)dataOfType:(NSString *)type error:(NSError **)error {
    if (error) {
        *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
    }
    return nil;
}

- (NSFileWrapper *)fileWrapperOfType:(NSString *)type error:(NSError **)error {
    NSData *data = [self dataOfType:type error:error];
    return data ? [[NSFileWrapper alloc] initRegularFileWithContents:data] : nil;
}

- (BOOL)writeToURL:(NSURL *)url ofType:(NSString *)type error:(NSError **)error {
    NSFileWrapper *wrapper = [self fileWrapperOfType:type error:error];
    return wrapper && [wrapper writeToURL:url options:0 originalContentsURL:nil error:error];
}

- (BOOL)writeToURL:(NSURL *)url
                 ofType:(NSString *)type
       forSaveOperation:(NSUInteger)operation
    originalContentsURL:(NSURL *)original
                  error:(NSError **)error {
    return [self writeToURL:url ofType:type error:error];
}

- (NSString *)fileNameExtensionForType:(NSString *)type saveOperation:(NSUInteger)operation {
    if (!type.length) {
        return nil;
    }
    CFStringRef identifier = (__bridge CFStringRef)type;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (UTTypeIsDeclared(identifier) || UTTypeIsDynamic(identifier)) {
        return CFBridgingRelease(UTTypeCopyPreferredTagWithClass(identifier, kUTTagClassFilenameExtension));
    }
#pragma clang diagnostic pop
    // The application's shared controller can supply extensions for its own non-UTI document types.
    return [[NSDocumentController.sharedDocumentController fileExtensionsFromType:type] firstObject];
}

- (NSUndoManager *)undoManager {
    if (_hasUndoManager && !_undoManager) {
        _undoManager = [NSUndoManager new];
    }
    return _undoManager;
}

- (void)_releaseUndoManager {
    self.undoManager = nil;
}

- (void)setHasUndoManager:(BOOL)flag {
    _hasUndoManager = flag;
    if (!flag) {
        [self _releaseUndoManager];
    }
}

- (BOOL)isDocumentEdited {
    return _changes != 0;
}

- (BOOL)hasUnautosavedChanges {
    return _changes != 0;
}

- (BOOL)hasRecentChanges {
    return _changes != 0;
}

- (BOOL)_isBeingEdited {
    return _undoManager.isUndoing || _undoManager.isRedoing;
}

- (void)_updateStateFromEdited:(BOOL)edited
                    showsPanel:(BOOL)panel
                 recentChanges:(BOOL)recent
            unautosavedChanges:(BOOL)unsaved
                   afterSaving:(BOOL)saved {
    if (!edited && self.isDocumentEdited) {
        [self scheduleAutosaving];
    }
}

- (void)updateChangeCount:(NSUInteger)change {
    BOOL edited = self.isDocumentEdited;
    switch (change) {
    case 0:
    case 5:
        ++_changes;
        break;
    case 1:
        --_changes;
        break;
    case 2:
    case 4:
        _changes = 0;
        break;
    }
    [self _updateStateFromEdited:edited showsPanel:NO recentChanges:edited unautosavedChanges:edited afterSaving:NO];
}

+ (BOOL)autosavesInPlace {
    return NO;
}

- (void)_scheduleAutosavingAfterDelay:(NSTimeInterval)delay reset:(BOOL)reset {
    if (reset) {
        [_autosaveTimer invalidate];
        _autosaveTimer = nil;
    }
    if (![self.class autosavesInPlace] || !_fileURL || !_changes || _autosaveTimer.valid) {
        return;
    }
    __weak NSDocument *document = self;
    _autosaveTimer =
        [NSTimer scheduledTimerWithTimeInterval:delay
                                        repeats:NO
                                          block:^(NSTimer *timer) {
                                              NSDocument *doc = document;
                                              if (doc.hasUnautosavedChanges && [doc writeToURL:doc.fileURL
                                                                                                ofType:doc.fileType
                                                                                      forSaveOperation:4
                                                                                   originalContentsURL:doc.fileURL
                                                                                                 error:nil]) {
                                                  [doc updateChangeCount:2];
                                              }
                                          }];
}

- (void)scheduleAutosaving {
    [self _scheduleAutosavingAfterDelay:30 reset:NO];
}

- (void)performSynchronousFileAccessUsingBlock:(void (^)(void))block {
    [_fileAccess lock];
    @try {
        block();
    } @finally {
        [_fileAccess unlock];
    }
}

- (void)continueFileAccessUsingBlock:(void (^)(void))block {
    block();
}

- (void)close {
    [_autosaveTimer invalidate];
    [[NSDocumentController sharedDocumentController] removeDocument:self];
}

@end
