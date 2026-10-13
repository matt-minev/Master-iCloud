// Ubiquity module tests. The app has no iCloud entitlement, like a sideloaded one: without the dylib every
// ubiquity API fails, so each check below is a statement about the replacement.
#import "MCITest.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

extern void MCIRunSwiftUbiquityTests(void);

#pragma mark - Helpers

/// Positive waits are generous: the simulator host is often heavily loaded. Negative waits ("nothing arrives") stay
/// short. Once a positive wait has run out, nothing else will arrive either and the rest of the run stops being patient.
static NSTimeInterval kWait = 15;

static void NoteWaitFailed(NSTimeInterval requested) {
    if (requested == kWait) kWait = 1.0;
}

static NSFileManager *FM(void) { return NSFileManager.defaultManager; }

static void OnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block(); else dispatch_sync(dispatch_get_main_queue(), block);
}

static NSURL *ContainerURL(void) { return [FM() URLForUbiquityContainerIdentifier:nil]; }

/// Sections that cannot run without a container fail loudly instead of silently doing nothing.
static NSURL *RequireContainer(void) {
    NSURL *container = ContainerURL();
    MCI_CHECK(container != nil, "section needs the default ubiquity container");
    return container;
}

static BOOL Write(NSURL *url, NSString *content) {
    [FM() createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    return [content writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSString *Read(NSURL *url) {
    return [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
}

/// Empties every container so each section starts from a known tree.
static void ResetContainers(void) {
    NSURL *container = ContainerURL();
    if (!container) return;
    NSURL *root = container.URLByDeletingLastPathComponent;
    for (NSURL *child in [FM() contentsOfDirectoryAtURL:root includingPropertiesForKeys:nil options:0 error:nil]) {
        [FM() removeItemAtURL:child error:nil];
    }
    ContainerURL();
}

static NSURL *OutsideURL(NSString *name) {
    NSURL *documents = [FM() URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    return [documents URLByAppendingPathComponent:name];
}

static NSSet<NSString *> *Names(NSArray *items) {
    NSMutableSet *names = [NSMutableSet set];
    for (NSMetadataItem *item in items) [names addObject:[item valueForAttribute:NSMetadataItemFSNameKey] ?: @"(nil)"];
    return names;
}

static NSSet<NSString *> *SetOf(NSArray<NSString *> *names) { return [NSSet setWithArray:names]; }

/// Records every NSMetadataQuery notification of one query, with where it was delivered.
@interface QueryEvents : NSObject
- (instancetype)initWithQuery:(NSMetadataQuery *)query;
- (BOOL)waitForName:(NSNotificationName)name count:(NSUInteger)count timeout:(NSTimeInterval)timeout;
- (NSUInteger)countOfName:(NSNotificationName)name;
- (NSArray<NSString *> *)names;
- (NSDictionary *)lastUserInfoForName:(NSNotificationName)name;
- (BOOL)lastDeliveryOfName:(NSNotificationName)name wasOnMainThread:(BOOL *)onMain currentQueue:(NSOperationQueue **)queue;
- (void)reset;
- (void)invalidate;
@end

@implementation QueryEvents {
    NSCondition *_condition;
    NSMutableArray<NSDictionary *> *_events;
    NSMutableArray *_tokens;
}

- (instancetype)initWithQuery:(NSMetadataQuery *)query {
    if ((self = [super init])) {
        _condition = [NSCondition new];
        _events = [NSMutableArray array];
        _tokens = [NSMutableArray array];
        for (NSNotificationName name in @[NSMetadataQueryDidStartGatheringNotification, NSMetadataQueryGatheringProgressNotification,
                                          NSMetadataQueryDidFinishGatheringNotification, NSMetadataQueryDidUpdateNotification]) {
            [_tokens addObject:[NSNotificationCenter.defaultCenter addObserverForName:name object:query queue:nil usingBlock:^(NSNotification *note) {
                [self->_condition lock];
                [self->_events addObject:@{@"name": note.name, @"info": note.userInfo ?: @{}, @"main": @(NSThread.isMainThread),
                                           @"queue": NSOperationQueue.currentQueue ?: (id)NSNull.null}];
                [self->_condition broadcast];
                [self->_condition unlock];
            }]];
        }
    }
    return self;
}

- (NSUInteger)countOfName:(NSNotificationName)name {
    [_condition lock];
    NSUInteger count = 0;
    for (NSDictionary *event in _events) if ([event[@"name"] isEqual:name]) count++;
    [_condition unlock];
    return count;
}

- (BOOL)waitForName:(NSNotificationName)name count:(NSUInteger)count timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [_condition lock];
    BOOL ok = YES;
    while (YES) {
        NSUInteger seen = 0;
        for (NSDictionary *event in _events) if ([event[@"name"] isEqual:name]) seen++;
        if (seen >= count) break;
        if (![_condition waitUntilDate:deadline]) { ok = NO; break; }
    }
    [_condition unlock];
    if (!ok) NoteWaitFailed(timeout);
    return ok;
}

- (NSArray<NSString *> *)names {
    [_condition lock];
    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *event in _events) [names addObject:[event[@"name"] stringByReplacingOccurrencesOfString:@"NSMetadataQuery" withString:@""]];
    [_condition unlock];
    return names;
}

- (NSDictionary *)lastUserInfoForName:(NSNotificationName)name {
    [_condition lock];
    NSDictionary *info = nil;
    for (NSDictionary *event in _events) if ([event[@"name"] isEqual:name]) info = event[@"info"];
    [_condition unlock];
    return info;
}

- (BOOL)lastDeliveryOfName:(NSNotificationName)name wasOnMainThread:(BOOL *)onMain currentQueue:(NSOperationQueue **)queue {
    [_condition lock];
    NSDictionary *last = nil;
    for (NSDictionary *event in _events) if ([event[@"name"] isEqual:name]) last = event;
    [_condition unlock];
    if (!last) return NO;
    *onMain = [last[@"main"] boolValue];
    *queue = last[@"queue"] == NSNull.null ? nil : last[@"queue"];
    return YES;
}

- (void)reset { [_condition lock]; [_events removeAllObjects]; [_condition unlock]; }

- (void)invalidate {
    for (id token in _tokens) [NSNotificationCenter.defaultCenter removeObserver:token];
    [_tokens removeAllObjects];
}
@end

/// Starts `query` on the main thread, as the API requires, and waits for the initial gathering to end.
static BOOL StartAndGather(NSMetadataQuery *query, QueryEvents *events) {
    __block BOOL started = NO;
    OnMain(^{ started = [query startQuery]; });
    return started && [events waitForName:NSMetadataQueryDidFinishGatheringNotification count:1 timeout:kWait];
}

static void StopQuery(NSMetadataQuery *query) { OnMain(^{ [query stopQuery]; }); }

static NSMetadataQuery *MakeQuery(NSArray *scopes, NSPredicate *predicate) {
    NSMetadataQuery *query = [NSMetadataQuery new];
    query.searchScopes = scopes;
    query.predicate = predicate;
    return query;
}

static NSPredicate *AllFiles(void) { return [NSPredicate predicateWithFormat:@"%K LIKE '*'", NSMetadataItemFSNameKey]; }

/// Runs a fresh query over `scopes` to completion and returns its results.
static NSArray *Gather(NSArray *scopes, NSPredicate *predicate) {
    NSMetadataQuery *query = MakeQuery(scopes, predicate);
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    BOOL ok = StartAndGather(query, events);
    NSArray *results = ok ? [query.results copy] : nil;
    StopQuery(query);
    [events invalidate];
    return results;
}

static NSUInteger (*WatchedQueryCount)(void);

static void Spin(NSTimeInterval seconds) { [NSThread sleepForTimeInterval:seconds]; }

static BOOL WaitUntil(NSTimeInterval timeout, BOOL (^condition)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition()) {
        if (deadline.timeIntervalSinceNow <= 0) { NoteWaitFailed(timeout); return NO; }
        Spin(0.05);
    }
    return YES;
}

#pragma mark - Identity and container

static void TestIdentityAndContainer(void) {
    MCI_SECTION("identity token and container URLs");
    id token = FM().ubiquityIdentityToken;
    MCI_CHECK(token != nil, "ubiquityIdentityToken is non-nil (iCloud looks signed in)");
    MCI_CHECK([token isEqual:FM().ubiquityIdentityToken], "token is equal across calls");
    MCI_CHECK([token hash] == [FM().ubiquityIdentityToken hash], "token hash is stable");
    MCI_CHECK([token conformsToProtocol:@protocol(NSCoding)] && [token conformsToProtocol:@protocol(NSCopying)], "token conforms to NSCoding and NSCopying");
    MCI_CHECK([[token copy] isEqual:token], "copy of token is equal");
    if (token) {
        NSError *error = nil;
        NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:token requiringSecureCoding:YES error:&error];
        MCI_CHECK(archived != nil, "token archives securely (%s)", error.description.UTF8String);
        id restored = archived ? [NSKeyedUnarchiver unarchivedObjectOfClasses:[NSSet setWithObject:[token class]] fromData:archived error:&error] : nil;
        MCI_CHECK([restored isEqual:token], "unarchived token equals the original (account-change detection survives relaunch)");
    }

    NSURL *container = ContainerURL();
    MCI_CHECK(container != nil, "default container URL exists: %s", container.path.UTF8String);
    if (!container) return;
    BOOL isDirectory = NO;
    MCI_CHECK([FM() fileExistsAtPath:container.path isDirectory:&isDirectory] && isDirectory, "container directory was created");
    MCI_CHECK([FM() fileExistsAtPath:[container.path stringByAppendingPathComponent:@"Documents"] isDirectory:&isDirectory] && isDirectory, "<container>/Documents exists");
    NSString *documents = [FM() URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject.path;
    MCI_CHECK([container.path hasPrefix:[documents stringByAppendingPathComponent:@"MasteriCloud/Ubiquity/"]], "container lives in Documents/MasteriCloud/Ubiquity");
    MCI_CHECK([[FM() URLForUbiquityContainerIdentifier:@""] isEqual:container], "empty identifier means the default container");
    NSString *defaultId = [@"iCloud." stringByAppendingString:NSBundle.mainBundle.bundleIdentifier];
    MCI_CHECK([[FM() URLForUbiquityContainerIdentifier:defaultId] isEqual:container], "default identifier iCloud.<bundle id> maps to the default container");

    NSURL *other = [FM() URLForUbiquityContainerIdentifier:@"iCloud.com.example.other"];
    MCI_CHECK(other != nil && ![other isEqual:container], "another identifier gets its own container");
    MCI_CHECK([[FM() URLForUbiquityContainerIdentifier:@"iCloud.com.example.other"] isEqual:other], "same identifier returns the same URL");

    __block NSURL *fromBackground = nil;
    OnMain(^{ fromBackground = ContainerURL(); });
    MCI_CHECK([fromBackground isEqual:container], "main thread gets the same URL");
}

#pragma mark - FileManager

static void TestFileManagerCalls(void) {
    MCI_SECTION("NSFileManager ubiquity calls");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *inside = [container URLByAppendingPathComponent:@"Documents/note.txt"];
    Write(inside, @"cloud");
    NSURL *outside = OutsideURL(@"local.txt");
    Write(outside, @"local");

    MCI_CHECK([FM() isUbiquitousItemAtURL:inside], "isUbiquitousItemAtURL: YES for a file in the container");
    MCI_CHECK([FM() isUbiquitousItemAtURL:[container URLByAppendingPathComponent:@"Documents"]], "YES for the Documents folder");
    MCI_CHECK(![FM() isUbiquitousItemAtURL:outside], "NO for a file outside every container");
    MCI_CHECK(![FM() isUbiquitousItemAtURL:[container URLByAppendingPathComponent:@"Documents/missing.txt"]], "NO for a missing file");
    NSURL *dotted = [NSURL fileURLWithPath:[container.path stringByAppendingString:@"/Documents/../Documents/./note.txt"]];
    MCI_CHECK([FM() isUbiquitousItemAtURL:dotted], "path with ./.. components is recognised");
    MCI_CHECK(![FM() isUbiquitousItemAtURL:[NSURL URLWithString:@"https://example.com/note.txt"]], "NO for a non-file URL");

    NSError *error = nil;
    MCI_CHECK([FM() startDownloadingUbiquitousItemAtURL:inside error:&error] && !error, "startDownloadingUbiquitousItemAtURL: succeeds");
    error = nil;
    MCI_CHECK([FM() evictUbiquitousItemAtURL:inside error:&error] && !error, "evictUbiquitousItemAtURL: succeeds");
    MCI_CHECK([FM() fileExistsAtPath:inside.path] && [Read(inside) isEqualToString:@"cloud"], "evict keeps the data (it is the only copy)");
    error = nil;
    NSURL *missing = [container URLByAppendingPathComponent:@"Documents/missing.txt"];
    MCI_CHECK(![FM() startDownloadingUbiquitousItemAtURL:missing error:&error] && error.code == NSFileNoSuchFileError, "downloading a missing item fails with NSFileNoSuchFileError (%s)", error.description.UTF8String);

    NSDate *expires = nil;
    error = nil;
    NSURL *published = [FM() URLForPublishingUbiquitousItemAtURL:inside expirationDate:&expires error:&error];
    MCI_CHECK(published != nil && [published.path isEqualToString:inside.path], "URLForPublishing returns a URL for the item");
    MCI_CHECK(expires != nil && [expires timeIntervalSinceNow] > 60, "expiration date is in the future");
    error = nil;
    MCI_CHECK([FM() URLForPublishingUbiquitousItemAtURL:missing expirationDate:&expires error:&error] == nil && error != nil, "publishing a missing item fails");

    // setUbiquitous: moving in and out.
    NSURL *target = [container URLByAppendingPathComponent:@"Documents/projects/2024/moved.txt"];
    error = nil;
    BOOL moved = [FM() setUbiquitous:YES itemAtURL:outside destinationURL:target error:&error];
    MCI_CHECK(moved && !error, "setUbiquitous:YES moves a file into the container (%s)", error.description.UTF8String);
    MCI_CHECK(![FM() fileExistsAtPath:outside.path] && [Read(target) isEqualToString:@"local"], "source is gone, content arrived, parents were created");
    MCI_CHECK([FM() isUbiquitousItemAtURL:target], "moved item reports as ubiquitous");

    NSURL *back = OutsideURL(@"returned.txt");
    error = nil;
    moved = [FM() setUbiquitous:NO itemAtURL:target destinationURL:back error:&error];
    MCI_CHECK(moved && [Read(back) isEqualToString:@"local"] && ![FM() fileExistsAtPath:target.path], "setUbiquitous:NO moves it back out (%s)", error.description.UTF8String);
    [FM() removeItemAtURL:back error:nil];

    Write(outside, @"again");
    error = nil;
    MCI_CHECK(![FM() setUbiquitous:YES itemAtURL:outside destinationURL:OutsideURL(@"elsewhere.txt") error:&error] && error != nil,
              "YES with a destination outside every container fails: %s", error.localizedDescription.UTF8String);
    error = nil;
    MCI_CHECK(![FM() setUbiquitous:NO itemAtURL:outside destinationURL:OutsideURL(@"x.txt") error:&error] && error != nil,
              "NO with an item that is not in a container fails");
    error = nil;
    MCI_CHECK(![FM() setUbiquitous:YES itemAtURL:OutsideURL(@"nothing.txt") destinationURL:target error:&error] && error.code == NSFileNoSuchFileError,
              "missing source fails with NSFileNoSuchFileError");
    error = nil;
    MCI_CHECK(![FM() setUbiquitous:YES itemAtURL:[NSURL URLWithString:@"https://example.com/a"] destinationURL:target error:&error] && error != nil,
              "non-file URL fails");
    [FM() removeItemAtURL:outside error:nil];
}

#pragma mark - NSURL resource values

static void TestResourceValues(void) {
    MCI_SECTION("NSURL ubiquity resource values");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *file = [container URLByAppendingPathComponent:@"Documents/values.txt"];
    Write(file, @"12345678");

    NSArray *keys = @[NSURLIsUbiquitousItemKey, NSURLUbiquitousItemDownloadingStatusKey, NSURLUbiquitousItemIsDownloadingKey,
                      NSURLUbiquitousItemIsUploadingKey, NSURLUbiquitousItemIsUploadedKey, NSURLUbiquitousItemHasUnresolvedConflictsKey,
                      NSURLUbiquitousItemDownloadingErrorKey, NSURLUbiquitousItemUploadingErrorKey, NSURLUbiquitousItemContainerDisplayNameKey,
                      NSURLUbiquitousItemDownloadRequestedKey, NSURLUbiquitousItemIsSharedKey];
    NSError *error = nil;
    NSDictionary *values = [file resourceValuesForKeys:keys error:&error];
    MCI_CHECK(values != nil && !error, "resourceValuesForKeys: succeeds (%s)", error.description.UTF8String);
    MCI_CHECK([values[NSURLIsUbiquitousItemKey] isEqual:@YES], "NSURLIsUbiquitousItemKey = YES");
    MCI_CHECK([values[NSURLUbiquitousItemDownloadingStatusKey] isEqual:NSURLUbiquitousItemDownloadingStatusCurrent], "downloading status = current");
    MCI_CHECK([values[NSURLUbiquitousItemIsDownloadingKey] isEqual:@NO], "IsDownloading = NO");
    MCI_CHECK([values[NSURLUbiquitousItemIsUploadingKey] isEqual:@NO], "IsUploading = NO");
    MCI_CHECK([values[NSURLUbiquitousItemIsUploadedKey] isEqual:@YES], "IsUploaded = YES");
    MCI_CHECK([values[NSURLUbiquitousItemHasUnresolvedConflictsKey] isEqual:@NO], "HasUnresolvedConflicts = NO");
    MCI_CHECK(values[NSURLUbiquitousItemDownloadingErrorKey] == nil && values[NSURLUbiquitousItemUploadingErrorKey] == nil, "download/upload errors are absent");
    MCI_CHECK([values[NSURLUbiquitousItemContainerDisplayNameKey] length] > 0, "container display name: %s", [values[NSURLUbiquitousItemContainerDisplayNameKey] UTF8String]);
    MCI_CHECK([values[NSURLUbiquitousItemDownloadRequestedKey] isEqual:@NO] && [values[NSURLUbiquitousItemIsSharedKey] isEqual:@NO], "DownloadRequested and IsShared = NO");

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    id value = nil;
    MCI_CHECK([file getResourceValue:&value forKey:NSURLUbiquitousItemPercentDownloadedKey error:&error] && [value doubleValue] == 100.0, "PercentDownloaded = 100");
    MCI_CHECK([file getResourceValue:&value forKey:NSURLUbiquitousItemPercentUploadedKey error:&error] && [value doubleValue] == 100.0, "PercentUploaded = 100");
    MCI_CHECK([file getResourceValue:&value forKey:NSURLUbiquitousItemIsDownloadedKey error:&error] && [value isEqual:@YES], "IsDownloaded = YES");
#pragma clang diagnostic pop
    MCI_CHECK([file getResourceValue:&value forKey:@"NSURLUbiquitousItemIsExcludedFromSyncKey" error:&error] && [value isEqual:@NO], "IsExcludedFromSync = NO");
    MCI_CHECK([file getResourceValue:&value forKey:NSURLIsUbiquitousItemKey error:&error] && [value isEqual:@YES], "getResourceValue:forKey:error: answers IsUbiquitous");
    value = @"sentinel";
    MCI_CHECK([file getResourceValue:&value forKey:NSURLUbiquitousItemDownloadingErrorKey error:&error] && value == nil, "getResourceValue for a nil value returns YES and nil");
    MCI_CHECK([file getResourceValue:&value forKey:NSURLUbiquitousSharedItemCurrentUserRoleKey error:&error] && value == nil, "shared-item role is nil for unshared items");

    MCI_CHECK([file setResourceValue:@YES forKey:@"NSURLUbiquitousItemIsExcludedFromSyncKey" error:&error], "setting IsExcludedFromSync is accepted (%s)", error.description.UTF8String);
    MCI_CHECK([file setResourceValues:@{@"NSURLUbiquitousItemIsExcludedFromSyncKey": @YES} error:&error], "...also through setResourceValues:");
    MCI_CHECK(([file setResourceValues:@{@"NSURLUbiquitousItemIsExcludedFromSyncKey": @YES, NSURLIsExcludedFromBackupKey: @YES} error:&error] &&
               [[file resourceValuesForKeys:@[NSURLIsExcludedFromBackupKey] error:&error][NSURLIsExcludedFromBackupKey] boolValue]), "...and mixed with an ordinary writable key");

    NSDictionary *mixed = [file resourceValuesForKeys:@[NSURLNameKey, NSURLFileSizeKey, NSURLIsUbiquitousItemKey, NSURLIsDirectoryKey] error:&error];
    MCI_CHECK([mixed[NSURLNameKey] isEqual:@"values.txt"] && [mixed[NSURLFileSizeKey] isEqual:@8] && [mixed[NSURLIsDirectoryKey] isEqual:@NO] && [mixed[NSURLIsUbiquitousItemKey] isEqual:@YES],
              "mixed ubiquity and ordinary keys are merged: %s", mixed.description.UTF8String);
    NSDictionary *ordinary = [file resourceValuesForKeys:@[NSURLNameKey, NSURLFileSizeKey] error:&error];
    MCI_CHECK(ordinary.count == 2, "ordinary keys alone take the original path");

    NSURL *folder = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    MCI_CHECK([folder getResourceValue:&value forKey:NSURLIsUbiquitousItemKey error:&error] && [value isEqual:@YES], "directories are ubiquitous too");

    NSURL *outside = OutsideURL(@"plain.txt");
    Write(outside, @"x");
    value = nil;
    [outside getResourceValue:&value forKey:NSURLIsUbiquitousItemKey error:&error];
    MCI_CHECK(![value isEqual:@YES], "a file outside the containers is not ubiquitous (%s)", [value description].UTF8String);
    NSDictionary *outsideValues = [outside resourceValuesForKeys:@[NSURLNameKey, NSURLIsUbiquitousItemKey] error:&error];
    MCI_CHECK([outsideValues[NSURLNameKey] isEqual:@"plain.txt"] && ![outsideValues[NSURLIsUbiquitousItemKey] isEqual:@YES], "outside URL: ordinary key answered, ubiquity key not YES");
    [FM() removeItemAtURL:outside error:nil];

    value = nil;
    NSURL *missing = [container URLByAppendingPathComponent:@"Documents/not-there.txt"];
    [missing getResourceValue:&value forKey:NSURLIsUbiquitousItemKey error:&error];
    MCI_CHECK(![value isEqual:@YES], "a missing file is not claimed to be ubiquitous");

    error = nil;
    MCI_CHECK([file checkResourceIsReachableAndReturnError:&error] && !error, "checkResourceIsReachable is true for a container file");
    MCI_CHECK(![missing checkResourceIsReachableAndReturnError:&error] && error != nil, "checkResourceIsReachable is false for a missing file");

    NSDictionary *promised = [file promisedItemResourceValuesForKeys:@[NSURLIsUbiquitousItemKey, NSURLNameKey] error:&error];
    MCI_CHECK([promised[NSURLIsUbiquitousItemKey] isEqual:@YES] && [promised[NSURLNameKey] isEqual:@"values.txt"], "promisedItemResourceValuesForKeys: answers too (%s)", promised.description.UTF8String);
    MCI_CHECK([file getPromisedItemResourceValue:&value forKey:NSURLUbiquitousItemIsUploadedKey error:&error] && [value isEqual:@YES], "getPromisedItemResourceValue: answers too");
}

#pragma mark - NSMetadataQuery

/// a.txt b.md Zed.TXT sub/c.txt Pack.rtfd/inner.rtf .hidden in Documents, Data/cfg.json beside it. Returns <container>/Documents.
static NSURL *BuildTree(NSURL *container) {
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    Write([docs URLByAppendingPathComponent:@"a.txt"], @"hello");
    Write([docs URLByAppendingPathComponent:@"b.md"], @"# md");
    Write([docs URLByAppendingPathComponent:@"Zed.TXT"], @"upper");
    Write([docs URLByAppendingPathComponent:@"sub/c.txt"], @"nested");
    Write([docs URLByAppendingPathComponent:@".hidden"], @"hidden");
    Write([docs URLByAppendingPathComponent:@"Pack.rtfd/inner.rtf"], @"inside a package");
    Write([container URLByAppendingPathComponent:@"Data/cfg.json"], @"{}");
    return docs;
}


static void TestQueryBasics(void) {
    MCI_SECTION("NSMetadataQuery: gathering, attributes, predicates, sorting");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);

    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    query.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:NSMetadataItemFSNameKey ascending:YES selector:@selector(caseInsensitiveCompare:)]];
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(!query.isStarted && !query.isGathering && !query.isStopped && query.resultCount == 0, "fresh query: not started, no results");
    __block BOOL started = NO, gatheringAfterStart = NO, startedAfterStart = NO;
    OnMain(^{
        started = [query startQuery];
        gatheringAfterStart = query.isGathering;
        startedAfterStart = query.isStarted;
    });
    MCI_CHECK(started, "startQuery returns YES");
    MCI_CHECK(startedAfterStart && gatheringAfterStart && !query.isStopped, "started and gathering right after startQuery");
    MCI_CHECK([events countOfName:NSMetadataQueryDidStartGatheringNotification] == 1, "DidStartGathering is posted synchronously");
    __block BOOL startedAgain = YES;
    OnMain(^{ startedAgain = [query startQuery]; });
    MCI_CHECK(!startedAgain, "starting a running query again returns NO");
    MCI_CHECK([events waitForName:NSMetadataQueryDidFinishGatheringNotification count:1 timeout:kWait], "DidFinishGathering arrives");
    NSArray *order = events.names;
    MCI_CHECK([order.firstObject isEqualToString:@"DidStartGatheringNotification"] && [order.lastObject isEqualToString:@"DidFinishGatheringNotification"],
              "notification order is start ... finish: %s", [order componentsJoinedByString:@","].UTF8String);
    BOOL onMain = NO; NSOperationQueue *queue = nil;
    [events lastDeliveryOfName:NSMetadataQueryDidFinishGatheringNotification wasOnMainThread:&onMain currentQueue:&queue];
    MCI_CHECK(onMain, "finish is delivered on the main thread when no operationQueue is set");
    MCI_CHECK(query.isStarted && !query.isGathering && !query.isStopped, "after finish: started, no longer gathering");

    NSArray *results = query.results;
    NSArray *names = [results valueForKey:NSMetadataItemFSNameKey];
    NSArray *expected = @[@"a.txt", @"b.md", @"c.txt", @"Pack.rtfd", @"sub", @"Zed.TXT"];
    MCI_CHECK([names isEqualToArray:expected], "Documents scope lists files and folders, sorted by name: %s", [names componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(![names containsObject:@".hidden"] && ![names containsObject:@"inner.rtf"] && ![names containsObject:@"cfg.json"],
              "hidden files, package contents and files outside Documents are not listed");
    MCI_CHECK(query.resultCount == expected.count, "resultCount == %lu", (unsigned long)expected.count);
    MCI_CHECK([query.results isKindOfClass:NSArray.class] && [query.results.firstObject isKindOfClass:NSMetadataItem.class], "results are NSMetadataItem objects");

    NSMetadataItem *a = [query resultAtIndex:0];
    MCI_CHECK([[query resultAtIndex:0] isEqual:a] && [query indexOfResult:a] == 0, "resultAtIndex: / indexOfResult:");
    MCI_CHECK([[a valueForAttribute:NSMetadataItemFSNameKey] isEqual:@"a.txt"] && [[a valueForAttribute:NSMetadataItemDisplayNameKey] isEqual:@"a.txt"], "FSName and DisplayName");
    NSURL *aURL = [a valueForAttribute:NSMetadataItemURLKey];
    MCI_CHECK([aURL isKindOfClass:NSURL.class] && [aURL.path isEqualToString:[docs.path stringByAppendingPathComponent:@"a.txt"]], "URL attribute: %s", aURL.path.UTF8String);
    MCI_CHECK([[a valueForAttribute:NSMetadataItemPathKey] isEqual:aURL.path], "Path attribute");
    MCI_CHECK([[a valueForAttribute:NSMetadataItemFSSizeKey] isEqual:@5], "FSSize = 5");
    NSDate *changed = [a valueForAttribute:NSMetadataItemFSContentChangeDateKey];
    MCI_CHECK([changed isKindOfClass:NSDate.class] && fabs(changed.timeIntervalSinceNow) < 120, "content change date is recent");
    MCI_CHECK([[a valueForAttribute:NSMetadataItemFSCreationDateKey] isKindOfClass:NSDate.class], "creation date");
    MCI_CHECK([[a valueForAttribute:NSMetadataItemContentTypeKey] isEqual:@"public.plain-text"], "content type: %s", [[a valueForAttribute:NSMetadataItemContentTypeKey] UTF8String]);
    MCI_CHECK([[a valueForAttribute:NSMetadataItemContentTypeTreeKey] containsObject:@"public.text"], "content type tree: %s", [[[a valueForAttribute:NSMetadataItemContentTypeTreeKey] componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK([[a valueForAttribute:NSMetadataItemIsUbiquitousKey] isEqual:@YES], "IsUbiquitous");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemIsUploadedKey] isEqual:@YES] && [[a valueForAttribute:NSMetadataUbiquitousItemIsUploadingKey] isEqual:@NO] &&
              [[a valueForAttribute:NSMetadataUbiquitousItemIsDownloadingKey] isEqual:@NO], "uploaded / not uploading / not downloading");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemDownloadingStatusKey] isEqual:NSMetadataUbiquitousItemDownloadingStatusCurrent], "downloading status current");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemPercentDownloadedKey] doubleValue] == 100 && [[a valueForAttribute:NSMetadataUbiquitousItemPercentUploadedKey] doubleValue] == 100, "percentages 100");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemHasUnresolvedConflictsKey] isEqual:@NO], "no conflicts");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemContainerDisplayNameKey] length] > 0, "container display name");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemDownloadRequestedKey] isEqual:@NO] && [[a valueForAttribute:NSMetadataUbiquitousItemIsExternalDocumentKey] isEqual:@NO], "DownloadRequested / IsExternalDocument = NO");
    MCI_CHECK([[a valueForAttribute:NSMetadataUbiquitousItemURLInLocalContainerKey] isKindOfClass:NSURL.class], "URLInLocalContainer");
    MCI_CHECK([a valueForAttribute:@"kMDItemNotThere"] == nil, "unknown attribute is nil");
    MCI_CHECK([[a valueForKey:NSMetadataItemFSNameKey] isEqual:@"a.txt"], "valueForKey: serves attributes (KVC / sort descriptors)");
    NSDictionary *some = [a valuesForAttributes:@[NSMetadataItemFSNameKey, NSMetadataItemFSSizeKey, @"kMDItemNotThere"]];
    MCI_CHECK(some.count == 2 && [some[NSMetadataItemFSSizeKey] isEqual:@5], "valuesForAttributes:");
    MCI_CHECK([a.attributes containsObject:NSMetadataItemFSNameKey] && a.attributes.count >= 15, "attributes lists the available keys (%lu)", (unsigned long)a.attributes.count);
    MCI_CHECK([[query valueOfAttribute:NSMetadataItemFSNameKey forResultAtIndex:1] isEqual:@"b.md"], "valueOfAttribute:forResultAtIndex:");

    NSMetadataItem *pack = [query resultAtIndex:3];
    MCI_CHECK([[pack valueForAttribute:NSMetadataItemFSNameKey] isEqual:@"Pack.rtfd"] && [[pack valueForAttribute:NSMetadataItemContentTypeKey] isEqual:@"com.apple.rtfd"],
              "package directory is one result with its package type (%s)", [[pack valueForAttribute:NSMetadataItemContentTypeKey] UTF8String]);
    MCI_CHECK([[pack valueForAttribute:NSMetadataItemFSSizeKey] unsignedLongLongValue] == 16, "package size aggregates its contents");
    NSMetadataItem *folder = [query resultAtIndex:4];
    MCI_CHECK([[folder valueForAttribute:NSMetadataItemContentTypeKey] isEqual:@"public.folder"], "folder content type");

    NSMutableArray *enumerated = [NSMutableArray array];
    [query enumerateResultsUsingBlock:^(id result, NSUInteger idx, BOOL *stop) { [enumerated addObject:@(idx)]; if (idx == 2) *stop = YES; }];
    MCI_CHECK([enumerated isEqualToArray:(@[@0, @1, @2])], "enumerateResultsUsingBlock: honours stop");
    NSMutableArray *reversed = [NSMutableArray array];
    [query enumerateResultsWithOptions:NSEnumerationReverse usingBlock:^(id result, NSUInteger idx, BOOL *stop) { [reversed addObject:[result valueForAttribute:NSMetadataItemFSNameKey]]; }];
    MCI_CHECK([reversed.firstObject isEqual:@"Zed.TXT"] && reversed.count == expected.count, "enumerateResultsWithOptions: reverse");
    MCI_CHECK([query.valueLists isKindOfClass:NSDictionary.class] && query.valueLists.count == 0 && query.groupedResults.count == 0, "valueLists / groupedResults are empty");

    StopQuery(query);
    MCI_CHECK(query.isStopped && !query.isGathering, "stopQuery: stopped");
    MCI_CHECK(query.resultCount == expected.count, "results stay readable after stopQuery");
    [events invalidate];
}

