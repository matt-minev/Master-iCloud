#import "MCIUbiquitySync.h"
#import "MCIUbiquityInternal.h"
#import "MCIUbiquityIndex.h"
#import "MCICommon.h"
#import <objc/message.h>
#import <sys/stat.h>

/// How long an item reports "downloading" after startDownloadingUbiquitousItemAtURL: and "uploading" after a
/// resume that had local changes to send.
static const NSTimeInterval kMCIDownloadDuration = 0.6;
static const NSTimeInterval kMCIUploadDuration = 0.6;
// Spelled out: the constants are iOS 26+ and a NULL weak symbol on the 14.0 deployment target.
static NSString *const kMCIIsSyncPausedKey = @"NSURLUbiquitousItemIsSyncPausedKey";

static dispatch_queue_t MCISyncQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.mastericloud.ubiquity.sync", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

#pragma mark - Records

/// What is known about one item. An eviction only lasts while the item's content is the content that was
/// evicted: writing it again downloads it, like touching a dataless file. While sync is paused the content at the
/// time of the last upload is remembered, so later writes show up as changes that were not uploaded.
@interface MCISyncRecord : NSObject
@property (nonatomic) BOOL evicted, downloading, paused, uploading;
@property (nonatomic) struct timespec modified;            // content of the eviction
@property (nonatomic) unsigned long long size;
@property (nonatomic) struct timespec uploadedModified;    // content as of the last upload (only meaningful while paused)
@property (nonatomic) unsigned long long uploadedSize;
@end

static BOOL MCISameContent(struct timespec modifiedA, unsigned long long sizeA, struct timespec modifiedB, unsigned long long sizeB) {
    return sizeA == sizeB && modifiedA.tv_sec == modifiedB.tv_sec && modifiedA.tv_nsec == modifiedB.tv_nsec;
}

@implementation MCISyncRecord
- (BOOL)matchesModified:(struct timespec)modified size:(unsigned long long)size {
    return MCISameContent(_modified, _size, modified, size);
}
- (BOOL)hasChangesSinceUploadModified:(struct timespec)modified size:(unsigned long long)size {
    return !MCISameContent(_uploadedModified, _uploadedSize, modified, size);
}
@end

static NSObject *gLock;
static NSMutableDictionary<NSString *, MCISyncRecord *> *gRecords;   // key: path relative to the Ubiquity root
static volatile NSUInteger gRecordCount;                             // lets the common "nothing evicted" case skip the lock
static uint64_t gVersion;

/// The directory is only created when there is something to save.
static NSURL *MCIStateFileURL(BOOL create) {
    return [MCISubdirectoryURL(@"UbiquityState", create) URLByAppendingPathComponent:@"state.plist"];
}

/// Call with gLock held.
static void MCIPersistLocked(void) {
    NSMutableDictionary *evicted = [NSMutableDictionary dictionary];
    NSMutableDictionary *paused = [NSMutableDictionary dictionary];
    [gRecords enumerateKeysAndObjectsUsingBlock:^(NSString *relative, MCISyncRecord *record, BOOL *stop) {
        if (record.evicted) evicted[relative] = @[@(record.modified.tv_sec), @(record.modified.tv_nsec), @(record.size)];
        if (record.paused) paused[relative] = @[@(record.uploadedModified.tv_sec), @(record.uploadedModified.tv_nsec), @(record.uploadedSize)];
    }];
    NSDictionary *state = @{@"Evicted": evicted, @"Paused": paused};
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:state format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    NSError *error = nil;
    if (!data || ![data writeToURL:MCIStateFileURL(YES) options:NSDataWritingAtomic error:&error]) MCILog(@"Ubiquity: could not save sync state: %@", error);
}

