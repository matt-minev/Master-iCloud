#import "MCIKeyValueStore.h"
#import "MCICommon.h"
#import <sys/stat.h>

/// Writes are coalesced for this long, so a burst of setters costs one file write.
static const NSTimeInterval kMCIFlushDelay = 0.2;
/// How often the plist is compared with what this process last read or wrote, to notice other writers.
static const NSTimeInterval kMCIExternalPollInterval = 0.5;
static NSString *const kMCIDefaultStoreIdentifier = @"default";

// Limits of the system store (SyncedDefaults: -[SYDRemotePreferencesSource maximumKeyCount] and friends).
static const NSUInteger kMCIMaximumKeyCount = 1024;
static const NSUInteger kMCIMaximumKeyLength = 128;          // UTF-16 code units
static const NSUInteger kMCIMaximumKeyUTF8Length = 189;      // bytes
static const NSUInteger kMCIMaximumValueBytes = 1024 * 1024; // per value, and for all values together

/// File writes and external-change checks run here, one at a time, so an older snapshot can never overwrite
/// a newer one and a check never sees half of a write.
static dispatch_queue_t MCIKeyValueQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.mastericloud.keyvalue", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

/// DidChangeExternally is delivered from a private queue of its own, like the system store does.
static dispatch_queue_t MCIKeyValueCallbackQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.mastericloud.keyvalue.callback", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

/// Immutable deep copy of `value` when it is a property-list type NSUbiquitousKeyValueStore accepts, else nil.
static id MCIStorableValue(id value) {
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] ||
        [value isKindOfClass:NSData.class] || [value isKindOfClass:NSDate.class]) {
        return [value copy];
    }
    if (([value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class]) &&
        [NSPropertyListSerialization propertyList:value isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        return CFBridgingRelease(CFPropertyListCreateDeepCopy(kCFAllocatorDefault, (__bridge CFPropertyListRef)value, kCFPropertyListImmutable));
    }
    return nil;
}

/// The size the quota counts: the length of the value serialised as a binary property list.
static NSUInteger MCIPlistLength(id value) {
    return [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL].length;
}

/// The system store raises for keys over the limits (before it looks at the value) and ignores empty keys.
static void MCIRaiseIfKeyTooLong(NSString *key) {
    if (key.length > kMCIMaximumKeyLength) {
        [NSException raise:NSInvalidArgumentException format:@"NSUbiquitousKeyValueStore key '%@' is longer than the maximum allowed UTF-16 code units of (%ld)",
         key, (long)kMCIMaximumKeyLength];
    }
    if ([key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > kMCIMaximumKeyUTF8Length) {
        [NSException raise:NSInvalidArgumentException format:@"NSUbiquitousKeyValueStore key '%@' is larger than the maximum allowed UTF-8 code units of (%ld)",
         key, (long)kMCIMaximumKeyUTF8Length];
    }
}

#pragma mark - File signature

/// What identifies the state of the plist on disk (a replace by another process changes the inode, an
/// in-place edit changes size or modification time).
typedef struct {
    BOOL exists;
    ino_t inode;
    off_t size;
    struct timespec modified;
} MCIFileSignature;

static MCIFileSignature MCISignatureOfFile(NSURL *url) {
    MCIFileSignature signature = {0};
    struct stat info;
    if (stat(url.fileSystemRepresentation, &info) == 0) {
        signature.exists = YES;
        signature.inode = info.st_ino;
        signature.size = info.st_size;
        signature.modified = info.st_mtimespec;
    }
    return signature;
}

static BOOL MCISignaturesEqual(MCIFileSignature a, MCIFileSignature b) {
    if (a.exists != b.exists) return NO;
    return !a.exists || (a.inode == b.inode && a.size == b.size && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec);
}

#pragma mark - Store

/// The replacement store. Instances are created with MCIAllocRaw: the system's initialisers connect to the
/// iCloud daemon, which an app without the entitlement cannot reach.
@interface MCIKeyValueStore : NSUbiquitousKeyValueStore
- (void)setUpWithIdentifier:(NSString *)identifier;
- (void)reset;
- (void)checkForExternalChange;
@end

@implementation MCIKeyValueStore {
    NSString *_identifier;
    // All below guarded by @synchronized(self).
    NSMutableDictionary<NSString *, id> *_values;   // nil until first use
    NSDictionary<NSString *, id> *_base;            // what the file held when it was last read or written
    NSMutableDictionary<NSString *, NSNumber *> *_sizes;   // quota size of every value
    NSUInteger _totalBytes;
    MCIFileSignature _signature;                    // of the file as it was at `_base`
    BOOL _dirty;
    BOOL _flushScheduled;
}

- (void)setUpWithIdentifier:(NSString *)identifier {
    _identifier = [identifier copy];
}

#pragma mark Persistence

- (NSURL *)fileURL {
    NSURL *directory = MCISubdirectoryURL(@"KeyValueStore", YES);
    return [directory URLByAppendingPathComponent:[MCIEscapedPathComponent(_identifier) stringByAppendingString:@".plist"]];
}

/// Reads the plist. A missing file is an empty store; an unreadable one is nil (and logged).
- (NSDictionary<NSString *, id> *)readFileWithSignature:(MCIFileSignature *)signature {
    NSURL *url = self.fileURL;
    *signature = MCISignatureOfFile(url);
    if (!signature->exists) return @{};
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    id plist = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&error] : nil;
    if (![plist isKindOfClass:NSDictionary.class]) {
        MCILog(@"KeyValueStore '%@': ignoring unreadable file: %@", _identifier, error);
        return nil;
    }
    return plist;
}

