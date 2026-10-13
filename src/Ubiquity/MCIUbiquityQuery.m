#import "MCIUbiquityQuery.h"
#import "MCIUbiquity.h"
#import "MCIUbiquityInternal.h"
#import "MCIUbiquityIndex.h"
#import "MCIMetadataItem.h"
#import "MCIQueryResults.h"
#import "MCICommon.h"
#import <objc/runtime.h>

/// The poll never waits longer than NSMetadataQuery's default batching interval, and never spins faster than this.
static const NSTimeInterval kMCIMaxPollInterval = 1.0;
static const NSTimeInterval kMCIMinPollInterval = 0.1;

// Present on the system class but not in the public header (the URL-only twin of searchItems).
@interface NSMetadataQuery (MCIPrivate)
- (NSArray *)searchItemURLs;
@end

#pragma mark - Query configuration

/// The file system path a searchItems / searchItemURLs element stands for.
static NSString *MCIPathOfSearchItem(id item) {
    if ([item isKindOfClass:NSURL.class]) return [item isFileURL] ? [item path] : nil;
    if ([item isKindOfClass:NSString.class]) return [item hasPrefix:@"/"] ? item : nil;
    if ([item isKindOfClass:NSMetadataItem.class]) {
        id path = [item valueForAttribute:NSMetadataItemPathKey];
        if ([path isKindOfClass:NSString.class]) return path;
        id url = [item valueForAttribute:NSMetadataItemURLKey];
        return [url isKindOfClass:NSURL.class] ? [url path] : nil;
    }
    return nil;
}

/// Immutable snapshot of what a query asks for, taken when it starts.
@interface MCIQueryConfig : NSObject
@property (nonatomic, readonly, nullable) NSPredicate *predicate;
@property (nonatomic, readonly) NSArray<NSSortDescriptor *> *sortDescriptors;
/// Relative paths (below the Ubiquity root) of the search items that lie inside a container. When there are
/// any, the query searches exactly those items and its scopes no longer matter.
@property (nonatomic, readonly) NSSet<NSString *> *itemPaths;
/// nil when neither the scopes nor the search items of the query point into the emulated containers.
- (nullable instancetype)initForQuery:(NSMetadataQuery *)query;
- (MCIQueryConfig *)configWithSortDescriptors:(NSArray<NSSortDescriptor *> *)sortDescriptors;
- (BOOL)includesEntry:(MCIUbiquityEntry *)entry;
@end

@implementation MCIQueryConfig {
    BOOL _documents;
    BOOL _data;
    NSArray<NSString *> *_pathPrefixes;   // relative to the Ubiquity root, "" = everything
}

- (instancetype)initForQuery:(NSMetadataQuery *)query {
    if ((self = [super init])) {
        NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
        for (id scope in query.searchScopes) {
            NSString *path = nil;
            if ([scope isKindOfClass:NSString.class]) {
                if ([scope isEqualToString:NSMetadataQueryUbiquitousDocumentsScope] ||
                    [scope isEqualToString:NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]) {
                    _documents = YES;
                } else if ([scope isEqualToString:NSMetadataQueryUbiquitousDataScope]) {
                    _data = YES;
                } else if ([scope hasPrefix:@"/"]) {
                    path = scope;
                }
            } else if ([scope isKindOfClass:NSURL.class] && [scope isFileURL]) {
                path = [scope path];
            }
            NSString *relative = path ? MCIUbiquityRelativePath(path) : nil;
            if (relative) [prefixes addObject:relative.length ? [relative stringByAppendingString:@"/"] : @""];
        }
        NSMutableArray *searchItems = [NSMutableArray arrayWithArray:query.searchItems ?: @[]];
        if ([query respondsToSelector:@selector(searchItemURLs)]) [searchItems addObjectsFromArray:query.searchItemURLs ?: @[]];
        NSMutableSet<NSString *> *itemPaths = [NSMutableSet set];
        for (id item in searchItems) {
            NSString *path = MCIPathOfSearchItem(item);
            NSString *relative = path ? MCIUbiquityRelativePath(path) : nil;
            if (relative.length) [itemPaths addObject:relative];
        }
        if (!_documents && !_data && !prefixes.count && !itemPaths.count) return nil;
        _pathPrefixes = prefixes;
        _itemPaths = itemPaths;
        _predicate = query.predicate;
        _sortDescriptors = query.sortDescriptors ?: @[];
    }
    return self;
}

