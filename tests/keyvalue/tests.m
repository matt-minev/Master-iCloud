// NSUbiquitousKeyValueStore replacement tests. The app has no iCloud entitlement: without the dylib the
// system store neither stores nor persists anything, so these checks only pass with the replacement.
#import "MCITest.h"
#import <dlfcn.h>
#import <objc/runtime.h>

// The validation tests deliberately pass nil keys and non-string dictionary keys.
#pragma clang diagnostic ignored "-Wnonnull"
#pragma clang diagnostic ignored "-Wobjc-literal-conversion"

/// Positive waits are generous: the simulator host is often heavily loaded. Negative waits stay short. Once
/// a positive wait has run out, nothing else will arrive either and the rest of the run stops being patient.
static NSTimeInterval kWait = 15;

static void NoteWaitFailed(NSTimeInterval requested) {
    if (requested == kWait) kWait = 1.0;
}

static void (*ResetForTesting)(void);

static NSURL *StoreFile(NSString *name) {
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    return [documents URLByAppendingPathComponent:[NSString stringWithFormat:@"MasteriCloud/KeyValueStore/%@.plist", name]];
}

/// Simulates a relaunch: everything in memory is dropped, the next access reads the file.
static void Relaunch(void) {
    if (ResetForTesting) ResetForTesting();
}

static BOOL WaitUntil(NSTimeInterval timeout, BOOL (^condition)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition()) {
        if (deadline.timeIntervalSinceNow <= 0) { NoteWaitFailed(timeout); return NO; }
        [NSThread sleepForTimeInterval:0.02];
    }
    return YES;
}

#pragma mark - Tests

static void TestIdentity(void) {
    MCI_SECTION("store identity");
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    MCI_CHECK(store != nil, "defaultStore is non-nil");
    MCI_CHECK(NSUbiquitousKeyValueStore.defaultStore == store, "defaultStore is a shared instance");
    MCI_CHECK([store isKindOfClass:NSUbiquitousKeyValueStore.class], "it is an NSUbiquitousKeyValueStore");
    MCI_CHECK([NSStringFromClass([store class]) hasPrefix:@"MCI"], "served by the replacement class (%s)", class_getName([store class]));
    __block id fromMain = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ fromMain = NSUbiquitousKeyValueStore.defaultStore; });
    MCI_CHECK(fromMain == store, "same instance on the main thread");
    NSUbiquitousKeyValueStore *viaInit = [[NSUbiquitousKeyValueStore alloc] init];
    MCI_CHECK(viaInit == store, "[[NSUbiquitousKeyValueStore alloc] init] yields the usable default store");
    if ([NSUbiquitousKeyValueStore respondsToSelector:NSSelectorFromString(@"additionalStoreWithIdentifier:")]) {
        id additional = [NSUbiquitousKeyValueStore performSelector:NSSelectorFromString(@"additionalStoreWithIdentifier:") withObject:@"other"];
        MCI_CHECK(additional != nil && additional != store, "additionalStoreWithIdentifier: returns a separate store");
        [additional setString:@"extra" forKey:@"only-in-additional"];
        MCI_CHECK([store stringForKey:@"only-in-additional"] == nil && [[additional stringForKey:@"only-in-additional"] isEqualToString:@"extra"], "...with its own keys");
        MCI_CHECK(additional == [NSUbiquitousKeyValueStore performSelector:NSSelectorFromString(@"additionalStoreWithIdentifier:") withObject:@"other"], "...and the same instance per identifier");
    }
}

