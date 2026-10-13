// Download state, the iOS 26 sync controls, NSFileVersion, file coordination options and container
// identifiers. Included by tests.m (uses its helpers).

#pragma mark - Helpers

static NSString *DownloadingStatusOf(NSURL *url) {
    id value = nil;
    [url getResourceValue:&value forKey:NSURLUbiquitousItemDownloadingStatusKey error:NULL];
    return value;
}

static id ResourceValueOf(NSURL *url, NSString *key) {
    id value = nil;
    [url getResourceValue:&value forKey:key error:NULL];
    return value;
}

/// Plist the sync module keeps next to the containers.
static NSDictionary *SyncStateOnDisk(NSURL *container) {
    NSURL *root = container.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    return [NSDictionary dictionaryWithContentsOfURL:[root URLByAppendingPathComponent:@"UbiquityState/state.plist"]];
}

static NSString *RelativeToUbiquityRoot(NSURL *container, NSString *inside) {
    return [container.lastPathComponent stringByAppendingPathComponent:inside];
}

/// Presenter that has no eviction callback at all.
@interface NoEvictionPresenter : NSObject <NSFilePresenter>
@property (nonatomic, strong) NSURL *url;
+ (instancetype)presenterFor:(NSURL *)url;
@end
@implementation NoEvictionPresenter
+ (instancetype)presenterFor:(NSURL *)url { NoEvictionPresenter *presenter = [self new]; presenter.url = url; return presenter; }
- (NSURL *)presentedItemURL { return self.url; }
- (NSOperationQueue *)presentedItemOperationQueue { return NSOperationQueue.mainQueue; }
@end

/// Presenter that records ubiquity attribute notifications for one item.
@interface AttributePresenter : NSObject <NSFilePresenter>
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, strong) NSMutableArray<NSSet *> *changes;
@property (nonatomic, strong) NSCondition *condition;
@end
@implementation AttributePresenter
- (instancetype)initWithURL:(NSURL *)url {
    if ((self = [super init])) { _url = url; _changes = [NSMutableArray array]; _condition = [NSCondition new]; }
    return self;
}
- (NSURL *)presentedItemURL { return self.url; }
- (NSOperationQueue *)presentedItemOperationQueue { return NSOperationQueue.mainQueue; }
/// Eviction fails for presenters that do not implement this (iOS 17.4+); this one lets it happen.
- (void)accommodatePresentedItemEvictionWithCompletionHandler:(void (^)(NSError *))completionHandler {
    completionHandler(nil);
}
- (void)presentedItemDidChangeUbiquityAttributes:(NSSet<NSURLResourceKey> *)attributes {
    [self.condition lock];
    [self.changes addObject:attributes];
    [self.condition broadcast];
    [self.condition unlock];
}
- (BOOL)waitForAttribute:(NSString *)key timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [self.condition lock];
    BOOL found = NO;
    while (!(found = [[self.changes valueForKeyPath:@"@unionOfSets.self"] containsObject:key])) {
        if (![self.condition waitUntilDate:deadline]) break;
    }
    [self.condition unlock];
    if (!found) NoteWaitFailed(timeout);
    return found;
}
@end

#pragma mark - Eviction and downloading

static void TestEvictionAndDownload(void) {
    MCI_SECTION("download state: evictUbiquitousItemAtURL: / startDownloadingUbiquitousItemAtURL:");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    NSURL *file = [docs URLByAppendingPathComponent:@"evict.txt"];
    Write(file, @"payload");
    Write([docs URLByAppendingPathComponent:@"folder/one.txt"], @"1");
    Write([docs URLByAppendingPathComponent:@"folder/two.txt"], @"2");

    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent], "a new item is current");
    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K == 'evict.txt'", NSMetadataItemFSNameKey]);
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events) && [[query.results.firstObject valueForAttribute:NSMetadataUbiquitousItemDownloadingStatusKey] isEqual:NSMetadataUbiquitousItemDownloadingStatusCurrent], "the query reports it as current");
    AttributePresenter *presenter = [[AttributePresenter alloc] initWithURL:file];
    [NSFileCoordinator addFilePresenter:presenter];

    NSError *error = nil;
    [events reset];
    MCI_CHECK([FM() evictUbiquitousItemAtURL:file error:&error] && !error, "evictUbiquitousItemAtURL: succeeds (%s)", error.description.UTF8String);
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded], "the item is now not downloaded (%s)", [DownloadingStatusOf(file) UTF8String]);
    MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsDownloadingKey) isEqual:@NO] && [ResourceValueOf(file, NSURLUbiquitousItemDownloadRequestedKey) isEqual:@NO], "...and not downloading");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsDownloadedKey) isEqual:@NO] && [ResourceValueOf(file, NSURLUbiquitousItemPercentDownloadedKey) doubleValue] == 0, "the deprecated IsDownloaded / PercentDownloaded agree");