/// Loads what earlier launches left behind (evicted items stay evicted, paused items stay paused: the
/// system documents that pausing survives the app).
static void MCIEnsureLoaded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLock = [NSObject new];
        gRecords = [NSMutableDictionary dictionary];
        NSDictionary *state = [NSDictionary dictionaryWithContentsOfURL:MCIStateFileURL(NO)];
        [state[@"Evicted"] enumerateKeysAndObjectsUsingBlock:^(NSString *relative, NSArray<NSNumber *> *signature, BOOL *stop) {
            if (![signature isKindOfClass:NSArray.class] || signature.count != 3) return;
            MCISyncRecord *record = [MCISyncRecord new];
            record.evicted = YES;
            record.modified = (struct timespec){ signature[0].longValue, signature[1].longValue };
            record.size = signature[2].unsignedLongLongValue;
            gRecords[relative] = record;
        }];
        [state[@"Paused"] enumerateKeysAndObjectsUsingBlock:^(NSString *relative, NSArray<NSNumber *> *signature, BOOL *stop) {
            if (![signature isKindOfClass:NSArray.class] || signature.count != 3) return;
            MCISyncRecord *record = gRecords[relative] ?: [MCISyncRecord new];
            record.paused = YES;
            record.uploadedModified = (struct timespec){ signature[0].longValue, signature[1].longValue };
            record.uploadedSize = signature[2].unsignedLongLongValue;
            gRecords[relative] = record;
        }];
        gRecordCount = gRecords.count;
    });
}

/// Call with gLock held after changing records.
static void MCIRecordsChangedLocked(void) {
    gVersion++;
    gRecordCount = gRecords.count;
    MCIPersistLocked();
}

MCIUbiquitySyncFlags MCIUbiquitySyncFlagsForItem(NSString *relativePath, struct timespec modified, unsigned long long size) {
    MCIEnsureLoaded();
    if (!gRecordCount) return 0;
    @synchronized (gLock) {
        MCISyncRecord *record = gRecords[relativePath];
        if (!record) return 0;
        if (record.evicted && ![record matchesModified:modified size:size]) {
            record.evicted = NO;
            record.downloading = NO;
            if (!record.paused && !record.uploading) [gRecords removeObjectForKey:relativePath];
            MCIRecordsChangedLocked();
        }
        MCIUbiquitySyncFlags flags = 0;
        if (record.evicted) flags |= MCIUbiquitySyncEvicted;
        if (record.evicted && record.downloading) flags |= MCIUbiquitySyncDownloading;
        if (record.paused) flags |= MCIUbiquitySyncPaused;
        if (record.paused && [record hasChangesSinceUploadModified:modified size:size]) flags |= MCIUbiquitySyncPendingUpload;
        if (record.uploading) flags |= MCIUbiquitySyncUploading;
        return flags;
    }
}

MCIUbiquitySyncFlags MCIUbiquitySyncFlagsForURL(NSURL *url) {
    MCIEnsureLoaded();
    if (!gRecordCount || !MCIUbiquityURLIsInsideContainer(url)) return 0;
    return (MCIUbiquitySyncFlags)MCIUbiquityEntryForPath(url.path).syncFlags;
}

uint64_t MCIUbiquitySyncVersion(void) {
    MCIEnsureLoaded();
    @synchronized (gLock) { return gVersion; }
}

#pragma mark - Helpers

/// The items a request on `url` concerns: the item itself, or for a plain folder (or a whole container)
/// every file below it.
static NSArray<MCIUbiquityEntry *> *MCIAffectedEntries(NSURL *url) {
    MCIUbiquityEntry *entry = MCIUbiquityEntryForPath(url.path);
    if (entry && (!entry.isDirectory || entry.isPackage)) return @[entry];
    NSString *relative = MCIUbiquityRelativePath(url.path);
    if (!relative.length) return @[];
    NSString *prefix = [relative stringByAppendingString:@"/"];
    NSMutableArray<MCIUbiquityEntry *> *entries = [NSMutableArray array];
    for (MCIUbiquityEntry *candidate in MCIUbiquityScanEntries(NULL)) {
        if ([candidate.relativePath hasPrefix:prefix] && (!candidate.isDirectory || candidate.isPackage)) [entries addObject:candidate];
    }
    return entries;
}