static void TestTypes(void) {
    MCI_SECTION("typed accessors");
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:1700000000];
    NSData *data = [NSData dataWithBytes:"\x01\x02\x03" length:3];

    [store setString:@"text" forKey:@"string"];
    [store setLongLong:9007199254740993LL forKey:@"long"];
    [store setDouble:3.25 forKey:@"double"];
    [store setBool:YES forKey:@"bool"];
    [store setData:data forKey:@"data"];
    [store setArray:@[@1, @"two", @{@"three": @3}, date] forKey:@"array"];
    [store setDictionary:@{@"nested": @{@"list": @[@1, @2]}} forKey:@"dict"];
    [store setObject:date forKey:@"date"];

    MCI_CHECK([[store stringForKey:@"string"] isEqualToString:@"text"], "stringForKey:");
    MCI_CHECK([store longLongForKey:@"long"] == 9007199254740993LL, "longLongForKey: keeps 64 bits");
    MCI_CHECK([store doubleForKey:@"double"] == 3.25, "doubleForKey:");
    MCI_CHECK([store boolForKey:@"bool"] == YES, "boolForKey:");
    MCI_CHECK([[store dataForKey:@"data"] isEqualToData:data], "dataForKey:");
    MCI_CHECK([[store arrayForKey:@"array"] isEqualToArray:(@[@1, @"two", @{@"three": @3}, date])], "arrayForKey:");
    MCI_CHECK(([[store dictionaryForKey:@"dict"] isEqualToDictionary:@{@"nested": @{@"list": @[@1, @2]}}]), "dictionaryForKey:");
    MCI_CHECK([[store objectForKey:@"date"] isEqualToDate:date], "objectForKey: with an NSDate");
    MCI_CHECK([[store objectForKey:@"bool"] isEqual:@YES] && CFGetTypeID((__bridge CFTypeRef)[store objectForKey:@"bool"]) == CFBooleanGetTypeID(), "bool is stored as a boolean number");

    // Missing keys and keys of another type.
    MCI_CHECK([store objectForKey:@"missing"] == nil && [store stringForKey:@"missing"] == nil && [store arrayForKey:@"missing"] == nil &&
              [store dictionaryForKey:@"missing"] == nil && [store dataForKey:@"missing"] == nil, "missing keys give nil");
    MCI_CHECK([store longLongForKey:@"missing"] == 0 && [store doubleForKey:@"missing"] == 0 && [store boolForKey:@"missing"] == NO, "missing keys give 0 / 0.0 / NO");
    MCI_CHECK([store stringForKey:@"long"] == nil && [store arrayForKey:@"string"] == nil && [store dictionaryForKey:@"array"] == nil && [store dataForKey:@"string"] == nil,
              "typed getters return nil for values of another type");
    MCI_CHECK([store longLongForKey:@"string"] == 0 && [store boolForKey:@"string"] == NO && [store doubleForKey:@"data"] == 0, "numeric getters return 0 / NO for non-numbers");
    MCI_CHECK([store longLongForKey:@"double"] == 3 && [store boolForKey:@"long"] == YES && [store doubleForKey:@"long"] == 9007199254740993.0, "numeric getters convert between number kinds");

    // Overwrite with another type; removal.
    [store setString:@"now a string" forKey:@"long"];
    MCI_CHECK([store longLongForKey:@"long"] == 0 && [[store stringForKey:@"long"] isEqualToString:@"now a string"], "a key can change type");
    [store removeObjectForKey:@"long"];
    MCI_CHECK([store objectForKey:@"long"] == nil, "removeObjectForKey:");
    [store removeObjectForKey:@"never-existed"];
    [store setObject:@"temp" forKey:@"to-remove"];
    [store setObject:nil forKey:@"to-remove"];
    MCI_CHECK([store objectForKey:@"to-remove"] == nil, "setObject:nil removes the key");
    [store setString:nil forKey:@"string"];
    MCI_CHECK([store stringForKey:@"string"] == nil, "setString:nil removes the key");
    [store setObject:@"" forKey:@"empty"];
    MCI_CHECK([[store objectForKey:@"empty"] isEqual:@""], "an empty string is a value, not a removal");

    NSDictionary *snapshot = store.dictionaryRepresentation;
    MCI_CHECK(snapshot[@"double"] != nil && snapshot[@"string"] == nil && snapshot[@"long"] == nil, "dictionaryRepresentation reflects the current keys");
    [store setString:@"later" forKey:@"added-after-snapshot"];
    MCI_CHECK(snapshot[@"added-after-snapshot"] == nil, "dictionaryRepresentation is a snapshot");
}