/// Replaces the in-memory state by `contents` and recomputes the quota sizes. Call with the lock held.
- (void)adoptContentsLocked:(NSDictionary<NSString *, id> *)contents signature:(MCIFileSignature)signature {
    _values = [contents mutableCopy];
    _base = contents;
    _signature = signature;
    [self recomputeSizesLocked];
}

- (void)recomputeSizesLocked {
    _sizes = [NSMutableDictionary dictionaryWithCapacity:_values.count];
    _totalBytes = 0;
    [_values enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        NSUInteger length = MCIPlistLength(value);
        self->_sizes[key] = @(length);
        self->_totalBytes += length;
    }];
}

/// Call with the lock held.
- (NSMutableDictionary<NSString *, id> *)loadedValues {
    if (_values) return _values;
    MCIFileSignature signature;
    NSDictionary<NSString *, id> *contents = [self readFileWithSignature:&signature];
    [self adoptContentsLocked:contents ?: @{} signature:signature];
    return _values;
}

/// Call with the lock held after changing `_values`.
- (void)markDirty {
    _dirty = YES;
    if (_flushScheduled) return;
    _flushScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kMCIFlushDelay * NSEC_PER_SEC)), MCIKeyValueQueue(), ^{ [self flush]; });
}

/// Writes pending changes. Only ever runs on MCIKeyValueQueue().
- (BOOL)flush {
    // Another writer's change that has not been looked at yet must be merged in, not overwritten.
    [self checkForExternalChange];
    NSDictionary<NSString *, id> *snapshot;
    @synchronized (self) {
        _flushScheduled = NO;
        if (!_dirty || !_values) return YES;
        snapshot = [_values copy];
        _dirty = NO;
    }
    NSURL *url = self.fileURL;
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    if (data) [data writeToURL:url options:NSDataWritingAtomic error:&error];
    if (error) {
        MCILog(@"KeyValueStore '%@': could not write: %@", _identifier, error);
        @synchronized (self) { _dirty = YES; }   // the next change or synchronize retries
        return NO;
    }
    @synchronized (self) {
        // Remember our own write, so it is not mistaken for another process's.
        _base = snapshot;
        _signature = MCISignatureOfFile(url);
    }
    return YES;
}

- (void)reset {
    @synchronized (self) {
        _values = nil;
        _base = nil;
        _sizes = nil;
        _totalBytes = 0;
        _dirty = NO;
    }
}

#pragma mark Changes made by other processes

/// Posts DidChangeExternally. Asynchronous and on a private queue, as the system does.
- (void)postChangeWithReason:(NSInteger)reason keys:(NSArray<NSString *> *)keys {
    NSDictionary *userInfo = @{NSUbiquitousKeyValueStoreChangeReasonKey: @(reason), NSUbiquitousKeyValueStoreChangedKeysKey: keys};
    dispatch_async(MCIKeyValueCallbackQueue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:NSUbiquitousKeyValueStoreDidChangeExternallyNotification object:self userInfo:userInfo];
    });
}