- (MCIQueryConfig *)configWithSortDescriptors:(NSArray<NSSortDescriptor *> *)sortDescriptors {
    MCIQueryConfig *copy = [[MCIQueryConfig alloc] init];
    copy->_documents = _documents;
    copy->_data = _data;
    copy->_pathPrefixes = _pathPrefixes;
    copy->_itemPaths = _itemPaths;
    copy->_predicate = _predicate;
    copy->_sortDescriptors = sortDescriptors ?: @[];
    return copy;
}

- (BOOL)includesEntry:(MCIUbiquityEntry *)entry {
    if (_itemPaths.count) return [_itemPaths containsObject:entry.relativePath];
    NSString *inner = entry.innerPath;
    BOOL inDocuments = [inner hasPrefix:@"Documents/"];
    if (_documents && inDocuments) return YES;
    // The Documents folder itself is plumbing, not a result of the data scope.
    if (_data && !inDocuments && ![inner isEqualToString:@"Documents"]) return YES;
    for (NSString *prefix in _pathPrefixes) {
        if (!prefix.length || [entry.relativePath hasPrefix:prefix]) return YES;
    }
    return NO;
}

@end

/// What the last evaluation concluded about one file; reused while the file is unchanged.
@interface MCIEvaluationRecord : NSObject
@property (nonatomic, readonly) MCIUbiquityEntry *entry;
@property (nonatomic, readonly, nullable) MCIMetadataItem *item;   // nil: the predicate rejected it
@end

@implementation MCIEvaluationRecord
- (instancetype)initWithEntry:(MCIUbiquityEntry *)entry item:(MCIMetadataItem *)item {
    if ((self = [super init])) { _entry = entry; _item = item; }
    return self;
}
@end

#pragma mark - Evaluation queue and live watcher

static dispatch_queue_t MCIQueryQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.mastericloud.metadataquery", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

@interface MCIMetadataQueryState ()
- (void)refreshForSignature:(uint64_t)signature;
- (void)deliverPendingItems;
/// notificationBatchingInterval of the query, never negative.
- (NSTimeInterval)batchingInterval;
@end

// All of these are only touched on MCIQueryQueue(). The table is weak: a dropped query takes its state with it.
static NSHashTable<MCIMetadataQueryState *> *gWatched;
static dispatch_source_t gTimer;
static NSTimeInterval gPollInterval;

/// A query that wants updates every 0.2s needs the tree scanned at least that often.
static NSTimeInterval MCIDesiredPollInterval(NSArray<MCIMetadataQueryState *> *states) {
    NSTimeInterval interval = kMCIMaxPollInterval;
    for (MCIMetadataQueryState *state in states) interval = MIN(interval, state.batchingInterval);
    return MAX(interval, kMCIMinPollInterval);
}

static void MCIArmTimer(NSTimeInterval interval) {
    gPollInterval = interval;
    uint64_t nanoseconds = (uint64_t)(interval * NSEC_PER_SEC);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, nanoseconds), nanoseconds, nanoseconds / 10);
}

static void MCIWatcherTick(void) {
    NSArray<MCIMetadataQueryState *> *states = gWatched.allObjects;
    if (!states.count) {
        if (gTimer) dispatch_source_cancel(gTimer);
        gTimer = nil;
        return;
    }
    NSTimeInterval interval = MCIDesiredPollInterval(states);
    if (interval != gPollInterval) MCIArmTimer(interval);
    uint64_t signature = MCIUbiquityScanSignature();
    for (MCIMetadataQueryState *state in states) [state refreshForSignature:signature];
}

static void MCIWatcherAdd(MCIMetadataQueryState *state) {
    if (!gWatched) gWatched = [NSHashTable weakObjectsHashTable];
    [gWatched addObject:state];
    if (gTimer) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, MCIQueryQueue());
    MCIArmTimer(MCIDesiredPollInterval(gWatched.allObjects));
    dispatch_source_set_event_handler(gTimer, ^{ MCIWatcherTick(); });
    dispatch_resume(gTimer);
}