static void TestValidation(void) {
    MCI_SECTION("value validation and isolation");
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    [store setString:@"keep" forKey:@"guarded"];
    [store setObject:[NSURL URLWithString:@"https://example.com"] forKey:@"guarded"];
    MCI_CHECK([[store stringForKey:@"guarded"] isEqualToString:@"keep"], "a non-property-list object (NSURL) is rejected, old value stays");
    [store setObject:[NSObject new] forKey:@"object"];
    MCI_CHECK([store objectForKey:@"object"] == nil, "NSObject is rejected");
    [store setArray:@[@1, [NSNull null]] forKey:@"null-array"];
    MCI_CHECK([store arrayForKey:@"null-array"] == nil, "NSNull inside an array is rejected");
    [store setDictionary:@{@1: @"number key"} forKey:@"bad-dict"];
    MCI_CHECK([store dictionaryForKey:@"bad-dict"] == nil, "non-string dictionary keys are rejected");
    [store setString:@"no key" forKey:nil];
    [store setString:@"empty key" forKey:@""];
    MCI_CHECK([store objectForKey:@""] == nil && [store objectForKey:nil] == nil, "nil / empty keys are ignored");

    NSMutableArray *mutableArray = [NSMutableArray arrayWithObject:@"a"];
    NSMutableDictionary *mutableDict = [NSMutableDictionary dictionaryWithObject:mutableArray forKey:@"list"];
    [store setDictionary:mutableDict forKey:@"isolated"];
    [mutableArray addObject:@"b"];
    mutableDict[@"later"] = @YES;
    MCI_CHECK([[store dictionaryForKey:@"isolated"] isEqualToDictionary:@{@"list": @[@"a"]}], "the store keeps its own copy of what it was given");
    MCI_CHECK(![[store dictionaryForKey:@"isolated"] isKindOfClass:NSMutableDictionary.class] && ![[store dictionaryForKey:@"isolated"][@"list"] isKindOfClass:NSMutableArray.class],
              "values handed out are immutable");
    NSMutableString *mutableString = [NSMutableString stringWithString:@"abc"];
    [store setString:mutableString forKey:@"mutable-string"];
    [mutableString appendString:@"def"];
    MCI_CHECK([[store stringForKey:@"mutable-string"] isEqualToString:@"abc"], "mutable strings are copied");
}

static void TestPersistence(void) {
    MCI_SECTION("persistence");
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    NSURL *file = StoreFile(@"default");
    [store setString:@"persisted" forKey:@"p.string"];
    [store setBool:YES forKey:@"p.bool"];
    [store setDouble:-0.5 forKey:@"p.double"];
    [store setArray:@[@"x", @2] forKey:@"p.array"];
    NSData *bytes = [NSData dataWithBytes:"\xde\xad\xbe\xef" length:4];
    [store setData:bytes forKey:@"p.data"];
    NSDate *date = [NSDate dateWithTimeIntervalSinceReferenceDate:123456789];
    [store setObject:date forKey:@"p.date"];

    // Debounced write without synchronize.
    MCI_CHECK(WaitUntil(10, ^BOOL{ return [NSDictionary dictionaryWithContentsOfURL:file][@"p.string"] != nil; }), "the file is written on its own shortly after a change (no synchronize)");
    NSDictionary *onDisk = [NSDictionary dictionaryWithContentsOfURL:file];
    MCI_CHECK([onDisk[@"p.string"] isEqual:@"persisted"] && [onDisk[@"p.bool"] isEqual:@YES] && [onDisk[@"p.data"] isEqual:bytes] && [onDisk[@"p.date"] isEqual:date],
              "file at Documents/MasteriCloud/KeyValueStore/default.plist holds the values (%lu keys)", (unsigned long)onDisk.count);

    // synchronize flushes immediately.
    [store setString:@"synchronous" forKey:@"p.sync"];
    MCI_CHECK([store synchronize], "synchronize returns YES");
    MCI_CHECK([[NSDictionary dictionaryWithContentsOfURL:file][@"p.sync"] isEqual:@"synchronous"], "synchronize has written before it returns");
    [store removeObjectForKey:@"p.sync"];
    [store synchronize];
    MCI_CHECK([NSDictionary dictionaryWithContentsOfURL:file][@"p.sync"] == nil, "removals are written too");

    // Relaunch: forget memory, read back from disk.
    MCI_CHECK(ResetForTesting != NULL, "MCIKeyValueStoreResetForTesting is available");
    Relaunch();
    MCI_CHECK([[store stringForKey:@"p.string"] isEqualToString:@"persisted"], "string survives a relaunch");
    MCI_CHECK([store boolForKey:@"p.bool"] && [store doubleForKey:@"p.double"] == -0.5, "bool and double survive");
    MCI_CHECK([[store arrayForKey:@"p.array"] isEqualToArray:(@[@"x", @2])], "array survives");
    MCI_CHECK([[store dataForKey:@"p.data"] isEqualToData:bytes] && [[store objectForKey:@"p.date"] isEqualToDate:date], "data and date survive");
    MCI_CHECK([store objectForKey:@"p.sync"] == nil, "removed keys stay removed");
    MCI_CHECK([store longLongForKey:@"never"] == 0, "reading after a relaunch works for missing keys");

    // Changes after a relaunch are persisted again.
    [store setString:@"second life" forKey:@"p.after"];
    [store synchronize];
    Relaunch();
    MCI_CHECK([[store stringForKey:@"p.after"] isEqualToString:@"second life"] && [[store stringForKey:@"p.string"] isEqualToString:@"persisted"], "writes after a relaunch persist and nothing was lost");

    // Corrupt file: the store starts empty instead of crashing.
    [store synchronize];
    [@"this is not a property list" writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
    Relaunch();
    MCI_CHECK([store objectForKey:@"p.string"] == nil && store.dictionaryRepresentation.count == 0, "an unreadable file is treated as an empty store");
    [store setString:@"recovered" forKey:@"p.recovered"];
    MCI_CHECK([store synchronize] && [[NSDictionary dictionaryWithContentsOfURL:file][@"p.recovered"] isEqual:@"recovered"], "...and is overwritten by the next write");
}

static void TestThreading(void) {
    MCI_SECTION("thread safety");
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    const int threads = 8, perThread = 100;   // 8 x ~86 keys stay below the 1024-key quota
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (int t = 0; t < threads; t++) {
        dispatch_group_async(group, queue, ^{
            for (int i = 0; i < perThread; i++) {
                NSString *key = [NSString stringWithFormat:@"thread.%d.%d", t, i];
                [store setLongLong:i forKey:key];
                (void)[store longLongForKey:key];
                (void)[store dictionaryRepresentation];
                if (i % 50 == 0) [store synchronize];
                if (i % 7 == 0) [store removeObjectForKey:[NSString stringWithFormat:@"thread.%d.%d", t, i - 1]];
            }
        });
    }
    MCI_CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC)) == 0, "concurrent readers and writers finish");
    NSUInteger expected = 0;
    for (int i = 0; i < perThread; i++) if (!((i + 1) % 7 == 0 && i + 1 < perThread)) expected++;
    NSUInteger found = 0;
    for (NSString *key in store.dictionaryRepresentation) if ([key hasPrefix:@"thread."]) found++;
    MCI_CHECK(found == expected * threads, "no update was lost (%lu of %lu)", (unsigned long)found, (unsigned long)(expected * threads));
    [store synchronize];
    Relaunch();
    found = 0;
    for (NSString *key in store.dictionaryRepresentation) if ([key hasPrefix:@"thread."]) found++;
    MCI_CHECK(found == expected * threads, "and all of them were persisted (%lu)", (unsigned long)found);
}