#pragma clang diagnostic pop
    MCI_CHECK([FM() isUbiquitousItemAtURL:file] && [Read(file) isEqualToString:@"payload"], "it is still an iCloud item and its data stays readable");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait] &&
              [[query.results.firstObject valueForAttribute:NSMetadataUbiquitousItemDownloadingStatusKey] isEqual:NSMetadataUbiquitousItemDownloadingStatusNotDownloaded], "a running query reports the eviction as an update");
    MCI_CHECK([presenter waitForAttribute:NSURLUbiquitousItemDownloadingStatusKey timeout:kWait], "a presenter of the item is told that its downloading status changed");
    NSString *relative = RelativeToUbiquityRoot(container, @"Documents/evict.txt");
    MCI_CHECK(SyncStateOnDisk(container)[@"Evicted"][relative] != nil, "the eviction is recorded on disk, so it survives a relaunch");

    // Downloading goes through a visible "downloading" phase.
    [events reset];
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    MCI_CHECK([FM() startDownloadingUbiquitousItemAtURL:file error:&error] && !error, "startDownloadingUbiquitousItemAtURL: succeeds");
    MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsDownloadingKey) isEqual:@YES] && [ResourceValueOf(file, NSURLUbiquitousItemDownloadRequestedKey) isEqual:@YES] &&
              [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded], "right after the call: downloading, download requested, not yet current");
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]; }), "the status becomes current");
    double took = CFAbsoluteTimeGetCurrent() - started;
    MCI_CHECK(took > 0.3, "...after a download phase, not instantly (%.2fs)", took);
    MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsDownloadingKey) isEqual:@NO] && [ResourceValueOf(file, NSURLUbiquitousItemDownloadRequestedKey) isEqual:@NO], "...and downloading / requested are off again");
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [[query.results.firstObject valueForAttribute:NSMetadataUbiquitousItemDownloadingStatusKey] isEqual:NSMetadataUbiquitousItemDownloadingStatusCurrent]; }), "the query follows the download to current");
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return SyncStateOnDisk(container)[@"Evicted"][relative] == nil; }), "...and the state on disk is cleaned up");

    MCI_CHECK([FM() startDownloadingUbiquitousItemAtURL:file error:&error] && [ResourceValueOf(file, NSURLUbiquitousItemDownloadRequestedKey) isEqual:@NO], "downloading something that is local does nothing");

    // Writing the content materialises an evicted item.
    [FM() evictUbiquitousItemAtURL:file error:nil];
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded], "evicted again");
    Write(file, @"rewritten by the app");
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent], "writing to an evicted item makes it current");

    // Folders: every file below them.
    NSURL *one = [docs URLByAppendingPathComponent:@"folder/one.txt"], *two = [docs URLByAppendingPathComponent:@"folder/two.txt"];
    MCI_CHECK([FM() evictUbiquitousItemAtURL:[docs URLByAppendingPathComponent:@"folder" isDirectory:YES] error:&error], "evicting a folder works");
    MCI_CHECK([DownloadingStatusOf(one) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded] && [DownloadingStatusOf(two) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded] &&
              [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent], "...evicts the files in it and nothing else");
    MCI_CHECK([FM() startDownloadingUbiquitousItemAtURL:[docs URLByAppendingPathComponent:@"folder" isDirectory:YES] error:&error], "downloading a folder works");
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [DownloadingStatusOf(one) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent] && [DownloadingStatusOf(two) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]; }), "...brings all of them back");

    // The whole container.
    [FM() evictUbiquitousItemAtURL:container error:nil];
    MCI_CHECK([DownloadingStatusOf(one) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded] && [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded], "evicting the container evicts everything in it");
    [FM() startDownloadingUbiquitousItemAtURL:container error:nil];
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [DownloadingStatusOf(one) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent] && [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]; }), "...and downloading it brings everything back");

    // Errors.
    NSURL *missing = [docs URLByAppendingPathComponent:@"missing.txt"];
    MCI_CHECK(![FM() evictUbiquitousItemAtURL:missing error:&error] && error.code == NSFileNoSuchFileError, "evicting a missing item fails with NSFileNoSuchFileError");
    MCI_CHECK(![FM() startDownloadingUbiquitousItemAtURL:missing error:&error] && error.code == NSFileNoSuchFileError, "downloading a missing item fails with NSFileNoSuchFileError");

    // Moving an evicted item out of iCloud forgets its state.
    [FM() evictUbiquitousItemAtURL:file error:nil];
    NSURL *outside = OutsideURL(@"moved-out.txt");
    MCI_CHECK([FM() setUbiquitous:NO itemAtURL:file destinationURL:outside error:&error], "moving an evicted item out of iCloud works");
    Write(file, @"a new file with the old name");
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent] && SyncStateOnDisk(container)[@"Evicted"][relative] == nil, "...and does not leave the state behind");
    [FM() removeItemAtURL:outside error:nil];
    [NSFileCoordinator removeFilePresenter:presenter];
    StopQuery(query);
    [events invalidate];
}

#pragma mark - Presenters and eviction

/// A presenter that decides about evictions: it records the call, then answers with `answer` (nil: go ahead).
@interface EvictionPresenter : NSObject <NSFilePresenter>
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, strong, nullable) NSError *answer;
@property (nonatomic) NSUInteger calls;
@property (nonatomic, copy) NSString *callbackQueueName;
@property (nonatomic) BOOL onMainQueue;
@end
@implementation EvictionPresenter
- (NSURL *)presentedItemURL { return self.url; }
- (NSOperationQueue *)presentedItemOperationQueue {
    if (self.onMainQueue) return NSOperationQueue.mainQueue;
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = [NSOperationQueue new]; queue.name = @"mci.test.eviction"; });
    return queue;
}
- (void)accommodatePresentedItemEvictionWithCompletionHandler:(void (^)(NSError *))completionHandler {
    self.calls++;
    self.callbackQueueName = NSThread.isMainThread ? @"main" : NSOperationQueue.currentQueue.name;
    completionHandler(self.answer);
}
@end