static void MCIWatcherRemove(MCIMetadataQueryState *state) {
    [gWatched removeObject:state];
    if (!gWatched.allObjects.count && gTimer) {
        dispatch_source_cancel(gTimer);
        gTimer = nil;
    }
}

void MCIUbiquityNotifyChanged(void) {
    dispatch_async(MCIQueryQueue(), ^{ if (gTimer) MCIWatcherTick(); });
}

NSUInteger MCIUbiquityWatchedQueryCount(void) {
    __block NSUInteger count = 0;
    dispatch_sync(MCIQueryQueue(), ^{ count = gWatched.allObjects.count; });
    return count;
}

#pragma mark - Query state

typedef NS_ENUM(NSInteger, MCIQueryPhase) {
    MCIQueryPhaseIdle,
    MCIQueryPhaseGathering,
    MCIQueryPhaseLive,
    MCIQueryPhaseStopped,
};

static const void *kStateKey = &kStateKey;

static NSString *MCIItemPath(MCIMetadataItem *item) {
    return item.values[NSMetadataItemPathKey];
}

/// `failureLogged` keeps a predicate that fails for every file from flooding the log (once per evaluation pass).
static BOOL MCIPredicateMatches(NSPredicate *predicate, NSDictionary<NSString *, id> *attributes, BOOL *failureLogged) {
    @try {
        return [predicate evaluateWithObject:attributes];
    } @catch (NSException *exception) {
        // The system rejects predicates it cannot run; one that blows up here must not take the app down.
        if (!*failureLogged) MCILog(@"NSMetadataQuery predicate %@ failed: %@", predicate, exception);
        *failureLogged = YES;
        return NO;
    }
}

/// The system raises for an index past the results; so do we, with the same text.
static void MCIRaiseIndexOutOfBounds(NSString *className, NSString *selector, NSUInteger index, NSUInteger count) {
    [NSException raise:NSInvalidArgumentException format:@"*** -[%@ %@]: index (%lu) out of bounds (%lu)", className, selector,
     (unsigned long)index, (unsigned long)count];
}

@implementation MCIMetadataQueryState {
    __weak NSMetadataQuery *_query;

    // Guarded by @synchronized(self).
    MCIQueryPhase _phase;
    MCIQueryConfig *_config;
    NSArray<MCIMetadataItem *> *_items;
    NSArray<MCIMetadataItem *> *_pendingItems;   // newest results that arrived while updates were held back
    NSInteger _disableCount;
    NSUInteger _run;                             // bumped on start/stop/restart so stale work can recognise itself
    CFAbsoluteTime _lastUpdate;                  // when results were last published to the app (batching)
    BOOL _throttleScheduled;
    NSMapTable<MCIMetadataItem *, id> *_replacements;   // item -> the delegate's replacement object

    // Only touched on MCIQueryQueue().
    NSMutableDictionary<NSString *, MCIEvaluationRecord *> *_evaluated;
    NSUInteger _evaluatedRun;                    // the run `_evaluated` belongs to
    uint64_t _lastSignature;
}

#pragma mark Lookup

+ (instancetype)existingStateForQuery:(NSMetadataQuery *)query {
    return objc_getAssociatedObject(query, kStateKey);
}