/// If the plist differs from what this process last saw, adopts the difference and reports the changed keys.
/// Local changes that are still waiting for their write are kept, except on keys the other writer touched.
- (void)checkForExternalChange {
    NSMutableArray<NSString *> *changedKeys = [NSMutableArray array];
    @synchronized (self) {
        if (!_values) return;   // never used yet: the first access reads the current file anyway
        MCIFileSignature signature = MCISignatureOfFile(self.fileURL);
        if (MCISignaturesEqual(signature, _signature)) return;
        MCIFileSignature readSignature;
        NSDictionary<NSString *, id> *contents = [self readFileWithSignature:&readSignature];
        _signature = readSignature;   // an unreadable (half-written) file is looked at again once it changes
        if (!contents) return;
        NSMutableSet<NSString *> *keys = [NSMutableSet setWithArray:_base.allKeys];
        [keys addObjectsFromArray:contents.allKeys];
        for (NSString *key in keys) {
            id before = _base[key], after = contents[key];
            if (before == after || [before isEqual:after]) continue;
            [changedKeys addObject:key];
            if (after) _values[key] = after; else [_values removeObjectForKey:key];
        }
        _base = contents;
        [self recomputeSizesLocked];
    }
    if (!changedKeys.count) return;
    [changedKeys sortUsingSelector:@selector(compare:)];
    MCILogVerbose(@"KeyValueStore '%@': changed by another writer: %@", _identifier, changedKeys);
    [self postChangeWithReason:NSUbiquitousKeyValueStoreServerChange keys:changedKeys];
}

#pragma mark NSUbiquitousKeyValueStore API

- (id)objectForKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class]) return nil;
    @synchronized (self) { return [self loadedValues][key]; }
}

- (void)setObject:(id)object forKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class] || !key.length) {
        MCILog(@"KeyValueStore: ignoring write with invalid key %@", key);
        return;
    }
    MCIRaiseIfKeyTooLong(key);
    if (!object) {
        [self removeObjectForKey:key];
        return;
    }
    id value = MCIStorableValue(object);
    NSUInteger length = value ? MCIPlistLength(value) : 0;
    if (!value || !length) {
        MCILog(@"KeyValueStore: '%@' not stored, %@ is not a property list type", key, [object class]);
        return;
    }
    BOOL quotaViolation = NO;
    @synchronized (self) {
        NSMutableDictionary<NSString *, id> *values = [self loadedValues];
        id existing = values[key];
        if (existing && [existing isEqual:value]) return;   // nothing changes, nothing is written
        NSUInteger previousLength = _sizes[key].unsignedIntegerValue;
        if (!existing && values.count + 1 > kMCIMaximumKeyCount) {
            quotaViolation = YES;
        } else if (length > kMCIMaximumValueBytes) {
            quotaViolation = YES;
        } else if (length > previousLength && _totalBytes + (length - previousLength) > kMCIMaximumValueBytes) {
            quotaViolation = YES;
        } else {
            values[key] = value;
            _sizes[key] = @(length);
            _totalBytes = _totalBytes - previousLength + length;
            [self markDirty];
        }
    }
    if (quotaViolation) {
        MCILog(@"KeyValueStore '%@': '%@' rejected, it would exceed the store's quota", _identifier, key);
        [self postChangeWithReason:NSUbiquitousKeyValueStoreQuotaViolationChange keys:@[key]];
    }
}

- (void)removeObjectForKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class]) return;
    @synchronized (self) {
        if (![self loadedValues][key]) return;
        [_values removeObjectForKey:key];
        _totalBytes -= _sizes[key].unsignedIntegerValue;
        [_sizes removeObjectForKey:key];
        [self markDirty];
    }
}

/// objectForKey: restricted to one class, like the typed getters of the system store.
- (id)objectForKey:(NSString *)key ofClass:(Class)cls {
    id value = [self objectForKey:key];
    return [value isKindOfClass:cls] ? value : nil;
}

- (NSString *)stringForKey:(NSString *)key { return [self objectForKey:key ofClass:NSString.class]; }
- (NSArray *)arrayForKey:(NSString *)key { return [self objectForKey:key ofClass:NSArray.class]; }
- (NSDictionary<NSString *, id> *)dictionaryForKey:(NSString *)key { return [self objectForKey:key ofClass:NSDictionary.class]; }
- (NSData *)dataForKey:(NSString *)key { return [self objectForKey:key ofClass:NSData.class]; }
- (long long)longLongForKey:(NSString *)key { return [[self objectForKey:key ofClass:NSNumber.class] longLongValue]; }
- (double)doubleForKey:(NSString *)key { return [[self objectForKey:key ofClass:NSNumber.class] doubleValue]; }
- (BOOL)boolForKey:(NSString *)key { return [[self objectForKey:key ofClass:NSNumber.class] boolValue]; }