#pragma mark - Quotas and external changes

/// Records the DidChangeExternally notifications of one store.
@interface Notes : NSObject
- (instancetype)initWithStore:(NSUbiquitousKeyValueStore *)store;
- (BOOL)waitForCount:(NSUInteger)count timeout:(NSTimeInterval)timeout;
- (NSUInteger)count;
- (NSNotification *)last;
- (void)reset;
@end

@implementation Notes {
    NSCondition *_condition;
    NSMutableArray<NSNotification *> *_notes;
    id _token;
}
- (instancetype)initWithStore:(NSUbiquitousKeyValueStore *)store {
    if ((self = [super init])) {
        _condition = [NSCondition new];
        _notes = [NSMutableArray array];
        _token = [NSNotificationCenter.defaultCenter addObserverForName:NSUbiquitousKeyValueStoreDidChangeExternallyNotification object:store queue:nil usingBlock:^(NSNotification *note) {
            [self->_condition lock];
            [self->_notes addObject:note];
            [self->_condition broadcast];
            [self->_condition unlock];
        }];
    }
    return self;
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:_token]; }
- (BOOL)waitForCount:(NSUInteger)count timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [_condition lock];
    BOOL ok = YES;
    while (_notes.count < count) {
        if (![_condition waitUntilDate:deadline]) { ok = _notes.count >= count; break; }
    }
    [_condition unlock];
    if (!ok) NoteWaitFailed(timeout);
    return ok;
}
- (NSUInteger)count { [_condition lock]; NSUInteger n = _notes.count; [_condition unlock]; return n; }
- (NSNotification *)last { [_condition lock]; NSNotification *n = _notes.lastObject; [_condition unlock]; return n; }
- (void)reset { [_condition lock]; [_notes removeAllObjects]; [_condition unlock]; }
@end

/// Reason (as NSInteger, -1 if missing) and keys of a DidChangeExternally notification.
static NSInteger ReasonOf(NSNotification *note) { return [note.userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] respondsToSelector:@selector(integerValue)] ? [note.userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] integerValue] : -1; }
static NSArray *KeysOf(NSNotification *note) { return note.userInfo[NSUbiquitousKeyValueStoreChangedKeysKey]; }

static NSException *Raised(void (^block)(void)) {
    @try { block(); } @catch (NSException *exception) { return exception; }
    return nil;
}