/// Tells presenters of `url` (in this process or others) that ubiquity attributes changed.
static void MCINotifyAttributesChanged(NSURL *url, NSSet<NSString *> *keys) {
    dispatch_async(MCISyncQueue(), ^{
        [[[NSFileCoordinator alloc] initWithFilePresenter:nil] itemAtURL:url didChangeUbiquityAttributes:keys];
    });
    MCIUbiquityNotifyChanged();
}

static NSSet<NSString *> *MCIDownloadAttributeKeys(void) {
    return [NSSet setWithObjects:NSURLUbiquitousItemDownloadingStatusKey, NSURLUbiquitousItemIsDownloadingKey, NSURLUbiquitousItemDownloadRequestedKey, nil];
}

static NSSet<NSString *> *MCIUploadAttributeKeys(void) {
    return [NSSet setWithObjects:kMCIIsSyncPausedKey, NSURLUbiquitousItemIsUploadedKey, NSURLUbiquitousItemIsUploadingKey, nil];
}

static NSError *MCIFeatureUnsupportedError(NSURL *url, NSString *reason) {
    return [NSError errorWithDomain:NSCocoaErrorDomain code:NSFeatureUnsupportedError
                           userInfo:@{NSURLErrorKey: url, NSDebugDescriptionErrorKey: reason}];
}

void MCIUbiquityForgetItem(NSURL *url) {
    MCIEnsureLoaded();
    NSString *relative = MCIUbiquityRelativePath(url.path);
    if (!relative.length) return;
    NSString *prefix = [relative stringByAppendingString:@"/"];
    @synchronized (gLock) {
        NSArray<NSString *> *stale = [gRecords.allKeys filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *key, id bindings) {
            return [key isEqualToString:relative] || [key hasPrefix:prefix];
        }]];
        if (!stale.count) return;
        [gRecords removeObjectsForKeys:stale];
        MCIRecordsChangedLocked();
    }
}

#pragma mark - Eviction and downloading

/// The file presenters of this process that would lose what they present: those of the item and, for a
/// folder, of everything below it.
static NSArray<id<NSFilePresenter>> *MCIPresentersAffectedBy(NSURL *url) {
    NSString *path = url.path, *prefix = [path stringByAppendingString:@"/"];
    NSMutableArray<id<NSFilePresenter>> *presenters = [NSMutableArray array];
    for (id<NSFilePresenter> presenter in NSFileCoordinator.filePresenters) {
        NSString *presented = presenter.presentedItemURL.path;
        if ([presented isEqualToString:path] || [presented hasPrefix:prefix]) [presenters addObject:presenter];
    }
    return presenters;
}

/// iOS 17.4 asks presenters to make way before an item is evicted (-accommodatePresentedItemEvictionWithCompletionHandler:);
/// "if this method is not implemented, eviction will fail", and an error from the presenter stops it. Returns
/// the error evictUbiquitousItemAtURL:error: reports, nil to go ahead. The system converts such failures to
/// NSFileWriteUnknownError with the cause underneath.
static NSError *MCIAskPresentersToAccommodateEviction(NSURL *url) {
    SEL accommodate = NSSelectorFromString(@"accommodatePresentedItemEvictionWithCompletionHandler:");
    for (id<NSFilePresenter> presenter in MCIPresentersAffectedBy(url)) {
        NSError *cause = nil;
        if (![presenter respondsToSelector:accommodate]) {
            cause = [NSError errorWithDomain:NSPOSIXErrorDomain code:EBUSY userInfo:nil];
        } else {
            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            __block NSError *reported = nil;
            void (^completion)(NSError *) = ^(NSError *error) { reported = error; dispatch_semaphore_signal(semaphore); };
            void (^invoke)(void) = ^{ ((void (*)(id, SEL, void (^)(NSError *)))objc_msgSend)(presenter, accommodate, completion); };
            NSOperationQueue *queue = presenter.presentedItemOperationQueue;
            // The caller blocks until the presenter is done, so a presenter living on the thread that called us is run right here.
            if (queue == NSOperationQueue.currentQueue || (queue == NSOperationQueue.mainQueue && NSThread.isMainThread)) invoke();
            else [queue addOperationWithBlock:invoke];
            if (dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) != 0) cause = [NSError errorWithDomain:NSPOSIXErrorDomain code:ETIMEDOUT userInfo:nil];
            else cause = reported;
        }
        if (cause) return [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:@{NSUnderlyingErrorKey: cause, NSURLErrorKey: url}];
    }
    return nil;
}