static void TestEvictionAndPresenters(void) {
    MCI_SECTION("eviction asks the presenters of the item (iOS 17.4)");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    NSURL *file = [docs URLByAppendingPathComponent:@"presented.txt"], *folder = [docs URLByAppendingPathComponent:@"presentedfolder" isDirectory:YES];
    Write(file, @"x");
    Write([folder URLByAppendingPathComponent:@"inner.txt"], @"inner");
    NSError *error = nil;

    // A presenter without the method makes the eviction fail, like on a device with iOS 17.4 or later.
    EvictionPresenter *refusing = [EvictionPresenter new];
    refusing.url = file;
    refusing.answer = [NSError errorWithDomain:@"app" code:42 userInfo:@{NSLocalizedDescriptionKey: @"document is being saved"}];
    [NSFileCoordinator addFilePresenter:refusing];
    BOOL evicted = [FM() evictUbiquitousItemAtURL:file error:&error];
    MCI_CHECK(!evicted && refusing.calls == 1, "a presenter is asked once before the eviction (%lu)", (unsigned long)refusing.calls);
    MCI_CHECK([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileWriteUnknownError && [error.userInfo[NSUnderlyingErrorKey] code] == 42, "...and its error stops the eviction: NSFileWriteUnknownError with the presenter's error underneath (%s)", error.description.UTF8String);
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent], "...so the item stays current");
    MCI_CHECK([refusing.callbackQueueName isEqualToString:@"mci.test.eviction"], "the callback runs on the presenter's operation queue (%s)", refusing.callbackQueueName.UTF8String);

    refusing.answer = nil;
    MCI_CHECK([FM() evictUbiquitousItemAtURL:file error:&error] && refusing.calls == 2, "a presenter that agrees lets the eviction happen");
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded], "...and the item is evicted");
    [FM() startDownloadingUbiquitousItemAtURL:file error:nil];
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]; }), "...and can be downloaded again");
    [NSFileCoordinator removeFilePresenter:refusing];

    // Presenters on the main queue while the caller is on the main thread do not deadlock.
    EvictionPresenter *mainQueue = [EvictionPresenter new];
    mainQueue.url = file;
    mainQueue.onMainQueue = YES;
    [NSFileCoordinator addFilePresenter:mainQueue];
    __block BOOL evictedOnMain = NO;
    OnMain(^{ evictedOnMain = [FM() evictUbiquitousItemAtURL:file error:nil]; });
    MCI_CHECK(evictedOnMain && mainQueue.calls == 1 && [mainQueue.callbackQueueName isEqualToString:@"main"], "a main-queue presenter is served when eviction is requested on the main thread");
    [NSFileCoordinator removeFilePresenter:mainQueue];
    [FM() startDownloadingUbiquitousItemAtURL:file error:nil];
    WaitUntil(kWait, ^BOOL{ return [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]; });

    // No method at all: eviction fails.
    [NSFileCoordinator addFilePresenter:(id<NSFilePresenter>)[NoEvictionPresenter presenterFor:file]];
    MCI_CHECK(![FM() evictUbiquitousItemAtURL:file error:&error] && error.code == NSFileWriteUnknownError && [[error.userInfo[NSUnderlyingErrorKey] domain] isEqualToString:NSPOSIXErrorDomain],
              "a presenter that lacks the method makes the eviction fail (%s)", error.description.UTF8String);
    MCI_CHECK([DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent], "...and nothing is evicted");
    for (id<NSFilePresenter> presenter in NSFileCoordinator.filePresenters) if ([presenter isKindOfClass:NoEvictionPresenter.class]) [NSFileCoordinator removeFilePresenter:presenter];
    MCI_CHECK([FM() evictUbiquitousItemAtURL:file error:&error], "without the presenter it works again");
    [FM() startDownloadingUbiquitousItemAtURL:file error:nil];
    WaitUntil(kWait, ^BOOL{ return [DownloadingStatusOf(file) isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]; });

    // Folders: presenters of the files inside are asked; presenters of the folder's parent are not.
    EvictionPresenter *inside = [EvictionPresenter new];
    inside.url = [folder URLByAppendingPathComponent:@"inner.txt"];
    EvictionPresenter *parent = [EvictionPresenter new];
    parent.url = docs;
    [NSFileCoordinator addFilePresenter:inside];
    [NSFileCoordinator addFilePresenter:parent];
    MCI_CHECK([FM() evictUbiquitousItemAtURL:folder error:&error] && inside.calls == 1 && parent.calls == 0, "evicting a folder asks the presenters of what is inside it, not those of the folder above (%lu / %lu)", (unsigned long)inside.calls, (unsigned long)parent.calls);
    MCI_CHECK([FM() evictUbiquitousItemAtURL:file error:&error] && parent.calls == 0, "...and a presenter of the parent folder is never asked");
    [NSFileCoordinator removeFilePresenter:inside];
    [NSFileCoordinator removeFilePresenter:parent];
}

#pragma mark - iOS 26 sync controls

/// Runs a callback-style call to completion and returns the error it reported.
static NSError *AwaitError(void (^call)(void (^done)(NSError *))) {
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSError *result = nil;
    __block BOOL completed = NO;
    call(^(NSError *error) { result = error; completed = YES; dispatch_semaphore_signal(semaphore); });
    if (!MCIWait(semaphore, kWait)) NoteWaitFailed(kWait);
    return completed ? result : [NSError errorWithDomain:@"test" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"completion handler was never called"}];
}