static void TestQueryPredicatesAndScopes(void) {
    MCI_SECTION("NSMetadataQuery: predicates, sorting, scopes");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);
    NSArray *documentsScope = @[NSMetadataQueryUbiquitousDocumentsScope];
    NSString *name = NSMetadataItemFSNameKey;

    NSArray *(^namesFor)(NSPredicate *) = ^NSArray *(NSPredicate *predicate) {
        return [[Names(Gather(documentsScope, predicate)) allObjects] sortedArrayUsingSelector:@selector(compare:)];
    };
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K LIKE '*.txt'", name]) isEqualToArray:(@[@"a.txt", @"c.txt"])], "LIKE '*.txt' is case sensitive");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K LIKE[cd] '*.txt'", name]) isEqualToArray:(@[@"Zed.TXT", @"a.txt", @"c.txt"])], "LIKE[cd] ignores case");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K BEGINSWITH 'a'", name]) isEqualToArray:@[@"a.txt"]], "BEGINSWITH");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K == 'b.md'", name]) isEqualToArray:@[@"b.md"]], "== literal");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K == %@", name, @"sub"]) isEqualToArray:@[@"sub"]], "== with a bound argument (folder)");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K IN %@", name, @[@"a.txt", @"zzz"]]) isEqualToArray:@[@"a.txt"]], "IN");
    MCI_CHECK(namesFor([NSPredicate predicateWithFormat:@"TRUEPREDICATE"]).count == 6, "TRUEPREDICATE matches everything");
    MCI_CHECK(namesFor([NSPredicate predicateWithFormat:@"FALSEPREDICATE"]).count == 0, "FALSEPREDICATE matches nothing");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K == 6", NSMetadataItemFSSizeKey]) isEqualToArray:@[@"c.txt"]], "numeric predicate on FSSize");
    MCI_CHECK(namesFor([NSPredicate predicateWithFormat:@"%K > %@", NSMetadataItemFSContentChangeDateKey, [NSDate dateWithTimeIntervalSinceNow:-3600]]).count == 6, "date comparison (newer than an hour ago)");
    MCI_CHECK(namesFor([NSPredicate predicateWithFormat:@"%K < %@", NSMetadataItemFSContentChangeDateKey, [NSDate dateWithTimeIntervalSinceNow:-3600]]).count == 0, "date comparison (older than an hour ago)");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K CONTAINS 'public.text'", NSMetadataItemContentTypeTreeKey]) isEqualToArray:(@[@"Zed.TXT", @"a.txt", @"b.md", @"c.txt"])], "content type tree CONTAINS");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"%K == 'public.folder'", NSMetadataItemContentTypeKey]) isEqualToArray:@[@"sub"]], "content type == public.folder");
    MCI_CHECK([namesFor([NSPredicate predicateWithFormat:@"NOT (%K LIKE '*.txt') AND %K != 'sub' AND %K != 'Pack.rtfd'", name, name, name]) isEqualToArray:(@[@"Zed.TXT", @"b.md"])], "compound NOT/AND");
    MCI_CHECK(namesFor([NSPredicate predicateWithFormat:@"%K == YES", NSMetadataItemIsUbiquitousKey]).count == 6, "IsUbiquitous == YES");
    MCI_CHECK(namesFor([NSPredicate predicateWithFormat:@"%K == 'x'", @"kMDItemNothingLikeThis"]).count == 0, "unknown attribute in a predicate matches nothing");
    NSPredicate *throwing = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) { @throw [NSException exceptionWithName:@"Boom" reason:@"predicate failure" userInfo:nil]; }];
    MCI_CHECK(namesFor(throwing).count == 0, "a predicate that throws is contained, the app survives");

    // Sorting.
    NSPredicate *four = [NSPredicate predicateWithFormat:@"%K IN %@", name, @[@"a.txt", @"b.md", @"Zed.TXT", @"c.txt"]];
    NSMetadataQuery *sorted = MakeQuery(documentsScope, four);
    sorted.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:NSMetadataItemFSSizeKey ascending:YES], [NSSortDescriptor sortDescriptorWithKey:name ascending:NO]];
    QueryEvents *sortedEvents = [[QueryEvents alloc] initWithQuery:sorted];
    MCI_CHECK(StartAndGather(sorted, sortedEvents), "sorted query gathers");
    MCI_CHECK([[sorted.results valueForKey:name] isEqualToArray:(@[@"b.md", @"a.txt", @"Zed.TXT", @"c.txt"])], "sorted by size ascending then name descending: %s", [[[sorted.results valueForKey:name] componentsJoinedByString:@","] UTF8String]);
    OnMain(^{ sorted.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:name ascending:YES selector:@selector(caseInsensitiveCompare:)]]; });
    MCI_CHECK([[sorted.results valueForKey:name] isEqualToArray:(@[@"a.txt", @"b.md", @"c.txt", @"Zed.TXT"])], "changing sortDescriptors re-sorts a running query in place");
    StopQuery(sorted);
    [sortedEvents invalidate];

    // Scopes.
    MCI_CHECK([Names(Gather(@[NSMetadataQueryUbiquitousDataScope], AllFiles())) isEqualToSet:SetOf(@[@"Data", @"cfg.json"])], "data scope: everything outside Documents");
    MCI_CHECK(Gather(@[NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryUbiquitousDataScope], AllFiles()).count == 8, "documents + data scopes are a union without duplicates");
    MCI_CHECK(Gather(@[NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope], AllFiles()).count == 6, "external documents scope behaves like documents");
    MCI_CHECK([Names(Gather(@[[docs URLByAppendingPathComponent:@"sub" isDirectory:YES]], AllFiles())) isEqualToSet:SetOf(@[@"c.txt"])], "an NSURL scope inside a container limits the search");
    MCI_CHECK(Gather(@[docs.path], AllFiles()).count == 6, "a path string scope works too");
    MCI_CHECK(Gather(@[container], AllFiles()).count == 9, "the container URL as scope covers the whole container");

    NSUInteger watchedBefore = WatchedQueryCount ? WatchedQueryCount() : 0;
    NSURL *appDocuments = OutsideURL(@"x").URLByDeletingLastPathComponent;
    NSMetadataQuery *foreign = MakeQuery(@[appDocuments], AllFiles());
    QueryEvents *foreignEvents = [[QueryEvents alloc] initWithQuery:foreign];
    __block BOOL foreignStarted = NO;
    OnMain(^{ foreignStarted = [foreign startQuery]; });
    [foreignEvents waitForName:NSMetadataQueryDidFinishGatheringNotification count:1 timeout:2];
    MCI_CHECK(foreignStarted, "a query without a ubiquitous scope starts through the system implementation");
    MCI_CHECK(foreign.resultCount == 0, "...and the system answers it (no results outside iCloud on iOS)");
    MCI_CHECK(!WatchedQueryCount || WatchedQueryCount() == watchedBefore, "...without being watched by us");
    StopQuery(foreign);
    [foreignEvents invalidate];

    NSArray *mixed = Gather(@[NSMetadataQueryUbiquitousDocumentsScope, appDocuments], AllFiles());
    MCI_CHECK(mixed.count == 6, "mixed ubiquitous and foreign scopes: the ubiquitous part is served (%lu)", (unsigned long)mixed.count);

    __block BOOL nilStarted = YES;
    NSMetadataQuery *noPredicate = MakeQuery(documentsScope, nil);
    OnMain(^{ nilStarted = [noPredicate startQuery]; });
    MCI_CHECK(!nilStarted, "startQuery without a predicate fails");
}