static NSString *KeyOfLength(NSUInteger length) { return [@"" stringByPaddingToLength:length withString:@"k" startingAtIndex:0]; }

static NSUInteger PlistLength(id value) {
    return [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL].length;
}

/// The largest NSData whose binary property list still fits in `limit` bytes.
static NSData *LargestDataFitting(NSUInteger limit) {
    NSUInteger length = limit - 64;
    while (PlistLength([NSMutableData dataWithLength:length + 1]) <= limit) length++;
    return [NSMutableData dataWithLength:length];
}

/// A store of its own, so quota tests do not use up the default store.
static NSUbiquitousKeyValueStore *ScratchStore(NSString *name) {
    SEL selector = NSSelectorFromString(@"additionalStoreWithIdentifier:");
    return [NSUbiquitousKeyValueStore respondsToSelector:selector] ? [NSUbiquitousKeyValueStore performSelector:selector withObject:name] : NSUbiquitousKeyValueStore.defaultStore;
}

static void Clear(NSUbiquitousKeyValueStore *store) {
    for (NSString *key in store.dictionaryRepresentation.allKeys) [store removeObjectForKey:key];
}

static void TestKeyLimits(void) {
    MCI_SECTION("quota: key names");
    NSUbiquitousKeyValueStore *store = ScratchStore(@"keys");
    Clear(store);
    Notes *notes = [[Notes alloc] initWithStore:store];

    NSString *longest = KeyOfLength(128), *tooLong = KeyOfLength(129);
    [store setString:@"v" forKey:longest];
    MCI_CHECK([[store stringForKey:longest] isEqualToString:@"v"], "a key of 128 UTF-16 units is accepted");
    NSException *raised = Raised(^{ [store setString:@"v" forKey:tooLong]; });
    MCI_CHECK([raised.name isEqualToString:NSInvalidArgumentException], "a key of 129 units raises NSInvalidArgumentException (%s)", raised.name.UTF8String);
    NSString *expectedReason = [NSString stringWithFormat:@"NSUbiquitousKeyValueStore key '%@' is longer than the maximum allowed UTF-16 code units of (128)", tooLong];
    MCI_CHECK([raised.reason isEqualToString:expectedReason], "...with the system's message");
    MCI_CHECK(Raised(^{ [store setObject:nil forKey:tooLong]; }) != nil, "setting nil under a too long key raises as well");
    MCI_CHECK(Raised(^{ [store removeObjectForKey:tooLong]; }) == nil && Raised(^{ (void)[store objectForKey:tooLong]; }) == nil, "removing / reading under a too long key does not");
    MCI_CHECK([store objectForKey:tooLong] == nil, "the rejected key was not stored");

    // U+20AC is one UTF-16 unit but three UTF-8 bytes: 63 of them are 189 bytes, 64 are 192.
    NSString *euro63 = [@"" stringByPaddingToLength:63 withString:@"€" startingAtIndex:0], *euro64 = [@"" stringByPaddingToLength:64 withString:@"€" startingAtIndex:0];
    [store setString:@"v" forKey:euro63];
    MCI_CHECK([[store stringForKey:euro63] isEqualToString:@"v"], "a key of 189 UTF-8 bytes is accepted");
    raised = Raised(^{ [store setString:@"v" forKey:euro64]; });
    MCI_CHECK([raised.name isEqualToString:NSInvalidArgumentException] && [raised.reason hasSuffix:@"is larger than the maximum allowed UTF-8 code units of (189)"], "a key of 192 UTF-8 bytes raises: %s", raised.reason.UTF8String);

    [store setString:@"v" forKey:@""];
    MCI_CHECK([store objectForKey:@""] == nil && store.dictionaryRepresentation.count == 2, "an empty key is ignored without an exception");
    MCI_CHECK(![notes waitForCount:1 timeout:0.8], "rejected key names post no notification (%lu)", (unsigned long)notes.count);
    Clear(store);
}