static void TestSyncControls(void) {
    MCI_SECTION("iOS 26 sync controls: pause / resume / upload / fetch");
    if (@available(iOS 26.0, *)) {
        ResetContainers();
        NSURL *container = RequireContainer();
        if (!container) return;
        NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        NSURL *file = [docs URLByAppendingPathComponent:@"sync.txt"];
        NSURL *folder = [docs URLByAppendingPathComponent:@"plainfolder" isDirectory:YES];
        NSURL *package = [docs URLByAppendingPathComponent:@"Doc.rtfd" isDirectory:YES];
        Write(file, @"v1");
        Write([folder URLByAppendingPathComponent:@"x.txt"], @"x");
        Write([package URLByAppendingPathComponent:@"inner.rtf"], @"inside");
        NSFileManager *fm = FM();
        NSString *pausedKey = NSURLUbiquitousItemIsSyncPausedKey, *controlsKey = NSURLUbiquitousItemSupportedSyncControlsKey;
        MCI_CHECK([pausedKey isEqualToString:@"NSURLUbiquitousItemIsSyncPausedKey"] && [controlsKey isEqualToString:@"NSURLUbiquitousItemSupportedSyncControlsKey"], "the iOS 26 resource keys have the names the hooks use");

        NSNumber *controls = ResourceValueOf(file, controlsKey);
        MCI_CHECK(controls.unsignedIntegerValue == (NSFileManagerSupportedSyncControlsPauseSync | NSFileManagerSupportedSyncControlsFailUploadOnConflict), "a file supports pausing and fail-on-conflict (%s)", controls.description.UTF8String);
        MCI_CHECK([ResourceValueOf(package, controlsKey) unsignedIntegerValue] == 3 && [ResourceValueOf(folder, controlsKey) unsignedIntegerValue] == 0, "a package does too, a plain folder supports nothing");
        MCI_CHECK([ResourceValueOf(file, pausedKey) isEqual:@NO], "nothing is paused to begin with");
        AttributePresenter *presenter = [[AttributePresenter alloc] initWithURL:file];
        [NSFileCoordinator addFilePresenter:presenter];

        NSError *error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:file completionHandler:done]; });
        MCI_CHECK(error == nil, "pause succeeds (%s)", error.description.UTF8String);
        MCI_CHECK([ResourceValueOf(file, pausedKey) isEqual:@YES], "NSURLUbiquitousItemIsSyncPausedKey is YES");
        MCI_CHECK([presenter waitForAttribute:pausedKey timeout:kWait], "presenters are told about the changed attribute");
        MCI_CHECK([ResourceValueOf(file, pausedKey) isEqual:@YES] && [ResourceValueOf(docs, pausedKey) isEqual:@NO], "...only for that item");
        NSString *relative = RelativeToUbiquityRoot(container, @"Documents/sync.txt");
        MCI_CHECK(SyncStateOnDisk(container)[@"Paused"][relative] != nil, "the paused state is recorded on disk (it must outlive the app)");
        error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:file completionHandler:done]; });
        MCI_CHECK(error == nil, "pausing a paused item reports success");
        MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsUploadedKey) isEqual:@YES] && [ResourceValueOf(file, NSURLUbiquitousItemIsUploadingKey) isEqual:@NO], "everything is uploaded when sync is paused");
        Write(file, @"v2, written while paused");
        MCI_CHECK([ResourceValueOf(file, pausedKey) isEqual:@YES] && [Read(file) hasPrefix:@"v2"], "writes do not end the pause");
        MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsUploadedKey) isEqual:@NO] && [ResourceValueOf(file, NSURLUbiquitousItemIsUploadingKey) isEqual:@NO], "...but nothing is uploaded while paused: IsUploaded is NO, IsUploading NO");
        NSArray *pausedResults = Gather(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K == 'sync.txt'", NSMetadataItemFSNameKey]);
        MCI_CHECK([[pausedResults.firstObject valueForAttribute:NSMetadataUbiquitousItemIsUploadedKey] isEqual:@NO], "NSMetadataQuery reports the change as not uploaded");
        MCI_CHECK([ResourceValueOf(docs, NSURLUbiquitousItemIsUploadedKey) isEqual:@YES], "...only for the paused item");

        error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:folder completionHandler:done]; });
        MCI_CHECK([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFeatureUnsupportedError, "pausing a plain directory fails with NSFeatureUnsupportedError (%s)", error.description.UTF8String);
        error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:package completionHandler:done]; });
        MCI_CHECK(error == nil && [ResourceValueOf(package, pausedKey) isEqual:@YES], "pausing a package works");
        error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:[docs URLByAppendingPathComponent:@"missing.txt"] completionHandler:done]; });
        MCI_CHECK(error.code == NSFileNoSuchFileError, "pausing a missing item fails with NSFileNoSuchFileError (%s)", error.description.UTF8String);
        NSURL *outside = OutsideURL(@"not-in-icloud.txt");
        Write(outside, @"x");
        error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:outside completionHandler:done]; });
        MCI_CHECK(error.code == NSFeatureUnsupportedError, "an item outside iCloud is the system's business: NSFeatureUnsupportedError");

        // upload and fetch
        __block NSFileVersion *version = nil;
        error = AwaitError(^(void (^done)(NSError *)) {
            [fm uploadLocalVersionOfUbiquitousItemAtURL:file withConflictResolutionPolicy:NSFileManagerUploadConflictPolicyDefault completionHandler:^(NSFileVersion *uploaded, NSError *e) { version = uploaded; done(e); }];
        });
        MCI_CHECK(error == nil && [version.URL.path isEqualToString:file.path], "uploading a paused item succeeds and returns its version (%s)", error.description.UTF8String);
        MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsUploadedKey) isEqual:@YES] && [ResourceValueOf(file, pausedKey) isEqual:@YES], "...the change counts as uploaded now and sync stays paused");
        version = nil;
        error = AwaitError(^(void (^done)(NSError *)) {
            [fm uploadLocalVersionOfUbiquitousItemAtURL:file withConflictResolutionPolicy:NSFileManagerUploadConflictPolicyFailOnConflict completionHandler:^(NSFileVersion *uploaded, NSError *e) { version = uploaded; done(e); }];
        });
        MCI_CHECK(error == nil && version != nil, "...also with fail-on-conflict (there can be no conflict)");
        NSURL *unpaused = [docs URLByAppendingPathComponent:@"unpaused.txt"];
        Write(unpaused, @"u");
        error = AwaitError(^(void (^done)(NSError *)) {
            [fm uploadLocalVersionOfUbiquitousItemAtURL:unpaused withConflictResolutionPolicy:NSFileManagerUploadConflictPolicyDefault completionHandler:^(NSFileVersion *uploaded, NSError *e) { done(e); }];
        });
        MCI_CHECK(error.code == NSFeatureUnsupportedError && [error.userInfo[NSDebugDescriptionErrorKey] isEqualToString:@"Sync is not paused."], "uploading an item that is not paused fails: %s", error.userInfo[NSDebugDescriptionErrorKey] ? [error.userInfo[NSDebugDescriptionErrorKey] UTF8String] : "(no description)");
        version = nil;
        error = AwaitError(^(void (^done)(NSError *)) {
            [fm fetchLatestRemoteVersionOfItemAtURL:file completionHandler:^(NSFileVersion *latest, NSError *e) { version = latest; done(e); }];
        });
        MCI_CHECK(error == nil && [version.URL.path isEqualToString:file.path] && !version.isConflict, "fetching the latest remote version returns the current version");
        error = AwaitError(^(void (^done)(NSError *)) {
            [fm fetchLatestRemoteVersionOfItemAtURL:[docs URLByAppendingPathComponent:@"missing.txt"] completionHandler:^(NSFileVersion *latest, NSError *e) { done(e); }];
        });
        MCI_CHECK(error.code == NSFileNoSuchFileError, "fetching a missing item fails with NSFileNoSuchFileError");

        // resume: local changes made since the last upload are uploaded, which takes a moment
        Write(file, @"v3, written after the upload");
        MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsUploadedKey) isEqual:@NO], "a new change is not uploaded");
        error = AwaitError(^(void (^done)(NSError *)) { [fm resumeSyncForUbiquitousItemAtURL:file withBehavior:NSFileManagerResumeSyncBehaviorPreserveLocalChanges completionHandler:done]; });
        MCI_CHECK(error == nil && [ResourceValueOf(file, pausedKey) isEqual:@NO], "resume succeeds and clears the pause");
        MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsUploadingKey) isEqual:@YES] && [ResourceValueOf(file, NSURLUbiquitousItemIsUploadedKey) isEqual:@NO], "...the changes are being uploaded");
        MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [ResourceValueOf(file, NSURLUbiquitousItemIsUploadedKey) isEqual:@YES] && [ResourceValueOf(file, NSURLUbiquitousItemIsUploadingKey) isEqual:@NO]; }), "...and then everything is uploaded again");
        MCI_CHECK(SyncStateOnDisk(container)[@"Paused"][relative] == nil, "...also on disk");
        error = AwaitError(^(void (^done)(NSError *)) { [fm resumeSyncForUbiquitousItemAtURL:file withBehavior:NSFileManagerResumeSyncBehaviorPreserveLocalChanges completionHandler:done]; });
        MCI_CHECK(error.code == NSFeatureUnsupportedError && [error.userInfo[NSDebugDescriptionErrorKey] isEqualToString:@"Sync is not paused."], "resuming an item that is not paused fails");
        for (NSNumber *behavior in @[@(NSFileManagerResumeSyncBehaviorAfterUploadWithFailOnConflict), @(NSFileManagerResumeSyncBehaviorDropLocalChanges)]) {
            error = AwaitError(^(void (^done)(NSError *)) { [fm pauseSyncForUbiquitousItemAtURL:file completionHandler:done]; });
            error = error ?: AwaitError(^(void (^done)(NSError *)) { [fm resumeSyncForUbiquitousItemAtURL:file withBehavior:(NSFileManagerResumeSyncBehavior)behavior.integerValue completionHandler:done]; });
            MCI_CHECK(error == nil && [ResourceValueOf(file, pausedKey) isEqual:@NO] && [Read(file) hasPrefix:@"v3"], "pause + resume with behavior %ld works and keeps the data", (long)behavior.integerValue);
            MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemIsUploadingKey) isEqual:@NO], "...and without local changes there is nothing to upload");
        }
        AwaitError(^(void (^done)(NSError *)) { [fm resumeSyncForUbiquitousItemAtURL:package withBehavior:NSFileManagerResumeSyncBehaviorPreserveLocalChanges completionHandler:done]; });
        MCI_CHECK([ResourceValueOf(package, pausedKey) isEqual:@NO], "the package is resumed too");
        [NSFileCoordinator removeFilePresenter:presenter];
        [fm removeItemAtURL:outside error:nil];
    } else {
        MCI_CHECK(YES, "iOS 26 sync controls are not available on this system (skipped)");
    }
}