BOOL MCIUbiquityEvictItem(NSURL *url, NSError **error) {
    MCIEnsureLoaded();
    if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
        if (error) *error = MCIUbiquityMissingItemError(url);
        return NO;
    }
    NSError *presenterError = MCIAskPresentersToAccommodateEviction(url);
    if (presenterError) {
        if (error) *error = presenterError;
        return NO;
    }
    NSArray<MCIUbiquityEntry *> *entries = MCIAffectedEntries(url);
    @synchronized (gLock) {
        for (MCIUbiquityEntry *entry in entries) {
            MCISyncRecord *record = gRecords[entry.relativePath] ?: [MCISyncRecord new];
            record.evicted = YES;
            record.downloading = NO;
            record.modified = entry.modified;
            record.size = entry.size;
            gRecords[entry.relativePath] = record;
        }
        if (entries.count) MCIRecordsChangedLocked();
    }
    if (entries.count) MCINotifyAttributesChanged(url, MCIDownloadAttributeKeys());
    return YES;
}

BOOL MCIUbiquityStartDownloadingItem(NSURL *url, NSError **error) {
    MCIEnsureLoaded();
    if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
        if (error) *error = MCIUbiquityMissingItemError(url);
        return NO;
    }
    NSArray<MCIUbiquityEntry *> *entries = MCIAffectedEntries(url);
    NSMutableArray<NSString *> *downloading = [NSMutableArray array];
    @synchronized (gLock) {
        for (MCIUbiquityEntry *entry in entries) {
            MCISyncRecord *record = gRecords[entry.relativePath];
            if (!record.evicted || record.downloading) continue;
            record.downloading = YES;
            [downloading addObject:entry.relativePath];
        }
        if (downloading.count) MCIRecordsChangedLocked();
    }
    if (!downloading.count) return YES;   // already local: nothing to fetch
    MCINotifyAttributesChanged(url, MCIDownloadAttributeKeys());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kMCIDownloadDuration * NSEC_PER_SEC)), MCISyncQueue(), ^{
        @synchronized (gLock) {
            for (NSString *relative in downloading) {
                MCISyncRecord *record = gRecords[relative];
                if (!record.downloading) continue;
                record.evicted = NO;
                record.downloading = NO;
                if (!record.paused && !record.uploading) [gRecords removeObjectForKey:relative];
            }
            MCIRecordsChangedLocked();
        }
        MCINotifyAttributesChanged(url, MCIDownloadAttributeKeys());
    });
    return YES;
}

#pragma mark - iOS 26 sync controls

NSUInteger MCIUbiquitySupportedSyncControls(NSURL *url) {
    MCIUbiquityEntry *entry = MCIUbiquityEntryForPath(url.path);
    if (!entry || (entry.isDirectory && !entry.isPackage)) return 0;
    return 1 << 0 | 1 << 1;   // NSFileManagerSupportedSyncControlsPauseSync | ...FailUploadOnConflict
}

void MCIUbiquityPauseSync(NSURL *url, void (^completion)(NSError *)) {
    MCIEnsureLoaded();
    dispatch_async(MCISyncQueue(), ^{
        MCIUbiquityEntry *entry = MCIUbiquityEntryForPath(url.path);
        if (!entry) { completion(MCIUbiquityMissingItemError(url)); return; }
        if (entry.isDirectory && !entry.isPackage) {
            completion(MCIFeatureUnsupportedError(url, @"Sync can't be paused on a directory that is not a package."));
            return;
        }
        BOOL changed = NO;
        @synchronized (gLock) {
            MCISyncRecord *record = gRecords[entry.relativePath] ?: [MCISyncRecord new];
            if (!record.paused) {   // a second pause reports success without doing anything
                record.paused = YES;
                record.uploadedModified = entry.modified;   // everything up to now is on the server
                record.uploadedSize = entry.size;
                gRecords[entry.relativePath] = record;
                MCIRecordsChangedLocked();
                changed = YES;
            }
        }
        if (changed) MCINotifyAttributesChanged(url, [NSSet setWithObject:kMCIIsSyncPausedKey]);
        completion(nil);
    });
}