static void TestQueryLiveUpdates(void) {
    MCI_SECTION("NSMetadataQuery: live updates");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);
    NSUInteger watchedBefore = WatchedQueryCount ? WatchedQueryCount() : 0;

    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events) && query.resultCount == 6, "initial gathering found 6 results");
    MCI_CHECK(!WatchedQueryCount || WatchedQueryCount() == watchedBefore + 1, "the running query is watched");

    [events reset];
    Write([docs URLByAppendingPathComponent:@"new.txt"], @"fresh");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "DidUpdate after a file was added");
    NSDictionary *info = [events lastUserInfoForName:NSMetadataQueryDidUpdateNotification];
    MCI_CHECK([Names(info[NSMetadataQueryUpdateAddedItemsKey]) isEqualToSet:SetOf(@[@"new.txt"])] && info[NSMetadataQueryUpdateChangedItemsKey] == nil && info[NSMetadataQueryUpdateRemovedItemsKey] == nil,
              "added items = new.txt only: %s", info.description.UTF8String);
    MCI_CHECK(query.resultCount == 7 && [query.results containsObject:[info[NSMetadataQueryUpdateAddedItemsKey] firstObject]], "results now contain the added item");

    [events reset];
    Write([docs URLByAppendingPathComponent:@"a.txt"], @"hello, world");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "DidUpdate after a file changed");
    info = [events lastUserInfoForName:NSMetadataQueryDidUpdateNotification];
    NSMetadataItem *changed = [info[NSMetadataQueryUpdateChangedItemsKey] firstObject];
    MCI_CHECK([Names(info[NSMetadataQueryUpdateChangedItemsKey]) isEqualToSet:SetOf(@[@"a.txt"])] && info[NSMetadataQueryUpdateAddedItemsKey] == nil, "changed items = a.txt only");
    MCI_CHECK([[changed valueForAttribute:NSMetadataItemFSSizeKey] isEqual:@12] && [query.results containsObject:changed], "the changed item carries the new size and replaced the old one");

    [events reset];
    NSMetadataItem *bItem = nil;
    for (NSMetadataItem *item in query.results) if ([[item valueForAttribute:NSMetadataItemFSNameKey] isEqual:@"b.md"]) bItem = item;
    [FM() removeItemAtURL:[docs URLByAppendingPathComponent:@"b.md"] error:nil];
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "DidUpdate after a file was removed");
    info = [events lastUserInfoForName:NSMetadataQueryDidUpdateNotification];
    MCI_CHECK([[info[NSMetadataQueryUpdateRemovedItemsKey] firstObject] isEqual:bItem] && query.resultCount == 6, "removed item is the one that was reported before");

    [events reset];
    NSURL *moveIn = OutsideURL(@"incoming.txt");
    Write(moveIn, @"moving in");
    NSError *error = nil;
    MCI_CHECK([FM() setUbiquitous:YES itemAtURL:moveIn destinationURL:[docs URLByAppendingPathComponent:@"incoming.txt"] error:&error], "setUbiquitous into Documents");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait] && [Names([events lastUserInfoForName:NSMetadataQueryDidUpdateNotification][NSMetadataQueryUpdateAddedItemsKey]) containsObject:@"incoming.txt"],
              "an item moved into iCloud shows up as added");

    // A change deep inside a package counts as a change of the package.
    [events reset];
    Write([docs URLByAppendingPathComponent:@"Pack.rtfd/inner.rtf"], @"rewritten inside the package, longer");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait] &&
              [Names([events lastUserInfoForName:NSMetadataQueryDidUpdateNotification][NSMetadataQueryUpdateChangedItemsKey]) isEqualToSet:SetOf(@[@"Pack.rtfd"])],
              "editing a file inside a package reports the package as changed");

    // New folder with a file: both show up, whichever polls they land in.
    Write([docs URLByAppendingPathComponent:@"fresh/deep/leaf.txt"], @"leaf");
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return [SetOf(@[@"fresh", @"deep", @"leaf.txt"]) isSubsetOfSet:Names(query.results)]; }), "a new nested folder and its file are discovered");

    // Non-matching files never show up.
    NSMetadataQuery *textOnly = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K LIKE '*.txt'", NSMetadataItemFSNameKey]);
    QueryEvents *textEvents = [[QueryEvents alloc] initWithQuery:textOnly];
    MCI_CHECK(StartAndGather(textOnly, textEvents), "second query gathers");
    NSUInteger textCount = textOnly.resultCount;
    Write([docs URLByAppendingPathComponent:@"ignored.bin"], @"bin");
    Write([docs URLByAppendingPathComponent:@"wanted.txt"], @"txt");
    MCI_CHECK([textEvents waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "second query is updated");
    MCI_CHECK(textOnly.resultCount == textCount + 1 && ![Names(textOnly.results) containsObject:@"ignored.bin"], "only the matching new file was added");
    StopQuery(textOnly);
    [textEvents invalidate];

    // disableUpdates / enableUpdates.
    [events reset];
    OnMain(^{ [query disableUpdates]; });
    NSUInteger frozenCount = query.resultCount;
    Write([docs URLByAppendingPathComponent:@"held.txt"], @"held");
    MCI_CHECK(![events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:2.5], "no DidUpdate while updates are disabled");
    MCI_CHECK(query.resultCount == frozenCount, "results are frozen while updates are disabled");
    OnMain(^{ [query enableUpdates]; });
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait] && [Names([events lastUserInfoForName:NSMetadataQueryDidUpdateNotification][NSMetadataQueryUpdateAddedItemsKey]) containsObject:@"held.txt"],
              "enableUpdates delivers what was held back");

    // stopQuery tears the watcher down.
    StopQuery(query);
    MCI_CHECK(query.isStopped, "stopped");
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:kWait];
    while (WatchedQueryCount && WatchedQueryCount() > watchedBefore && deadline.timeIntervalSinceNow > 0) Spin(0.05);
    MCI_CHECK(!WatchedQueryCount || WatchedQueryCount() == watchedBefore, "stopQuery removed the query from the watcher");
    [events reset];
    Write([docs URLByAppendingPathComponent:@"after-stop.txt"], @"late");
    MCI_CHECK(![events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:2.2], "no updates after stopQuery");

    __block BOOL restarted = NO;
    OnMain(^{ restarted = [query startQuery]; });
    MCI_CHECK(restarted, "a stopped query can be started again");
    MCI_CHECK([events waitForName:NSMetadataQueryDidFinishGatheringNotification count:1 timeout:kWait] && [Names(query.results) containsObject:@"after-stop.txt"], "the restarted query sees the current tree");
    MCI_CHECK(query.isStarted && !query.isStopped && !query.isGathering, "flags after restart");
    StopQuery(query);
    [events invalidate];
}