#pragma mark - NSFileVersion

static void TestFileVersions(void) {
    MCI_SECTION("NSFileVersion on container items");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    NSURL *file = [docs URLByAppendingPathComponent:@"versioned.txt"];
    Write(file, @"v1");

    NSFileVersion *current = [NSFileVersion currentVersionOfItemAtURL:file];
    MCI_CHECK(current != nil && [current.URL.path isEqualToString:file.path], "currentVersionOfItemAtURL: returns a version of the file");
    MCI_CHECK(current.hasLocalContents && !current.isConflict && current.modificationDate != nil && fabs(current.modificationDate.timeIntervalSinceNow) < 120, "...with local contents, not a conflict, a recent modification date");
    NSArray *others = [NSFileVersion otherVersionsOfItemAtURL:file], *conflicts = [NSFileVersion unresolvedConflictVersionsOfItemAtURL:file];
    MCI_CHECK(others != nil && others.count == 0, "otherVersionsOfItemAtURL: is an empty array (a single device has no other versions)");
    MCI_CHECK(conflicts != nil && conflicts.count == 0, "unresolvedConflictVersionsOfItemAtURL: is an empty array");
    MCI_CHECK([ResourceValueOf(file, NSURLUbiquitousItemHasUnresolvedConflictsKey) isEqual:@(conflicts.count > 0)], "NSURLUbiquitousItemHasUnresolvedConflictsKey agrees with the conflict versions (NO)");
    NSFileVersion *byIdentifier = [NSFileVersion versionOfItemAtURL:file forPersistentIdentifier:current.persistentIdentifier];
    MCI_CHECK(byIdentifier != nil && [byIdentifier isEqual:current], "versionOfItemAtURL:forPersistentIdentifier: finds it again");
    NSError *error = nil;
    MCI_CHECK([NSFileVersion removeOtherVersionsOfItemAtURL:file error:&error] && !error, "removeOtherVersionsOfItemAtURL: succeeds");
    current.resolved = YES;
    MCI_CHECK(YES, "marking the current version resolved does not throw");

    // Versions that live on the server: there are none, and asking must not fail.
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSArray *nonlocal = (id)@"unset";
    __block NSError *nonlocalError = nil;
    [NSFileVersion getNonlocalVersionsOfItemAtURL:file completionHandler:^(NSArray *versions, NSError *e) { nonlocal = versions; nonlocalError = e; dispatch_semaphore_signal(semaphore); }];
    MCI_CHECK(MCIWait(semaphore, kWait) && nonlocalError == nil && [nonlocal isEqualToArray:@[]], "getNonlocalVersionsOfItemAtURL: reports no versions and no error (%s)", nonlocalError.description.UTF8String);
    [NSFileVersion getNonlocalVersionsOfItemAtURL:[docs URLByAppendingPathComponent:@"missing.txt"] completionHandler:^(NSArray *versions, NSError *e) { nonlocal = versions; nonlocalError = e; dispatch_semaphore_signal(semaphore); }];
    MCI_CHECK(MCIWait(semaphore, kWait) && nonlocal == nil && nonlocalError.code == NSFileNoSuchFileError, "...and for a missing file the usual NSFileNoSuchFileError");
    NSURL *outside = OutsideURL(@"plain-local.txt");
    Write(outside, @"x");
    [NSFileVersion getNonlocalVersionsOfItemAtURL:outside completionHandler:^(NSArray *versions, NSError *e) { nonlocal = versions; nonlocalError = e; dispatch_semaphore_signal(semaphore); }];
    MCI_CHECK(MCIWait(semaphore, kWait) && nonlocalError.code == NSFeatureUnsupportedError, "a file outside iCloud keeps the system's answer (NSFeatureUnsupportedError)");
    [FM() removeItemAtURL:outside error:nil];

    // UIDocument saves and conflict state.
    NSURL *documentURL = [docs URLByAppendingPathComponent:@"saved.bin"];
    dispatch_semaphore_t saved = dispatch_semaphore_create(0);
    __block BOOL firstSave = NO, secondSave = NO, closed = NO;
    __block UIDocumentState state = UIDocumentStateClosed;
    OnMain(^{
        TestDocument *document = [[TestDocument alloc] initWithFileURL:documentURL];
        document.payload = [@"first" dataUsingEncoding:NSUTF8StringEncoding];
        [document saveToURL:documentURL forSaveOperation:UIDocumentSaveForCreating completionHandler:^(BOOL ok) {
            firstSave = ok;
            document.payload = [@"second" dataUsingEncoding:NSUTF8StringEncoding];
            [document saveToURL:documentURL forSaveOperation:UIDocumentSaveForOverwriting completionHandler:^(BOOL ok2) {
                secondSave = ok2;
                state = document.documentState;
                [document closeWithCompletionHandler:^(BOOL ok3) { closed = ok3; dispatch_semaphore_signal(saved); }];
            }];
        }];
    });
    MCIWait(saved, kWait);
    MCI_CHECK(firstSave && secondSave && closed, "a UIDocument can be created, overwritten and closed in the container");
    MCI_CHECK(!(state & UIDocumentStateInConflict) && !(state & UIDocumentStateSavingError), "...and never reports a conflict or a saving error (state %lu)", (unsigned long)state);
    MCI_CHECK([NSFileVersion unresolvedConflictVersionsOfItemAtURL:documentURL].count == 0 && [ResourceValueOf(documentURL, NSURLUbiquitousItemHasUnresolvedConflictsKey) isEqual:@NO], "its conflict versions and the HasUnresolvedConflicts key agree");
    MCI_CHECK([[NSString stringWithContentsOfURL:documentURL encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"second"], "the last save is what is on disk");
}

#pragma mark - File coordination options

static void TestCoordinationOptions(void) {
    MCI_SECTION("NSFileCoordinator options on container items");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    NSURL *file = [docs URLByAppendingPathComponent:@"coordinated.txt"], *folder = [docs URLByAppendingPathComponent:@"folder" isDirectory:YES], *package = [docs URLByAppendingPathComponent:@"Doc.rtfd" isDirectory:YES];
    Write(file, @"content");
    Write([folder URLByAppendingPathComponent:@"in.txt"], @"in");
    Write([package URLByAppendingPathComponent:@"inner.rtf"], @"inside the package");

    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    NSError *error = nil;
    for (NSURL *item in @[file, folder, package]) {
        __block BOOL ran = NO;
        [coordinator coordinateReadingItemAtURL:item options:NSFileCoordinatorReadingImmediatelyAvailableMetadataOnly error:&error byAccessor:^(NSURL *url) { ran = [url.lastPathComponent isEqualToString:item.lastPathComponent]; }];
        MCI_CHECK(ran && !error, "ReadingImmediatelyAvailableMetadataOnly on %s runs at once (%s)", item.lastPathComponent.UTF8String, error.description.UTF8String);
    }
    __block NSString *fileText = nil;
    [coordinator coordinateReadingItemAtURL:file options:NSFileCoordinatorReadingWithoutChanges error:&error byAccessor:^(NSURL *url) { fileText = Read(url); }];
    MCI_CHECK([fileText isEqualToString:@"content"] && !error, "ReadingWithoutChanges reads the file");
    __block NSData *uploaded = nil;
    __block NSString *uploadedName = nil;
    [coordinator coordinateReadingItemAtURL:file options:NSFileCoordinatorReadingForUploading error:&error byAccessor:^(NSURL *url) { uploaded = [NSData dataWithContentsOfURL:url]; uploadedName = url.lastPathComponent; }];
    MCI_CHECK([uploaded isEqualToData:[@"content" dataUsingEncoding:NSUTF8StringEncoding]] && !error, "ReadingForUploading hands out the file's data");
    __block NSUInteger zipLength = 0;
    __block NSString *zipName = nil;
    [coordinator coordinateReadingItemAtURL:package options:NSFileCoordinatorReadingForUploading error:&error byAccessor:^(NSURL *url) { zipName = url.lastPathComponent; zipLength = [NSData dataWithContentsOfURL:url].length; }];
    MCI_CHECK(!error && zipLength > 0 && [zipName hasSuffix:@".zip"], "ReadingForUploading a package hands out a zip of it (%s, %lu bytes)", zipName.UTF8String, (unsigned long)zipLength);

    // Writes.
    for (NSNumber *option in @[@(NSFileCoordinatorWritingForReplacing), @(NSFileCoordinatorWritingForMerging), @(NSFileCoordinatorWritingContentIndependentMetadataOnly)]) {
        __block BOOL ran = NO;
        [coordinator coordinateWritingItemAtURL:file options:option.unsignedIntegerValue error:&error byAccessor:^(NSURL *url) {
            ran = YES;
            if (option.unsignedIntegerValue != NSFileCoordinatorWritingContentIndependentMetadataOnly) [[NSString stringWithFormat:@"written with option %@", option] writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }];
        MCI_CHECK(ran && !error, "writing with option %@ runs (%s)", option, error.description.UTF8String);
    }
    MCI_CHECK([Read(file) hasPrefix:@"written with option"] && [FM() isUbiquitousItemAtURL:file], "the file holds the last coordinated write and is still an iCloud item");

    // Replace through the file manager inside the accessor, as document-based apps do.
    NSURL *replacement = OutsideURL(@"replacement.txt");
    Write(replacement, @"replacement content");
    __block NSURL *resulting = nil;
    [coordinator coordinateWritingItemAtURL:file options:NSFileCoordinatorWritingForReplacing error:&error byAccessor:^(NSURL *url) {
        [FM() replaceItemAtURL:url withItemAtURL:replacement backupItemName:nil options:0 resultingItemURL:&resulting error:nil];
    }];
    MCI_CHECK([Read(file) isEqualToString:@"replacement content"] && !error, "replaceItemAtURL: inside a ForReplacing accessor replaces the iCloud item");

    // Move with willMove / didMove.
    NSURL *moved = [docs URLByAppendingPathComponent:@"moved.txt"];
    [coordinator coordinateWritingItemAtURL:file options:NSFileCoordinatorWritingForMoving writingItemAtURL:moved options:NSFileCoordinatorWritingForReplacing error:&error byAccessor:^(NSURL *from, NSURL *to) {
        [coordinator itemAtURL:from willMoveToURL:to];
        [FM() moveItemAtURL:from toURL:to error:nil];
        [coordinator itemAtURL:from didMoveToURL:to];
    }];
    MCI_CHECK(!error && ![FM() fileExistsAtPath:file.path] && [FM() isUbiquitousItemAtURL:moved], "a coordinated move inside the container works");

    // Batches and the asynchronous API.
    __block NSUInteger batchRan = 0;
    [coordinator prepareForReadingItemsAtURLs:@[moved, [folder URLByAppendingPathComponent:@"in.txt"]] options:0 writingItemsAtURLs:@[[docs URLByAppendingPathComponent:@"batch.txt"]] options:0 error:&error byAccessor:^(void (^completion)(void)) {
        batchRan++;
        completion();
    }];
    MCI_CHECK(batchRan == 1 && !error, "prepareForReadingItemsAtURLs:... runs its accessor");
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *asyncError = nil;
    __block NSString *asyncRead = nil;
    NSFileAccessIntent *readIntent = [NSFileAccessIntent readingIntentWithURL:moved options:0];
    NSFileAccessIntent *writeIntent = [NSFileAccessIntent writingIntentWithURL:[docs URLByAppendingPathComponent:@"async.txt"] options:0];
    [coordinator coordinateAccessWithIntents:@[readIntent, writeIntent] queue:[NSOperationQueue new] byAccessor:^(NSError *e) {
        asyncError = e;
        asyncRead = Read(readIntent.URL);
        [@"async write" writeToURL:writeIntent.URL atomically:YES encoding:NSUTF8StringEncoding error:nil];
        dispatch_semaphore_signal(done);
    }];
    MCIWait(done, kWait);
    MCI_CHECK(!asyncError && [asyncRead isEqualToString:@"replacement content"] && [Read([docs URLByAppendingPathComponent:@"async.txt"]) isEqualToString:@"async write"], "coordinateAccessWithIntents:queue:byAccessor: reads and writes");

    // Deleting.
    [coordinator coordinateWritingItemAtURL:moved options:NSFileCoordinatorWritingForDeleting error:&error byAccessor:^(NSURL *url) { [FM() removeItemAtURL:url error:nil]; }];
    MCI_CHECK(!error && ![FM() fileExistsAtPath:moved.path], "a ForDeleting accessor removes the item");
    [FM() removeItemAtURL:replacement error:nil];

    // Bookmarks, including resource values captured in them.
    NSURL *bookmarked = [docs URLByAppendingPathComponent:@"bookmarked.txt"];
    Write(bookmarked, @"bookmark me");
    NSData *bookmark = [bookmarked bookmarkDataWithOptions:0 includingResourceValuesForKeys:@[NSURLIsUbiquitousItemKey, NSURLUbiquitousItemDownloadingStatusKey, NSURLNameKey] relativeToURL:nil error:&error];
    MCI_CHECK(bookmark.length > 0, "bookmark data can be made for a container item (%s)", error.description.UTF8String);
    BOOL stale = NO;
    NSURL *resolved = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
    MCI_CHECK([resolved.path isEqualToString:bookmarked.path] && [FM() isUbiquitousItemAtURL:resolved], "...and resolves to the same iCloud item");
    NSDictionary *captured = [NSURL resourceValuesForKeys:@[NSURLNameKey] fromBookmarkData:bookmark];
    MCI_CHECK([captured[NSURLNameKey] isEqual:@"bookmarked.txt"], "resource values come out of the bookmark");
}

#pragma mark - Container identifiers

static void TestContainerIdentifiers(void) {
    MCI_SECTION("containers for other identifiers");
    ResetContainers();
    NSURL *defaultContainer = RequireContainer();
    if (!defaultContainer) return;
    NSURL *ubiquityRoot = defaultContainer.URLByDeletingLastPathComponent;
    NSMutableString *veryLong = [NSMutableString stringWithString:@"iCloud.com.example."];
    while (veryLong.length < 400) [veryLong appendString:@"segment.with.dots."];
    NSArray<NSString *> *identifiers = @[@"iCloud.com.example.other", @"iCloud.com.example.with space", @"iCloud.com.example/slash", @"../escape", @".hidden", @"iCloud.com.example.ünïcode.日本",
                                         @"iCloud.com.example.percent%20encoded", veryLong];
    NSMutableSet<NSString *> *paths = [NSMutableSet setWithObject:defaultContainer.path];
    BOOL allUsable = YES, allInside = YES, allStable = YES;
    for (NSString *identifier in identifiers) {
        NSURL *url = [FM() URLForUbiquityContainerIdentifier:identifier];
        BOOL isDirectory = NO;
        BOOL exists = url && [FM() fileExistsAtPath:[url.path stringByAppendingPathComponent:@"Documents"] isDirectory:&isDirectory] && isDirectory;
        allUsable = allUsable && exists && url.lastPathComponent.length > 0 && [url.lastPathComponent lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 255;
        allInside = allInside && [url.URLByDeletingLastPathComponent.path isEqualToString:ubiquityRoot.path];
        allStable = allStable && [[FM() URLForUbiquityContainerIdentifier:identifier] isEqual:url];
        [paths addObject:url.path];
        Write([url URLByAppendingPathComponent:@"Documents/inside.txt"], identifier);
        allUsable = allUsable && [FM() isUbiquitousItemAtURL:[url URLByAppendingPathComponent:@"Documents/inside.txt"]];
    }
    MCI_CHECK(allUsable, "every identifier (spaces, slashes, '..', unicode, 400+ characters) gets a usable container with a Documents folder");
    MCI_CHECK(allInside, "...directly below the Ubiquity folder, nothing escapes it");
    MCI_CHECK(allStable, "...and the same URL on every call");
    MCI_CHECK(paths.count == identifiers.count + 1, "...and different identifiers never share a container (%lu containers)", (unsigned long)paths.count);

    // One query covers the files of all of the app's containers, like the system's documents scope.
    NSArray *found = Gather(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K == 'inside.txt'", NSMetadataItemFSNameKey]);
    MCI_CHECK(found.count == identifiers.count, "the Documents scope sees the files of every container (%lu)", (unsigned long)found.count);
    MCI_CHECK(FM().ubiquityIdentityToken != nil && [FM().ubiquityIdentityToken isEqual:FM().ubiquityIdentityToken], "the identity token does not depend on the container");
}

#pragma mark - UIDocumentBrowserViewController

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void TestDocumentBrowser(void) {
    MCI_SECTION("UIDocumentBrowserViewController with a container");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *file = [container URLByAppendingPathComponent:@"Documents/browsed.txt"];
    Write(file, @"x");
    __block UIDocumentBrowserViewController *browser = nil;
    OnMain(^{
        browser = [[UIDocumentBrowserViewController alloc] initForOpeningFilesWithContentTypes:nil];
        browser.allowsDocumentCreation = YES;
        UIWindow *window = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) { window = [(UIWindowScene *)scene windows].firstObject; break; }
        }
        window = window ?: UIApplication.sharedApplication.windows.firstObject;
        [window.rootViewController presentViewController:browser animated:NO completion:nil];
    });
    Spin(1.0);
    __block BOOL presented = NO;
    OnMain(^{ presented = browser.presentingViewController != nil || browser.view.window != nil; });
    MCI_CHECK(browser != nil && presented, "a document browser can be created and presented in the app");
    dispatch_semaphore_t revealed = dispatch_semaphore_create(0);
    __block BOOL completionCalled = NO;
    __block NSError *revealError = nil;
    OnMain(^{
        [browser revealDocumentAtURL:file importIfNeeded:NO completion:^(NSURL *revealedURL, NSError *error) { completionCalled = YES; revealError = error; dispatch_semaphore_signal(revealed); }];
    });
    MCI_CHECK(MCIWait(revealed, kWait) && completionCalled, "revealDocumentAtURL: on an iCloud item completes, success or error (%s)", revealError.localizedDescription.UTF8String ?: "success");
    OnMain(^{ [browser dismissViewControllerAnimated:NO completion:nil]; });
}
#pragma clang diagnostic pop