static void TestValueQuotas(void) {
    MCI_SECTION("quota: value size, total size, key count");
    NSUbiquitousKeyValueStore *store = ScratchStore(@"quota");
    Clear(store);
    [store synchronize];
    Notes *notes = [[Notes alloc] initWithStore:store];
    MCI_CHECK(notes.count == 0, "no notification so far");

    // One value: at most 1 MiB as a binary property list.
    NSData *largest = LargestDataFitting(1024 * 1024);
    [store setData:largest forKey:@"largest"];
    MCI_CHECK([[store dataForKey:@"largest"] isEqualToData:largest], "a value whose plist is exactly 1 MiB is stored (%lu bytes of data)", (unsigned long)largest.length);
    [store removeObjectForKey:@"largest"];
    NSData *oneMore = [NSMutableData dataWithLength:largest.length + 1];
    [store setData:oneMore forKey:@"oversize"];
    MCI_CHECK([store dataForKey:@"oversize"] == nil, "one byte more is rejected");
    MCI_CHECK([notes waitForCount:1 timeout:kWait], "a rejected write posts DidChangeExternally");
    NSNotification *note = notes.last;
    MCI_CHECK(ReasonOf(note) == NSUbiquitousKeyValueStoreQuotaViolationChange && [KeysOf(note) isEqualToArray:@[@"oversize"]], "reason QuotaViolation, changed keys = the rejected key (%s)", note.userInfo.description.UTF8String);
    MCI_CHECK(note.object == store, "the notification's object is the store");

    // A rejected overwrite leaves the old value alone.
    [store setString:@"old" forKey:@"keeper"];
    [notes reset];
    [store setData:oneMore forKey:@"keeper"];
    MCI_CHECK([[store stringForKey:@"keeper"] isEqualToString:@"old"], "a rejected overwrite keeps the previous value");
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:@[@"keeper"]], "...and reports that key");
    [store removeObjectForKey:@"keeper"];

    // All values together: at most 1 MiB.
    NSData *chunk300 = [NSMutableData dataWithLength:300000], *chunk200 = [NSMutableData dataWithLength:200000], *chunk100 = [NSMutableData dataWithLength:100000];
    for (NSString *key in @[@"k1", @"k2", @"k3"]) [store setData:chunk300 forKey:key];
    MCI_CHECK([store dataForKey:@"k3"] != nil, "three 300 KB values fit together");
    [notes reset];
    [store setData:chunk200 forKey:@"k4"];
    MCI_CHECK([store dataForKey:@"k4"] == nil, "a fourth value that would pass 1 MiB in total is rejected");
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && ReasonOf(notes.last) == NSUbiquitousKeyValueStoreQuotaViolationChange && [KeysOf(notes.last) isEqualToArray:@[@"k4"]], "...with a QuotaViolation for k4");
    [notes reset];
    [store setData:chunk100 forKey:@"k1"];
    MCI_CHECK([[store dataForKey:@"k1"] length] == 100000, "shrinking a value is always allowed");
    [store setData:chunk200 forKey:@"k4"];
    MCI_CHECK([store dataForKey:@"k4"] != nil, "the freed space can be used by another key");
    MCI_CHECK(![notes waitForCount:1 timeout:0.8], "...without a notification");
    [store setData:[NSMutableData dataWithLength:400000] forKey:@"k1"];
    MCI_CHECK([[store dataForKey:@"k1"] length] == 100000, "growing a value past the total is rejected, the old value stays");
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:@[@"k1"]], "...and reported");
    Clear(store);

    // Number of keys: at most 1024.
    [notes reset];
    for (int i = 0; i < 1024; i++) [store setLongLong:i forKey:[NSString stringWithFormat:@"key%04d", i]];
    MCI_CHECK(store.dictionaryRepresentation.count == 1024, "1024 keys are stored");
    MCI_CHECK(![notes waitForCount:1 timeout:0.5], "...without a notification");
    [store setString:@"one too many" forKey:@"overflow"];
    MCI_CHECK([store objectForKey:@"overflow"] == nil && store.dictionaryRepresentation.count == 1024, "the 1025th key is rejected");
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && ReasonOf(notes.last) == NSUbiquitousKeyValueStoreQuotaViolationChange && [KeysOf(notes.last) isEqualToArray:@[@"overflow"]], "...with a QuotaViolation for it");
    [store setLongLong:-1 forKey:@"key0000"];
    MCI_CHECK([store longLongForKey:@"key0000"] == -1, "an existing key can still be overwritten at the limit");
    [store removeObjectForKey:@"key0001"];
    [store setString:@"fits now" forKey:@"overflow"];
    MCI_CHECK([[store stringForKey:@"overflow"] isEqualToString:@"fits now"], "after a removal a new key fits again");

    // Rejected values never reach the disk.
    [store synchronize];
    NSDictionary *onDisk = [NSDictionary dictionaryWithContentsOfURL:StoreFile(@"additional%2Equota")];
    MCI_CHECK(onDisk.count == 1024 && onDisk[@"overflow"] != nil && onDisk[@"key0001"] == nil && onDisk[@"oversize"] == nil, "the file holds exactly the accepted keys (%lu)", (unsigned long)onDisk.count);

    [notes reset];
    [store setObject:[NSURL URLWithString:@"https://example.com"] forKey:@"overflow"];
    MCI_CHECK(![notes waitForCount:1 timeout:0.8], "a non-property-list value is ignored without a notification, as in the system");
    Clear(store);
    [store synchronize];
}