@interface ResultsObserver : NSObject
@property NSUInteger changes;
@end
@implementation ResultsObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    @synchronized (self) { self.changes++; }
}
@end

static void TestQueryConfigurationAndLifetime(void) {
    MCI_SECTION("NSMetadataQuery: reconfiguration, operation queue, KVO, lifetime");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    BuildTree(container);

    // Changing the predicate or scopes of a running query restarts it.
    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K LIKE '*.txt'", NSMetadataItemFSNameKey]);
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events) && [Names(query.results) isEqualToSet:SetOf(@[@"a.txt", @"c.txt"])], "initial predicate");
    [events reset];
    OnMain(^{ query.predicate = [NSPredicate predicateWithFormat:@"%K LIKE '*.md'", NSMetadataItemFSNameKey]; });
    MCI_CHECK([events waitForName:NSMetadataQueryDidFinishGatheringNotification count:1 timeout:kWait], "new predicate restarts the query");
    MCI_CHECK([events countOfName:NSMetadataQueryDidStartGatheringNotification] == 1 && [Names(query.results) isEqualToSet:SetOf(@[@"b.md"])], "restart posted DidStart again and the results follow the predicate");
    [events reset];
    OnMain(^{ query.searchScopes = @[NSMetadataQueryUbiquitousDataScope]; query.predicate = [NSPredicate predicateWithFormat:@"%K LIKE 'cfg*'", NSMetadataItemFSNameKey]; });
    MCI_CHECK([events waitForName:NSMetadataQueryDidFinishGatheringNotification count:1 timeout:kWait], "new scopes restart the query");
    MCI_CHECK([Names(query.results) isEqualToSet:SetOf(@[@"cfg.json"])], "results follow the new scopes");
    StopQuery(query);
    [events invalidate];

    // Notifications go to the operation queue when there is one.
    NSOperationQueue *opQueue = [NSOperationQueue new];
    opQueue.name = @"ics.test.metadata";
    NSMetadataQuery *queued = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    queued.operationQueue = opQueue;
    QueryEvents *queuedEvents = [[QueryEvents alloc] initWithQuery:queued];
    MCI_CHECK(StartAndGather(queued, queuedEvents), "query with an operationQueue gathers");
    BOOL onMain = YES; NSOperationQueue *deliveredOn = nil;
    [queuedEvents lastDeliveryOfName:NSMetadataQueryDidFinishGatheringNotification wasOnMainThread:&onMain currentQueue:&deliveredOn];
    MCI_CHECK(!onMain && deliveredOn == opQueue, "DidFinishGathering is delivered on the operationQueue");
    Write([[ContainerURL() URLByAppendingPathComponent:@"Documents"] URLByAppendingPathComponent:@"queued.txt"], @"q");
    MCI_CHECK([queuedEvents waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "DidUpdate arrives");
    [queuedEvents lastDeliveryOfName:NSMetadataQueryDidUpdateNotification wasOnMainThread:&onMain currentQueue:&deliveredOn];
    MCI_CHECK(!onMain && deliveredOn == opQueue, "DidUpdate is delivered on the operationQueue");
    StopQuery(queued);
    [queuedEvents invalidate];

    // KVO on results.
    ResultsObserver *observer = [ResultsObserver new];
    NSMetadataQuery *observed = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    QueryEvents *observedEvents = [[QueryEvents alloc] initWithQuery:observed];
    [observed addObserver:observer forKeyPath:@"results" options:NSKeyValueObservingOptionNew context:NULL];
    MCI_CHECK(StartAndGather(observed, observedEvents), "observed query gathers");
    MCI_CHECK(observer.changes >= 2, "KVO observers of `results` are notified (%lu notifications)", (unsigned long)observer.changes);
    StopQuery(observed);
    [observed removeObserver:observer forKeyPath:@"results"];
    [observedEvents invalidate];

    // A query that is dropped without stopQuery does not stay behind.
    if (WatchedQueryCount) {
        NSUInteger baseline = WatchedQueryCount();
        @autoreleasepool {
            NSMetadataQuery *dropped = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
            QueryEvents *droppedEvents = [[QueryEvents alloc] initWithQuery:dropped];
            StartAndGather(dropped, droppedEvents);
            MCI_CHECK(WatchedQueryCount() == baseline + 1, "running query is watched");
            [droppedEvents invalidate];
        }
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:kWait];
        while (WatchedQueryCount() > baseline && deadline.timeIntervalSinceNow > 0) Spin(0.05);
        MCI_CHECK(WatchedQueryCount() == baseline, "a released query is no longer watched (no retain cycle)");
    }
}