+ (instancetype)stateToServeQuery:(NSMetadataQuery *)query {
    MCIMetadataQueryState *state = [self existingStateForQuery:query];
    if (![[MCIQueryConfig alloc] initForQuery:query]) {
        if (state) {
            [state stop];
            objc_setAssociatedObject(query, kStateKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
        return nil;
    }
    if (!state) {
        state = [[MCIMetadataQueryState alloc] init];
        state->_query = query;
        state->_replacements = [NSMapTable strongToStrongObjectsMapTable];
        objc_setAssociatedObject(query, kStateKey, state, OBJC_ASSOCIATION_RETAIN);
    }
    return state;
}

#pragma mark Flags

- (BOOL)isStarted { @synchronized (self) { return _phase != MCIQueryPhaseIdle; } }
- (BOOL)isGathering { @synchronized (self) { return _phase == MCIQueryPhaseGathering; } }
- (BOOL)isStopped { @synchronized (self) { return _phase == MCIQueryPhaseStopped; } }

- (NSTimeInterval)batchingInterval {
    NSMetadataQuery *query = _query;
    return query ? MAX(query.notificationBatchingInterval, 0) : kMCIMaxPollInterval;
}

#pragma mark Delegate

/// The object the query hands out for `item`: the delegate's replacement (asked once, then remembered), else the item.
- (id)publicObjectForItem:(MCIMetadataItem *)item {
    NSMetadataQuery *query = _query;
    id<NSMetadataQueryDelegate> delegate = query.delegate;
    if (![delegate respondsToSelector:@selector(metadataQuery:replacementObjectForResultObject:)]) return item;
    @synchronized (self) {
        id cached = [_replacements objectForKey:item];
        if (cached) return cached;
    }
    id replacement = [delegate metadataQuery:query replacementObjectForResultObject:item] ?: item;
    @synchronized (self) {
        id raced = [_replacements objectForKey:item];
        if (raced) return raced;
        [_replacements setObject:replacement forKey:item];
    }
    return replacement;
}

- (NSArray *)publicArrayForItems:(NSArray<MCIMetadataItem *> *)items {
    if (![_query.delegate respondsToSelector:@selector(metadataQuery:replacementObjectForResultObject:)]) return items;
    NSMutableArray *objects = [NSMutableArray arrayWithCapacity:items.count];
    for (MCIMetadataItem *item in items) [objects addObject:[self publicObjectForItem:item]];
    return objects;
}

/// metadataQuery:replacementValueForAttribute:value: as a block (identity without a delegate).
- (MCIValueReplacer)valueReplacer {
    NSMetadataQuery *query = _query;
    id<NSMetadataQueryDelegate> delegate = query.delegate;
    if (![delegate respondsToSelector:@selector(metadataQuery:replacementValueForAttribute:value:)]) {
        return ^id(NSString *attribute, id value) { return value; };
    }
    return ^id(NSString *attribute, id value) {
        return [delegate metadataQuery:query replacementValueForAttribute:attribute value:value] ?: value;
    };
}

- (void)delegateChanged {
    @synchronized (self) { [_replacements removeAllObjects]; }
}

#pragma mark Results

- (NSArray *)currentItems {
    @synchronized (self) { return _items ?: @[]; }
}

- (NSArray *)results { return [self publicArrayForItems:self.currentItems]; }
- (NSUInteger)resultCount { return self.currentItems.count; }

- (id)resultAtIndex:(NSUInteger)index {
    NSArray *items = self.currentItems;
    if (index >= items.count) MCIRaiseIndexOutOfBounds(@"NSMetadataQuery", @"resultAtIndex:", index, items.count);
    return [self publicObjectForItem:items[index]];
}

- (NSUInteger)indexOfResult:(id)result {
    NSArray *items = self.currentItems;
    NSUInteger index = [items indexOfObjectIdenticalTo:result];
    if (index != NSNotFound) return index;
    // A delegate's replacement object stands for its item.
    for (NSUInteger i = 0; i < items.count; i++) {
        if ([self publicObjectForItem:items[i]] == result) return i;
    }
    return NSNotFound;
}

- (id)valueOfAttribute:(NSString *)attribute forResultAtIndex:(NSUInteger)index {
    NSArray *items = self.currentItems;
    if (index >= items.count) MCIRaiseIndexOutOfBounds(@"NSMetadataQuery", @"valueOfAttribute:forResultAtIndex:", index, items.count);
    id value = [(MCIMetadataItem *)items[index] valueForAttribute:attribute];
    return value ? self.valueReplacer(attribute, value) : nil;
}

- (void)enumerateResultsWithOptions:(NSEnumerationOptions)options usingBlock:(void (NS_NOESCAPE ^)(id, NSUInteger, BOOL *))block {
    // Like the system: updates are held back while the caller walks the results.
    NSArray *snapshot = self.results;
    [self disableUpdates];
    [snapshot enumerateObjectsWithOptions:options usingBlock:block];
    [self enableUpdates];
}

- (NSDictionary *)valueLists {
    return MCIBuildValueLists(self.currentItems, _query.valueListAttributes ?: @[], self.valueReplacer);
}

- (NSArray *)groupedResults {
    return MCIBuildResultGroups(self.currentItems, _query.groupingAttributes ?: @[], ^id(NSMetadataItem *item) {
        return [self publicObjectForItem:(MCIMetadataItem *)item];
    }, self.valueReplacer);
}

#pragma mark Notifications

- (void)postNotification:(NSNotificationName)name userInfo:(NSDictionary *)userInfo {
    NSMetadataQuery *query = _query;
    if (query) [NSNotificationCenter.defaultCenter postNotificationName:name object:query userInfo:userInfo];
}

/// Everything after the synchronous DidStartGathering is delivered on the operation queue, else the main queue.
- (void)deliver:(dispatch_block_t)block {
    NSOperationQueue *queue = _query.operationQueue;
    if (queue) {
        [queue addOperationWithBlock:block];
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

/// Swaps the published results, keeping KVO observers of the result properties informed.
- (void)publishItems:(NSArray<MCIMetadataItem *> *)items {
    NSMetadataQuery *query = _query;
    NSArray<NSString *> *keys = @[@"results", @"resultCount", @"valueLists", @"groupedResults"];
    for (NSString *key in keys) [query willChangeValueForKey:key];
    @synchronized (self) {
        _items = items;
        // Replacement objects of results that are gone are not needed any more.
        NSSet *current = [NSSet setWithArray:items];
        for (MCIMetadataItem *item in [_replacements.keyEnumerator allObjects]) {
            if (![current containsObject:item]) [_replacements removeObjectForKey:item];
        }
    }
    for (NSString *key in keys.reverseObjectEnumerator) [query didChangeValueForKey:key];
}

#pragma mark Lifecycle

- (BOOL)start {
    MCIQueryConfig *config = [[MCIQueryConfig alloc] initForQuery:_query];
    NSUInteger run;
    @synchronized (self) {
        if (_phase == MCIQueryPhaseGathering || _phase == MCIQueryPhaseLive) return NO;
        if (!config.predicate) return NO;
        _config = config;
        run = [self beginRunLocked];
    }
    [self publishItems:@[]];
    [self postNotification:NSMetadataQueryDidStartGatheringNotification userInfo:nil];
    [self scheduleGatherForRun:run config:config];
    return YES;
}

- (NSUInteger)beginRunLocked {
    _phase = MCIQueryPhaseGathering;
    _pendingItems = nil;
    _disableCount = 0;
    return ++_run;
}

- (void)stop {
    @synchronized (self) {
        if (_phase != MCIQueryPhaseGathering && _phase != MCIQueryPhaseLive) return;
        _phase = MCIQueryPhaseStopped;
        _pendingItems = nil;
        _run++;
    }
    dispatch_async(MCIQueryQueue(), ^{ MCIWatcherRemove(self); });
}

- (void)queryConfigurationChanged {
    MCIQueryConfig *config = [[MCIQueryConfig alloc] initForQuery:_query];
    NSUInteger run;
    @synchronized (self) {
        if (_phase != MCIQueryPhaseGathering && _phase != MCIQueryPhaseLive) return;
        if (config.predicate) {
            _config = config;
            run = [self beginRunLocked];
        } else {
            run = 0;
        }
    }
    if (!run) {
        [self stop];
        return;
    }
    // The system discards the results and starts over; so do we.
    [self publishItems:@[]];
    [self postNotification:NSMetadataQueryDidStartGatheringNotification userInfo:nil];
    [self scheduleGatherForRun:run config:config];
}

- (void)sortDescriptorsChanged {
    NSMetadataQuery *query = _query;
    NSArray<NSSortDescriptor *> *descriptors = query.sortDescriptors;
    NSArray<MCIMetadataItem *> *sorted;
    @synchronized (self) {
        if (!_config) return;
        _config = [_config configWithSortDescriptors:descriptors];
        sorted = descriptors.count ? [_items sortedArrayUsingDescriptors:descriptors] : _items;
    }
    if (sorted) [self publishItems:sorted];
}

- (void)disableUpdates {
    @synchronized (self) { _disableCount++; }
}

- (void)enableUpdates {
    @synchronized (self) {
        if (_disableCount > 0) _disableCount--;
    }
    [self deliverPendingItems];
}

/// Hands results that were held back (updates disabled, batching interval, gathering not announced yet) to the delivery queue.
- (void)deliverPendingItems {
    NSArray<MCIMetadataItem *> *pending = nil;
    NSUInteger run;
    @synchronized (self) {
        if (_disableCount == 0 && _phase == MCIQueryPhaseLive) {
            pending = _pendingItems;
            _pendingItems = nil;
        }
        run = _run;
    }
    if (pending) [self deliver:^{ [self applyLiveItems:pending run:run bypassBatching:NO]; }];
}

#pragma mark Gathering and live updates

- (void)scheduleGatherForRun:(NSUInteger)run config:(MCIQueryConfig *)config {
    dispatch_async(MCIQueryQueue(), ^{
        MCIWatcherAdd(self);
        uint64_t signature;
        NSArray<MCIUbiquityEntry *> *entries = MCIUbiquityScanEntries(&signature);
        self->_lastSignature = signature;
        self->_evaluatedRun = run;
        self->_evaluated = [NSMutableDictionary dictionaryWithCapacity:entries.count];
        NSArray<MCIMetadataItem *> *items = [self evaluateEntries:entries config:config];
        [self deliver:^{ [self finishGatheringWithItems:items run:run]; }];
    });
}

/// Applies the predicate and sort order. Files that did not change since the previous pass keep their item.
- (NSArray<MCIMetadataItem *> *)evaluateEntries:(NSArray<MCIUbiquityEntry *> *)entries config:(MCIQueryConfig *)config {
    NSMutableDictionary<NSString *, MCIUbiquityEntry *> *byPath = [NSMutableDictionary dictionaryWithCapacity:entries.count];
    for (MCIUbiquityEntry *entry in entries) byPath[entry.path] = entry;
    // Search items can be things scans skip (hidden files, files inside packages).
    NSString *root = MCIUbiquityRootURL().path;
    for (NSString *relative in config.itemPaths) {
        NSString *path = [root stringByAppendingPathComponent:relative];
        if (byPath[path]) continue;
        MCIUbiquityEntry *entry = MCIUbiquityEntryForPath(path);
        if (entry) byPath[path] = entry;
    }
    NSArray<NSString *> *paths = [byPath.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSMutableDictionary<NSString *, MCIEvaluationRecord *> *evaluated = [NSMutableDictionary dictionaryWithCapacity:paths.count];
    NSMutableArray<MCIMetadataItem *> *matches = [NSMutableArray array];
    BOOL failureLogged = NO;
    for (NSString *path in paths) {
        MCIUbiquityEntry *entry = byPath[path];
        if (![config includesEntry:entry]) continue;
        MCIEvaluationRecord *record = _evaluated[entry.path];
        if (!record || ![record.entry hasSameStateAs:entry]) {
            NSDictionary<NSString *, id> *attributes = MCIUbiquityMetadataAttributes(entry);
            MCIMetadataItem *item = MCIPredicateMatches(config.predicate, attributes, &failureLogged) ? [MCIMetadataItem itemWithAttributes:attributes] : nil;
            record = [[MCIEvaluationRecord alloc] initWithEntry:entry item:item];
        }
        evaluated[entry.path] = record;
        if (record.item) [matches addObject:record.item];
    }
    _evaluated = evaluated;
    return config.sortDescriptors.count ? [matches sortedArrayUsingDescriptors:config.sortDescriptors] : matches;
}

- (void)finishGatheringWithItems:(NSArray<MCIMetadataItem *> *)items run:(NSUInteger)run {
    @synchronized (self) {
        if (run != _run || _phase != MCIQueryPhaseGathering) return;
    }
    [self publicArrayForItems:items];   // asks the delegate for replacements here, on the delivery queue
    [self publishItems:items];
    if (items.count) [self postNotification:NSMetadataQueryGatheringProgressNotification userInfo:nil];
    @synchronized (self) {
        if (run != _run) return;   // stopped from a progress observer
        _phase = MCIQueryPhaseLive;
        _lastUpdate = CFAbsoluteTimeGetCurrent();
    }
    [self postNotification:NSMetadataQueryDidFinishGatheringNotification userInfo:nil];
    [self deliverPendingItems];
}

/// Called on MCIQueryQueue() by the poll timer with the current signature of the whole tree.
- (void)refreshForSignature:(uint64_t)signature {
    MCIQueryConfig *config;
    NSUInteger run;
    @synchronized (self) {
        if (_phase != MCIQueryPhaseGathering && _phase != MCIQueryPhaseLive) return;
        config = _config;
        run = _run;
    }
    // A poll that fires before this run's initial gathering has finished has nothing to compare against.
    if (signature == _lastSignature || _evaluatedRun != run) return;
    NSArray<MCIUbiquityEntry *> *entries = MCIUbiquityScanEntries(&signature);
    _lastSignature = signature;
    NSArray<MCIMetadataItem *> *items = [self evaluateEntries:entries config:config];
    [self deliver:^{ [self applyLiveItems:items run:run bypassBatching:NO]; }];
}

/// Publishes new results and announces the difference. Changes are batched like the system does: at most
/// one DidUpdate per notificationBatchingInterval, carrying everything that changed meanwhile.
- (void)applyLiveItems:(NSArray<MCIMetadataItem *> *)items run:(NSUInteger)run bypassBatching:(BOOL)bypassBatching {
    NSArray<MCIMetadataItem *> *previous;
    @synchronized (self) {
        if (run != _run || (_phase != MCIQueryPhaseLive && _phase != MCIQueryPhaseGathering)) return;
        // Held back until updates are enabled again / the initial gathering has been announced.
        if (_disableCount > 0 || _phase == MCIQueryPhaseGathering) {
            _pendingItems = items;
            return;
        }
        NSTimeInterval wait = _lastUpdate + self.batchingInterval - CFAbsoluteTimeGetCurrent();
        if (!bypassBatching && wait > 0) {
            _pendingItems = items;
            if (!_throttleScheduled) {
                _throttleScheduled = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    NSArray<MCIMetadataItem *> *latest;
                    @synchronized (self) {
                        self->_throttleScheduled = NO;
                        latest = self->_pendingItems;
                        self->_pendingItems = nil;
                    }
                    if (latest) [self deliver:^{ [self applyLiveItems:latest run:run bypassBatching:YES]; }];
                });
            }
            return;
        }
        _lastUpdate = CFAbsoluteTimeGetCurrent();
        previous = _items ?: @[];
    }
    NSMutableDictionary<NSString *, MCIMetadataItem *> *before = [NSMutableDictionary dictionaryWithCapacity:previous.count];
    for (MCIMetadataItem *item in previous) before[MCIItemPath(item)] = item;
    NSMutableDictionary<NSString *, MCIMetadataItem *> *after = [NSMutableDictionary dictionaryWithCapacity:items.count];
    for (MCIMetadataItem *item in items) after[MCIItemPath(item)] = item;

    NSMutableArray<MCIMetadataItem *> *added = [NSMutableArray array], *changed = [NSMutableArray array], *removed = [NSMutableArray array];
    for (MCIMetadataItem *item in items) {
        MCIMetadataItem *old = before[MCIItemPath(item)];
        if (!old) [added addObject:item]; else if (old != item) [changed addObject:item];
    }
    for (MCIMetadataItem *item in previous) {
        if (!after[MCIItemPath(item)]) [removed addObject:item];
    }
    // Replacements are made (and the removed ones looked up) before publishing forgets the old results.
    NSArray *addedObjects = [self publicArrayForItems:added], *changedObjects = [self publicArrayForItems:changed];
    NSArray *removedObjects = [self publicArrayForItems:removed];
    [self publicArrayForItems:items];
    [self publishItems:items];
    if (!added.count && !changed.count && !removed.count) return;

    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    if (added.count) userInfo[NSMetadataQueryUpdateAddedItemsKey] = addedObjects;
    if (changed.count) userInfo[NSMetadataQueryUpdateChangedItemsKey] = changedObjects;
    if (removed.count) userInfo[NSMetadataQueryUpdateRemovedItemsKey] = removedObjects;
    [self postNotification:NSMetadataQueryDidUpdateNotification userInfo:userInfo];
}

@end