- (void)setString:(NSString *)string forKey:(NSString *)key { [self setObject:string forKey:key]; }
- (void)setData:(NSData *)data forKey:(NSString *)key { [self setObject:data forKey:key]; }
- (void)setArray:(NSArray *)array forKey:(NSString *)key { [self setObject:array forKey:key]; }
- (void)setDictionary:(NSDictionary<NSString *, id> *)dictionary forKey:(NSString *)key { [self setObject:dictionary forKey:key]; }
- (void)setLongLong:(long long)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setDouble:(double)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setBool:(BOOL)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    @synchronized (self) { return [[self loadedValues] copy]; }
}

- (BOOL)synchronize {
    __block BOOL ok;
    // Like the system store, this pulls in what changed elsewhere (flush starts with that), then pushes local changes.
    dispatch_sync(MCIKeyValueQueue(), ^{ ok = [self flush]; });
    return ok;
}

@end

#pragma mark - Registry

static NSMutableDictionary<NSString *, MCIKeyValueStore *> *gStores;

static NSArray<MCIKeyValueStore *> *MCIAllStores(void) {
    @synchronized ([MCIKeyValueStore class]) { return gStores.allValues; }
}

/// Starts watching the plists of all stores once the first store exists.
static void MCIStartExternalChangeWatcher(void) {
    static dispatch_source_t timer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, MCIKeyValueQueue());
        uint64_t interval = (uint64_t)(kMCIExternalPollInterval * NSEC_PER_SEC);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, interval), interval, interval / 4);
        dispatch_source_set_event_handler(timer, ^{
            for (MCIKeyValueStore *store in MCIAllStores()) [store checkForExternalChange];
        });
        dispatch_resume(timer);
    });
}

/// One shared instance per store identifier; the default store is "default".
static MCIKeyValueStore *MCIStoreWithIdentifier(NSString *identifier) {
    MCIKeyValueStore *store;
    @synchronized ([MCIKeyValueStore class]) {
        if (!gStores) gStores = [NSMutableDictionary dictionary];
        store = gStores[identifier];
        if (!store) {
            store = MCIAllocRaw([MCIKeyValueStore class]);
            [store setUpWithIdentifier:identifier];
            gStores[identifier] = store;
        }
    }
    MCIStartExternalChangeWatcher();
    return store;
}

void MCIKeyValueStoreResetForTesting(void) {
    dispatch_sync(MCIKeyValueQueue(), ^{});   // let a write that is already running finish first
    for (MCIKeyValueStore *store in MCIAllStores()) [store reset];
}

#pragma mark - Hooks

// -init is declared NS_REPLACES_RECEIVER: the caller hands over its fresh (real, unusable) instance and
// expects an owned object back.
static id NS_RETURNS_RETAINED MCIKeyValueStoreInit(NS_RELEASES_ARGUMENT id receiver, SEL _cmd) {
    return MCIStoreWithIdentifier(kMCIDefaultStoreIdentifier);
}

void MCIInstallKeyValueStoreHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class systemStore = NSUbiquitousKeyValueStore.class;
        MCIReplaceClassMethod(systemStore, @selector(defaultStore),
                              imp_implementationWithBlock(^id(id cls) { return MCIStoreWithIdentifier(kMCIDefaultStoreIdentifier); }), "@@:");
        // Not public API but present in the system class; a nil types string only replaces an existing method.
        MCIReplaceClassMethod(systemStore, NSSelectorFromString(@"additionalStoreWithIdentifier:"),
                              imp_implementationWithBlock(^id(id cls, NSString *identifier) {
            return MCIStoreWithIdentifier([@"additional." stringByAppendingString:identifier ?: @""]);
        }), NULL);
        MCIReplaceInstanceMethod(systemStore, @selector(init), (IMP)MCIKeyValueStoreInit, NULL);

        // Everything buffered must reach the disk before the process can be suspended or killed.
        void (^flushAll)(NSNotification *) = ^(NSNotification *note) {
            for (MCIKeyValueStore *store in MCIAllStores()) [store synchronize];
        };
        for (NSString *name in @[@"UIApplicationDidEnterBackgroundNotification", @"UIApplicationWillTerminateNotification"]) {
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:flushAll];
        }
        // The timer does not run while the process is suspended; look at the files as soon as it is awake again.
        [NSNotificationCenter.defaultCenter addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
            dispatch_async(MCIKeyValueQueue(), ^{
                for (MCIKeyValueStore *store in MCIAllStores()) [store checkForExternalChange];
            });
        }];
        MCILogVerbose(@"KeyValueStore: hooks installed");
    });
}