void MCIUbiquityResumeSync(NSURL *url, void (^completion)(NSError *)) {
    MCIEnsureLoaded();
    dispatch_async(MCISyncQueue(), ^{
        MCIUbiquityEntry *entry = MCIUbiquityEntryForPath(url.path);
        if (!entry) { completion(MCIUbiquityMissingItemError(url)); return; }
        BOOL paused = NO, hasLocalChanges = NO;
        @synchronized (gLock) {
            MCISyncRecord *record = gRecords[entry.relativePath];
            paused = record.paused;
            if (paused) {
                // Resuming sends what changed meanwhile; that takes a moment, during which the item is "uploading".
                hasLocalChanges = [record hasChangesSinceUploadModified:entry.modified size:entry.size];
                record.paused = NO;
                record.uploading = hasLocalChanges;
                if (!record.evicted && !record.uploading) [gRecords removeObjectForKey:entry.relativePath];
                MCIRecordsChangedLocked();
            }
        }
        if (!paused) { completion(MCIFeatureUnsupportedError(url, @"Sync is not paused.")); return; }
        MCINotifyAttributesChanged(url, MCIUploadAttributeKeys());
        if (hasLocalChanges) {
            NSString *relative = entry.relativePath;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kMCIUploadDuration * NSEC_PER_SEC)), MCISyncQueue(), ^{
                @synchronized (gLock) {
                    MCISyncRecord *record = gRecords[relative];
                    record.uploading = NO;
                    if (!record.evicted && !record.paused) [gRecords removeObjectForKey:relative];
                    MCIRecordsChangedLocked();
                }
                MCINotifyAttributesChanged(url, MCIUploadAttributeKeys());
            });
        }
        completion(nil);
    });
}

void MCIUbiquityFetchLatestRemoteVersion(NSURL *url, void (^completion)(id version, NSError *error)) {
    dispatch_async(MCISyncQueue(), ^{
        if (!MCIUbiquityEntryForPath(url.path)) { completion(nil, MCIUbiquityMissingItemError(url)); return; }
        // Nothing newer can exist on a server that is not there: the caller receives the current version.
        NSFileVersion *version = [NSFileVersion currentVersionOfItemAtURL:url];
        completion(version, version ? nil : MCIFeatureUnsupportedError(url, @"No current version of the item."));
    });
}

void MCIUbiquityUploadLocalVersion(NSURL *url, void (^completion)(id version, NSError *error)) {
    MCIEnsureLoaded();
    dispatch_async(MCISyncQueue(), ^{
        MCIUbiquityEntry *entry = MCIUbiquityEntryForPath(url.path);
        if (!entry) { completion(nil, MCIUbiquityMissingItemError(url)); return; }
        BOOL paused, hadChanges = NO;
        @synchronized (gLock) {
            MCISyncRecord *record = gRecords[entry.relativePath];
            paused = record.paused;
            if (paused) {   // the server now has this version; the item stays paused
                hadChanges = [record hasChangesSinceUploadModified:entry.modified size:entry.size];
                record.uploadedModified = entry.modified;
                record.uploadedSize = entry.size;
                if (hadChanges) MCIRecordsChangedLocked();
            }
        }
        if (!paused) { completion(nil, MCIFeatureUnsupportedError(url, @"Sync is not paused.")); return; }
        if (hadChanges) MCINotifyAttributesChanged(url, MCIUploadAttributeKeys());
        NSFileVersion *version = [NSFileVersion currentVersionOfItemAtURL:url];
        completion(version, version ? nil : MCIFeatureUnsupportedError(url, @"No current version of the item."));
    });
}