#pragma mark - Coordination and documents

@interface TestPresenter : NSObject <NSFilePresenter>
@property (nonatomic) NSURL *url;
@property (nonatomic) dispatch_semaphore_t seen;
@end
@implementation TestPresenter
- (NSURL *)presentedItemURL { return self.url; }
- (NSOperationQueue *)presentedItemOperationQueue { return NSOperationQueue.mainQueue; }
- (void)presentedSubitemDidAppearAtURL:(NSURL *)url { dispatch_semaphore_signal(self.seen); }
- (void)presentedSubitemDidChangeAtURL:(NSURL *)url { dispatch_semaphore_signal(self.seen); }
@end

@interface TestDocument : UIDocument
@property (nonatomic, copy) NSData *payload;
@end
@implementation TestDocument
- (id)contentsForType:(NSString *)typeName error:(NSError **)outError { return self.payload ?: [NSData data]; }
- (BOOL)loadFromContents:(id)contents ofType:(NSString *)typeName error:(NSError **)outError { self.payload = contents; return YES; }
@end

static void TestCoordinationAndDocuments(void) {
    MCI_SECTION("NSFileCoordinator / NSFilePresenter / UIDocument / plain IO inside a container");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];

    NSURL *coordinated = [docs URLByAppendingPathComponent:@"coordinated.txt"];
    NSError *error = nil;
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    __block BOOL wrote = NO;
    [coordinator coordinateWritingItemAtURL:coordinated options:0 error:&error byAccessor:^(NSURL *newURL) {
        wrote = [@"coordinated" writeToURL:newURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }];
    MCI_CHECK(wrote && !error, "coordinated write succeeds (%s)", error.description.UTF8String);
    __block NSString *readBack = nil;
    [coordinator coordinateReadingItemAtURL:coordinated options:0 error:&error byAccessor:^(NSURL *newURL) { readBack = Read(newURL); }];
    MCI_CHECK([readBack isEqualToString:@"coordinated"], "coordinated read returns the data");

    TestPresenter *presenter = [TestPresenter new];
    presenter.url = docs;
    presenter.seen = dispatch_semaphore_create(0);
    [NSFileCoordinator addFilePresenter:presenter];
    NSFileCoordinator *writer = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [writer coordinateWritingItemAtURL:[docs URLByAppendingPathComponent:@"presented.txt"] options:0 error:&error byAccessor:^(NSURL *newURL) {
        [@"p" writeToURL:newURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }];
    MCI_CHECK(MCIWait(presenter.seen, kWait), "a presenter of the Documents folder hears about a coordinated write");
    [NSFileCoordinator removeFilePresenter:presenter];

    NSURL *documentURL = [docs URLByAppendingPathComponent:@"doc.bin"];
    NSData *payload = [@"UIDocument payload" dataUsingEncoding:NSUTF8StringEncoding];
    __block BOOL saved = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    OnMain(^{
        TestDocument *document = [[TestDocument alloc] initWithFileURL:documentURL];
        document.payload = payload;
        [document saveToURL:documentURL forSaveOperation:UIDocumentSaveForCreating completionHandler:^(BOOL success) {
            saved = success;
            [document closeWithCompletionHandler:^(BOOL closed) { dispatch_semaphore_signal(done); }];   // a saved document keeps presenting its file until closed
        }];
    });
    MCIWait(done, kWait);
    MCI_CHECK(saved && [FM() fileExistsAtPath:documentURL.path], "UIDocument saves into the container");
    __block NSData *loaded = nil;
    __block BOOL opened = NO;
    __block TestDocument *openDocument = nil;
    OnMain(^{
        openDocument = [[TestDocument alloc] initWithFileURL:documentURL];
        [openDocument openWithCompletionHandler:^(BOOL success) { opened = success; loaded = openDocument.payload; dispatch_semaphore_signal(done); }];
    });
    MCIWait(done, kWait);
    MCI_CHECK(opened && [loaded isEqualToData:payload], "UIDocument opens it again with identical contents");
    MCI_CHECK([FM() isUbiquitousItemAtURL:documentURL], "...and the document is reported as ubiquitous");

    // An open UIDocument presents its file. Since iOS 17.4 eviction fails for presenters without
    // -accommodatePresentedItemEvictionWithCompletionHandler: - whether UIDocument has it is up to the OS.
    BOOL documentAccommodates = [UIDocument instancesRespondToSelector:NSSelectorFromString(@"accommodatePresentedItemEvictionWithCompletionHandler:")];
    NSError *evictError = nil;
    MCI_CHECK([FM() evictUbiquitousItemAtURL:documentURL error:&evictError] == documentAccommodates, "evicting the file of an open UIDocument %s, as UIDocument %s the eviction callback (%s)",
              documentAccommodates ? "works" : "fails", documentAccommodates ? "implements" : "lacks", evictError.description.UTF8String);
    OnMain(^{ [openDocument closeWithCompletionHandler:^(BOOL success) { dispatch_semaphore_signal(done); }]; });
    MCIWait(done, kWait);
    MCI_CHECK([FM() evictUbiquitousItemAtURL:documentURL error:&evictError], "once the document is closed the file can be evicted");
    [FM() startDownloadingUbiquitousItemAtURL:documentURL error:nil];

    NSURL *plain = [docs URLByAppendingPathComponent:@"plain/deep/file.dat"];
    NSData *bytes = [NSData dataWithBytes:"\x00\x01\x02\xff" length:4];
    [FM() createDirectoryAtURL:plain.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    MCI_CHECK([bytes writeToURL:plain options:NSDataWritingAtomic error:nil] && [[NSData dataWithContentsOfURL:plain] isEqualToData:bytes], "plain NSData IO");
    NSURL *copy = [docs URLByAppendingPathComponent:@"copy.dat"];
    MCI_CHECK([FM() copyItemAtURL:plain toURL:copy error:nil] && [FM() moveItemAtURL:copy toURL:[docs URLByAppendingPathComponent:@"moved.dat"] error:nil] &&
              [FM() removeItemAtURL:[docs URLByAppendingPathComponent:@"moved.dat"] error:nil], "copy / move / remove");
    NSArray *listing = [FM() contentsOfDirectoryAtPath:docs.path error:nil];
    MCI_CHECK([listing containsObject:@"plain"] && [listing containsObject:@"doc.bin"], "directory listing");
}

#include "QueryFeatureTests.inc"
#include "SyncTests.inc"

#pragma mark - Hot path

static void BenchmarkHotPaths(void) {
    MCI_SECTION("hot path cost (informational)");
    NSURL *file = OutsideURL(@"bench.txt");
    Write(file, @"x");
    const int iterations = 50000;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    id value = nil;
    for (int i = 0; i < iterations; i++) [file getResourceValue:&value forKey:NSURLIsDirectoryKey error:NULL];
    double getUs = (CFAbsoluteTimeGetCurrent() - start) / iterations * 1e6;
    NSArray *keys = @[NSURLNameKey, NSURLFileSizeKey];
    start = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < iterations; i++) [file resourceValuesForKeys:keys error:NULL];
    double valuesUs = (CFAbsoluteTimeGetCurrent() - start) / iterations * 1e6;
    printf("  INFO  non-ubiquity getResourceValue: %.2f us/call, resourceValuesForKeys: %.2f us/call\n", getUs, valuesUs);
    [FM() removeItemAtURL:file error:nil];
}

#pragma mark - Entry point

void MCIRunTests(void) {
    WatchedQueryCount = dlsym(RTLD_DEFAULT, "MCIUbiquityWatchedQueryCount");
    __block NSUInteger identityChanges = 0;
    id identityObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSUbiquityIdentityDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { identityChanges++; }];

    TestIdentityAndContainer();
    TestFileManagerCalls();
    TestResourceValues();
    TestQueryBasics();
    TestQueryPredicatesAndScopes();
    TestQueryLiveUpdates();
    TestQueryConfigurationAndLifetime();
    TestCoordinationAndDocuments();
    TestQueryDelegate();
    TestQuerySearchItems();
    TestQueryValueListsAndGroups();
    TestQueryBatchingInterval();
    TestQueryExceptions();
    TestQueryScale();
    TestEvictionAndDownload();
    TestEvictionAndPresenters();
    TestSyncControls();
    TestFileVersions();
    TestCoordinationOptions();
    TestContainerIdentifiers();
    TestDocumentBrowser();
    MCI_SECTION("Swift callers");
    MCIRunSwiftUbiquityTests();
    BenchmarkHotPaths();

    MCI_SECTION("notifications that must never fire");
    MCI_CHECK(identityChanges == 0, "NSUbiquityIdentityDidChangeNotification was not posted");
    [NSNotificationCenter.defaultCenter removeObserver:identityObserver];
}