/// Writes `contents` to the plist of the scratch store as another process would.
static void WriteStoreFile(NSString *file, NSDictionary *contents, BOOL atomically) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:contents format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    [data writeToURL:StoreFile(file) options:atomically ? NSDataWritingAtomic : 0 error:NULL];
}

static void TestExternalChanges(void) {
    MCI_SECTION("changes made by another writer");
    NSUbiquitousKeyValueStore *store = ScratchStore(@"external");
    NSString *file = @"additional%2Eexternal";
    Clear(store);
    [store setString:@"one" forKey:@"a"];
    [store setString:@"two" forKey:@"c"];
    [store setString:@"keep" forKey:@"d"];
    [store synchronize];
    Notes *notes = [[Notes alloc] initWithStore:store];

    [store setString:@"mine" forKey:@"own"];
    [store removeObjectForKey:@"d"];
    [store setString:@"keep" forKey:@"d"];
    [store synchronize];
    MCI_CHECK(![notes waitForCount:1 timeout:1.6], "this process's own writes are not reported");

    // Replaced file (new inode): changed, added and removed keys.
    WriteStoreFile(file, @{@"a": @"changed", @"b": @"new", @"d": @"keep", @"own": @"mine"}, YES);
    MCI_CHECK([notes waitForCount:1 timeout:kWait], "replacing the plist posts DidChangeExternally");
    NSNotification *note = notes.last;
    MCI_CHECK(ReasonOf(note) == NSUbiquitousKeyValueStoreServerChange, "reason is ServerChange (%ld)", (long)ReasonOf(note));
    MCI_CHECK([KeysOf(note) isEqualToArray:(@[@"a", @"b", @"c"])], "exactly the keys that differ, sorted: %s", [[KeysOf(note) componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK(note.object == store, "the object is the store");
    MCI_CHECK([[store stringForKey:@"a"] isEqualToString:@"changed"] && [[store stringForKey:@"b"] isEqualToString:@"new"] && [store stringForKey:@"c"] == nil &&
              [[store stringForKey:@"d"] isEqualToString:@"keep"], "the in-memory state follows the file");
    MCI_CHECK(store.dictionaryRepresentation.count == 4, "no other key was touched (%lu keys)", (unsigned long)store.dictionaryRepresentation.count);

    // Edited in place (same inode).
    [notes reset];
    WriteStoreFile(file, @{@"a": @"changed", @"b": @"new", @"d": @"edited in place", @"own": @"mine"}, NO);
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:@[@"d"]], "an in-place edit is noticed too: %s", [[KeysOf(notes.last) componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK([[store stringForKey:@"d"] isEqualToString:@"edited in place"], "...and applied");

    // The same content again is no change.
    [notes reset];
    WriteStoreFile(file, @{@"a": @"changed", @"b": @"new", @"d": @"edited in place", @"own": @"mine"}, YES);
    MCI_CHECK(![notes waitForCount:1 timeout:1.6], "rewriting identical content posts nothing");

    // A file that is not a property list is ignored, the next good write is applied.
    [@"definitely { not a plist" writeToURL:StoreFile(file) atomically:YES encoding:NSUTF8StringEncoding error:nil];
    MCI_CHECK(![notes waitForCount:1 timeout:1.6] && [[store stringForKey:@"a"] isEqualToString:@"changed"], "an unreadable file changes nothing");
    WriteStoreFile(file, @{@"a": @"changed again", @"b": @"new", @"d": @"edited in place", @"own": @"mine"}, YES);
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:@[@"a"]], "the next valid file is applied");

    // The developer deletes the file: everything is gone; it comes back with other content.
    [notes reset];
    [NSFileManager.defaultManager removeItemAtURL:StoreFile(file) error:nil];
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:(@[@"a", @"b", @"d", @"own"])], "deleting the plist reports every key: %s", [[KeysOf(notes.last) componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK(store.dictionaryRepresentation.count == 0, "...and empties the store");
    [notes reset];
    WriteStoreFile(file, @{@"x": @1, @"y": @"two"}, YES);
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:(@[@"x", @"y"])] && [store longLongForKey:@"x"] == 1, "a new file brings its keys");

    // synchronize pulls pending external changes in synchronously (the notification is still delivered later).
    [notes reset];
    WriteStoreFile(file, @{@"x": @2, @"y": @"two"}, YES);
    [store synchronize];
    MCI_CHECK([store longLongForKey:@"x"] == 2, "synchronize applies a pending external change at once");
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:@[@"x"]], "...and reports it");

    // A local change waiting for its write and an external change made meanwhile are both kept.
    [notes reset];
    NSMutableDictionary *current = [[NSDictionary dictionaryWithContentsOfURL:StoreFile(file)] mutableCopy];
    current[@"fromOutside"] = @"external";
    WriteStoreFile(file, current, YES);
    [store setString:@"local" forKey:@"fromHere"];
    MCI_CHECK(WaitUntil(kWait, ^BOOL{
        NSDictionary *onDisk = [NSDictionary dictionaryWithContentsOfURL:StoreFile(file)];
        return [onDisk[@"fromHere"] isEqual:@"local"] && [onDisk[@"fromOutside"] isEqual:@"external"];
    }), "the file ends up with the external key and the local key");
    MCI_CHECK([[store stringForKey:@"fromOutside"] isEqualToString:@"external"] && [[store stringForKey:@"fromHere"] isEqualToString:@"local"], "...and so does the store");
    MCI_CHECK([notes waitForCount:1 timeout:kWait] && [KeysOf(notes.last) isEqualToArray:@[@"fromOutside"]], "only the external key is reported");

    // After the store has seen an external change, its own writes still go to the same file.
    [store setString:@"after" forKey:@"z"];
    [store synchronize];
    MCI_CHECK([[NSDictionary dictionaryWithContentsOfURL:StoreFile(file)][@"z"] isEqual:@"after"], "local writes keep working");
    [notes reset];
    MCI_CHECK(![notes waitForCount:1 timeout:1.2], "...and are not reported back");

    // The default store is watched too.
    NSUbiquitousKeyValueStore *defaults = NSUbiquitousKeyValueStore.defaultStore;
    Notes *defaultNotes = [[Notes alloc] initWithStore:defaults];
    [defaults synchronize];
    NSMutableDictionary *defaultContents = [[NSDictionary dictionaryWithContentsOfURL:StoreFile(@"default")] mutableCopy];
    defaultContents[@"external.default"] = @"set from outside";
    WriteStoreFile(@"default", defaultContents, YES);
    MCI_CHECK([defaultNotes waitForCount:1 timeout:kWait] && [KeysOf(defaultNotes.last) isEqualToArray:@[@"external.default"]] && [[defaults stringForKey:@"external.default"] isEqualToString:@"set from outside"],
              "the default store reports a change of default.plist");
    [defaults removeObjectForKey:@"external.default"];
    Clear(store);
    [store synchronize];
}

static void TestApplicationLifecycle(void) {
    MCI_SECTION("flush on backgrounding / termination");
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    NSURL *file = StoreFile(@"default");
    [store synchronize];
    for (NSString *name in @[@"UIApplicationDidEnterBackgroundNotification", @"UIApplicationWillTerminateNotification"]) {
        NSString *key = [@"lifecycle." stringByAppendingString:name];
        [store setString:@"buffered" forKey:key];
        // Posted synchronously, so the flush must be complete when the post returns (the debounce is 0.2s).
        dispatch_sync(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:name object:nil]; });
        MCI_CHECK([[NSDictionary dictionaryWithContentsOfURL:file][key] isEqual:@"buffered"], "%s flushes buffered writes immediately", name.UTF8String);
    }
}

void MCIRunTests(void) {
    ResetForTesting = dlsym(RTLD_DEFAULT, "MCIKeyValueStoreResetForTesting");
    // There is no iCloud download and the identity never changes, so only ServerChange and QuotaViolation can occur.
    __block int unexpectedReasons = 0;
    id reasonObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSUbiquitousKeyValueStoreDidChangeExternallyNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        NSInteger reason = [note.userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] integerValue];
        if (reason == NSUbiquitousKeyValueStoreInitialSyncChange || reason == NSUbiquitousKeyValueStoreAccountChange) unexpectedReasons++;
    }];
    TestIdentity();
    TestTypes();
    TestValidation();
    TestPersistence();
    TestThreading();
    TestKeyLimits();
    TestValueQuotas();
    TestExternalChanges();
    TestApplicationLifecycle();

    MCI_SECTION("reasons that have no local counterpart");
    MCI_CHECK(unexpectedReasons == 0, "InitialSyncChange / AccountChange were never posted (%d)", unexpectedReasons);
    [NSNotificationCenter.defaultCenter removeObserver:reasonObserver];
}
