// CloudKit replacement tests. Runs inside a simulator app that has NO iCloud entitlement.
// Without the dylib, the very first [CKContainer defaultContainer] kills the process.

#import <CloudKit/CloudKit.h>
#import <UIKit/UIKit.h>
#import <CoreData/CoreData.h>
#import <CoreLocation/CoreLocation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import "MCITest.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static const double kTimeout = 15;

#pragma mark - Helpers

static BOOL WaitFor(double seconds, BOOL (^condition)(void));

static CKContainer *Container(void) { return [CKContainer defaultContainer]; }
static CKDatabase *PrivateDB(void) { return Container().privateCloudDatabase; }
static CKDatabase *PublicDB(void) { return Container().publicCloudDatabase; }

static void AddAndWait(CKDatabase *db, CKDatabaseOperation *op) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    op.completionBlock = ^{ dispatch_semaphore_signal(done); };
    [db addOperation:op];
    MCI_CHECK(MCIWait(done, kTimeout), "%s finished", NSStringFromClass([op class]).UTF8String);
}

static CKRecordZoneID *ZoneID(NSString *name) {
    return [[CKRecordZoneID alloc] initWithZoneName:name ownerName:CKCurrentUserDefaultName];
}

static CKRecordID *RecordID(NSString *name, CKRecordZoneID *zone) {
    return zone ? [[CKRecordID alloc] initWithRecordName:name zoneID:zone] : [[CKRecordID alloc] initWithRecordName:name];
}

static NSError *ItemError(NSError *error, id itemID) {
    return error.userInfo[CKPartialErrorsByItemIDKey][itemID];
}

static void CreateZone(CKDatabase *db, CKRecordZoneID *zoneID) {
    CKModifyRecordZonesOperation *op = [[CKModifyRecordZonesOperation alloc] initWithRecordZonesToSave:@[[[CKRecordZone alloc] initWithZoneID:zoneID]] recordZoneIDsToDelete:nil];
    __block NSError *error = nil;
    op.modifyRecordZonesCompletionBlock = ^(NSArray *saved, NSArray *deleted, NSError *e) { error = e; };
    AddAndWait(db, op);
    MCI_CHECK(error == nil, "zone %s created", zoneID.zoneName.UTF8String);
}

typedef NSDictionary<NSString *, id> Result;

/// @{ saved, deleted, error, perSave (id -> CKRecord|NSError), perComplete (id -> CKRecord|NSError) }
static Result *Modify(CKDatabase *db, NSArray<CKRecord *> *save, NSArray<CKRecordID *> *del, CKRecordSavePolicy policy, BOOL atomic) {
    CKModifyRecordsOperation *op = [[CKModifyRecordsOperation alloc] initWithRecordsToSave:save recordIDsToDelete:del];
    op.savePolicy = policy;
    op.atomic = atomic;
    NSMutableDictionary *perSave = [NSMutableDictionary dictionary], *perComplete = [NSMutableDictionary dictionary];
    __block Result *out = nil;
    op.perRecordSaveBlock = ^(CKRecordID *rid, CKRecord *rec, NSError *err) { perSave[rid] = rec ?: err; };
    op.perRecordCompletionBlock = ^(CKRecord *rec, NSError *err) { perComplete[rec.recordID] = err ?: (id)rec; };
    op.modifyRecordsCompletionBlock = ^(NSArray *saved, NSArray *deleted, NSError *err) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        if (saved) d[@"saved"] = saved;
        if (deleted) d[@"deleted"] = deleted;
        if (err) d[@"error"] = err;
        d[@"perSave"] = perSave;
        d[@"perComplete"] = perComplete;
        out = d;
    };
    AddAndWait(db, op);
    return out;
}

static Result *Save(CKDatabase *db, NSArray<CKRecord *> *records) {
    return Modify(db, records, nil, CKRecordSaveIfServerRecordUnchanged, YES);
}

static CKRecord *SaveOne(CKDatabase *db, CKRecord *record) {
    return [Save(db, @[record])[@"saved"] firstObject];
}

/// @{ records (id -> CKRecord), error }
static Result *Fetch(CKDatabase *db, NSArray<CKRecordID *> *ids, NSArray<NSString *> *keys) {
    CKFetchRecordsOperation *op = [[CKFetchRecordsOperation alloc] initWithRecordIDs:ids];
    op.desiredKeys = keys;
    __block Result *out = nil;
    op.fetchRecordsCompletionBlock = ^(NSDictionary *records, NSError *err) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        if (records) d[@"records"] = records;
        if (err) d[@"error"] = err;
        out = d;
    };
    AddAndWait(db, op);
    return out;
}

static CKRecord *FetchOne(CKDatabase *db, CKRecordID *rid) {
    return Fetch(db, @[rid], nil)[@"records"][rid];
}

/// Runs a query to completion following cursors; returns @{ records, pages (NSArray<NSNumber>), error }.
static Result *Query(CKDatabase *db, CKQuery *query, CKRecordZoneID *zone, NSUInteger limit, NSArray<NSString *> *keys) {
    NSMutableArray *records = [NSMutableArray array], *pages = [NSMutableArray array];
    __block NSError *error = nil;
    CKQueryOperation *op = [[CKQueryOperation alloc] initWithQuery:query];
    while (op) {
        op.zoneID = zone;
        op.resultsLimit = limit;
        op.desiredKeys = keys;
        __block NSUInteger inPage = 0;
        __block CKQueryCursor *cursor = nil;
        op.recordMatchedBlock = ^(CKRecordID *rid, CKRecord *rec, NSError *err) { inPage++; if (rec) [records addObject:rec]; };
        op.queryCompletionBlock = ^(CKQueryCursor *c, NSError *err) { cursor = c; error = err; };
        AddAndWait(db, op);
        [pages addObject:@(inPage)];
        op = cursor && !error ? [[CKQueryOperation alloc] initWithCursor:cursor] : nil;
    }
    NSMutableDictionary *d = [@{ @"records": records, @"pages": pages } mutableCopy];
    if (error) d[@"error"] = error;
    return d;
}

static NSArray<NSString *> *Names(NSArray<CKRecord *> *records) {
    NSMutableArray *names = [NSMutableArray array];
    for (CKRecord *r in records) [names addObject:r.recordID.recordName];
    return names;
}

/// One zone's change feed, following moreComing manually or automatically.
static Result *ZoneChanges(CKDatabase *db, CKRecordZoneID *zone, CKServerChangeToken *token, NSUInteger limit, BOOL fetchAll, NSArray<NSString *> *keys) {
    CKFetchRecordZoneChangesConfiguration *config = [CKFetchRecordZoneChangesConfiguration new];
    config.previousServerChangeToken = token;
    config.resultsLimit = limit;
    config.desiredKeys = keys;
    CKFetchRecordZoneChangesOperation *op = [[CKFetchRecordZoneChangesOperation alloc] initWithRecordZoneIDs:@[zone] configurationsByRecordZoneID:@{ zone: config }];
    op.fetchAllChanges = fetchAll;
    NSMutableArray *changed = [NSMutableArray array], *deleted = [NSMutableArray array];
    __block CKServerChangeToken *newToken = nil;
    __block BOOL more = NO;
    __block NSError *zoneError = nil, *opError = nil;
    __block int tokenCallbacks = 0;
    op.recordWasChangedBlock = ^(CKRecordID *rid, CKRecord *rec, NSError *err) { if (rec) [changed addObject:rec]; };
    op.recordWithIDWasDeletedBlock = ^(CKRecordID *rid, CKRecordType type) { [deleted addObject:@{ @"id": rid, @"type": type }]; };
    op.recordZoneChangeTokensUpdatedBlock = ^(CKRecordZoneID *z, CKServerChangeToken *t, NSData *d) { tokenCallbacks++; };
    op.recordZoneFetchCompletionBlock = ^(CKRecordZoneID *z, CKServerChangeToken *t, NSData *d, BOOL moreComing, NSError *err) { newToken = t; more = moreComing; zoneError = err; };
    op.fetchRecordZoneChangesCompletionBlock = ^(NSError *err) { opError = err; };
    AddAndWait(db, op);
    NSMutableDictionary *d = [@{ @"changed": changed, @"deleted": deleted, @"more": @(more), @"tokenCallbacks": @(tokenCallbacks) } mutableCopy];
    if (newToken) d[@"token"] = newToken;
    if (zoneError) d[@"zoneError"] = zoneError;
    if (opError) d[@"error"] = opError;
    return d;
}

static CKServerChangeToken *RoundTrip(CKServerChangeToken *token) {
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:token requiringSecureCoding:YES error:NULL];
    return [NSKeyedUnarchiver unarchivedObjectOfClass:[CKServerChangeToken class] fromData:data error:NULL];
}

#pragma mark - Tests

static void TestContainerAndAccount(void) {
    MCI_SECTION("container and account");
    CKContainer *container = Container();
    MCI_CHECK(container != nil, "defaultContainer works without the iCloud entitlement");
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    MCI_CHECK([container.containerIdentifier isEqualToString:[@"iCloud." stringByAppendingString:bundleID]], "default identifier is iCloud.<bundle id> (%s)", container.containerIdentifier.UTF8String);
    CKContainer *other = [CKContainer containerWithIdentifier:@"iCloud.com.example.other"];
    MCI_CHECK([other.containerIdentifier isEqualToString:@"iCloud.com.example.other"], "containerWithIdentifier honours the identifier");
    MCI_CHECK(other == [CKContainer containerWithIdentifier:@"iCloud.com.example.other"], "containers are cached per identifier");
    MCI_CHECK(container == [CKContainer defaultContainer], "defaultContainer is a singleton");
    MCI_CHECK(container.privateCloudDatabase.databaseScope == CKDatabaseScopePrivate, "private database scope");
    MCI_CHECK(container.publicCloudDatabase.databaseScope == CKDatabaseScopePublic, "public database scope");
    MCI_CHECK(container.sharedCloudDatabase.databaseScope == CKDatabaseScopeShared, "shared database scope");
    MCI_CHECK([container databaseWithDatabaseScope:CKDatabaseScopePublic] == container.publicCloudDatabase, "databaseWithDatabaseScope:");

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block CKAccountStatus status = CKAccountStatusCouldNotDetermine;
    [container accountStatusWithCompletionHandler:^(CKAccountStatus s, NSError *e) { status = s; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && status == CKAccountStatusAvailable, "account status is available");

    __block CKRecordID *userID = nil;
    [container fetchUserRecordIDWithCompletionHandler:^(CKRecordID *rid, NSError *e) { userID = rid; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && userID.recordName.length > 0, "user record id: %s", userID.recordName.UTF8String);

    CKFetchRecordsOperation *current = [CKFetchRecordsOperation fetchCurrentUserRecordOperation];
    __block CKRecord *userRecord = nil;
    current.perRecordCompletionBlock = ^(CKRecord *r, CKRecordID *rid, NSError *e) { userRecord = r; };
    AddAndWait(PrivateDB(), current);
    MCI_CHECK([userRecord.recordType isEqualToString:CKRecordTypeUserRecord], "fetchCurrentUserRecordOperation returns the user record");
}

static void TestZones(void) {
    MCI_SECTION("zones");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *notes = ZoneID(@"Notes");
    CreateZone(db, notes);

    CKFetchRecordZonesOperation *all = [CKFetchRecordZonesOperation fetchAllRecordZonesOperation];
    __block NSDictionary *zones = nil;
    all.fetchRecordZonesCompletionBlock = ^(NSDictionary *z, NSError *e) { zones = z; };
    AddAndWait(db, all);
    MCI_CHECK(zones[notes] != nil, "fetch all zones lists the new zone");
    MCI_CHECK(zones[[CKRecordZone defaultRecordZone].zoneID] != nil, "fetch all zones lists the default zone");
    MCI_CHECK(([(CKRecordZone *)zones[notes] capabilities] & CKRecordZoneCapabilityFetchChanges) != 0, "custom zone supports change fetching");

    CKRecord *orphan = [[CKRecord alloc] initWithRecordType:@"Note" recordID:RecordID(@"orphan", ZoneID(@"NoSuchZone"))];
    orphan[@"title"] = @"x";
    Result *r = Save(db, @[orphan]);
    NSError *item = ItemError(r[@"error"], orphan.recordID);
    MCI_CHECK([r[@"error"] code] == CKErrorPartialFailure, "saving into a missing zone fails as partial failure");
    MCI_CHECK(item.code == CKErrorZoneNotFound, "... with CKErrorZoneNotFound for the record (got %ld)", (long)item.code);

    CKFetchRecordZonesOperation *missing = [[CKFetchRecordZonesOperation alloc] initWithRecordZoneIDs:@[ZoneID(@"Nope")]];
    __block NSError *missingError = nil;
    missing.fetchRecordZonesCompletionBlock = ^(NSDictionary *z, NSError *e) { missingError = e; };
    AddAndWait(db, missing);
    MCI_CHECK(ItemError(missingError, ZoneID(@"Nope")).code == CKErrorZoneNotFound, "fetching a missing zone reports zoneNotFound");
}

static void TestRecordLifecycle(void) {
    MCI_SECTION("record lifecycle, conflicts and save policies");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Notes");

    CKRecord *note = [[CKRecord alloc] initWithRecordType:@"Note" recordID:RecordID(@"note-1", zone)];
    note[@"title"] = @"First";
    note[@"body"] = @"Hello iCloud";
    note[@"count"] = @7;
    note[@"when"] = [NSDate dateWithTimeIntervalSince1970:1700000000];
    note[@"tags"] = @[@"a", @"b"];
    note[@"blob"] = [@"bytes" dataUsingEncoding:NSUTF8StringEncoding];
    note[@"where"] = [[CLLocation alloc] initWithLatitude:42.69 longitude:23.32];
    note[@"owner"] = [[CKReference alloc] initWithRecordID:RecordID(@"someone", zone) action:CKReferenceActionNone];

    Result *saveResult = Save(db, @[note]);
    CKRecord *saved = [saveResult[@"saved"] firstObject];
    MCI_CHECK(saved != nil && saveResult[@"error"] == nil, "record saved without error");
    MCI_CHECK(saved.recordChangeTag.length > 0, "server assigned a recordChangeTag");
    MCI_CHECK(saved.creationDate && fabs([saved.creationDate timeIntervalSinceNow]) < 10, "server assigned creationDate");
    MCI_CHECK(saved.modificationDate != nil, "server assigned modificationDate");
    MCI_CHECK(saved.creatorUserRecordID != nil && saved.lastModifiedUserRecordID != nil, "creator / last modifier set");
    MCI_CHECK(saved.changedKeys.count == 0, "saved record comes back clean (no changedKeys)");
    MCI_CHECK([saved[@"title"] isEqual:@"First"] && [saved[@"count"] isEqual:@7], "values round-trip");
    MCI_CHECK([saved[@"tags"] isEqual:(@[@"a", @"b"])], "arrays round-trip");
    MCI_CHECK([saved[@"blob"] isEqual:[@"bytes" dataUsingEncoding:NSUTF8StringEncoding]], "data round-trips");
    MCI_CHECK([(CLLocation *)saved[@"where"] coordinate].latitude == 42.69, "locations round-trip");
    MCI_CHECK([[(CKReference *)saved[@"owner"] recordID].recordName isEqual:@"someone"], "references round-trip");
    MCI_CHECK([saveResult[@"perSave"][note.recordID] isKindOfClass:[CKRecord class]], "perRecordSaveBlock delivered the saved record");
    MCI_CHECK([saveResult[@"perComplete"][note.recordID] isKindOfClass:[CKRecord class]], "perRecordCompletionBlock delivered the saved record");
    MCI_CHECK(note.recordChangeTag == nil, "the record the app passed in is left untouched");

    CKRecord *fetched = FetchOne(db, note.recordID);
    MCI_CHECK([fetched.recordChangeTag isEqual:saved.recordChangeTag], "fetch returns the same change tag");
    MCI_CHECK(fetched.changedKeys.count == 0, "fetched record has no changedKeys");
    MCI_CHECK([fetched[@"when"] isEqual:note[@"when"]], "dates round-trip");

    CKRecord *partial = Fetch(db, @[note.recordID], @[@"title"])[@"records"][note.recordID];
    MCI_CHECK([partial.allKeys isEqual:@[@"title"]], "desiredKeys limits the fields (%s)", [partial.allKeys componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(partial.changedKeys.count == 0, "a partial fetch does not look modified");

    Result *missing = Fetch(db, @[RecordID(@"ghost", zone)], nil);
    MCI_CHECK([missing[@"error"] code] == CKErrorPartialFailure && ItemError(missing[@"error"], RecordID(@"ghost", zone)).code == CKErrorUnknownItem, "fetching a missing record reports unknownItem");

    // Update from the fetched record: allowed, bumps the tag, keeps the untouched fields.
    fetched[@"title"] = @"Second";
    CKRecord *updated = SaveOne(db, fetched);
    MCI_CHECK(updated && ![updated.recordChangeTag isEqual:saved.recordChangeTag], "update produces a new change tag");
    MCI_CHECK([updated[@"title"] isEqual:@"Second"] && [updated[@"body"] isEqual:@"Hello iCloud"], "update keeps unchanged fields");
    MCI_CHECK([updated.creationDate isEqual:saved.creationDate], "creationDate survives an update");
    MCI_CHECK([updated.modificationDate compare:saved.modificationDate] != NSOrderedAscending, "modificationDate moves forward");

    // Stale copy: classic serverRecordChanged conflict.
    CKRecord *stale = [saved copy];
    stale[@"title"] = @"Stale edit";
    Result *conflict = Save(db, @[stale]);
    NSError *conflictError = ItemError(conflict[@"error"], stale.recordID);
    MCI_CHECK(conflictError.code == CKErrorServerRecordChanged, "stale save -> CKErrorServerRecordChanged (got %ld)", (long)conflictError.code);
    CKRecord *serverRecord = conflictError.userInfo[CKRecordChangedErrorServerRecordKey];
    MCI_CHECK([serverRecord[@"title"] isEqual:@"Second"], "conflict error carries the server record");
    MCI_CHECK([conflictError.userInfo[CKRecordChangedErrorClientRecordKey][@"title"] isEqual:@"Stale edit"], "conflict error carries the client record");
    MCI_CHECK([conflict[@"perSave"][stale.recordID] isKindOfClass:[NSError class]], "perRecordSaveBlock got the conflict");

    // The error also names the ancestor: the version the stale edit was based on (what a 3-way merge needs).
    CKRecord *ancestor = conflictError.userInfo[CKRecordChangedErrorAncestorRecordKey];
    MCI_CHECK(ancestor != nil, "conflict error carries the ancestor record");
    MCI_CHECK([ancestor.recordChangeTag isEqual:saved.recordChangeTag] && [ancestor[@"title"] isEqual:@"First"], "... which is the version the client edited (title 'First')");
    MCI_CHECK(![serverRecord.recordChangeTag isEqual:ancestor.recordChangeTag], "... and differs from the server record");

    // Resolving the conflict the usual way: write onto the server record and save again.
    serverRecord[@"title"] = @"Merged";
    CKRecord *merged = SaveOne(db, serverRecord);
    MCI_CHECK([merged[@"title"] isEqual:@"Merged"], "saving the server record resolves the conflict");

    // changedKeys policy: a stale copy only overwrites what it changed.
    CKRecord *stale2 = [saved copy];
    stale2[@"count"] = @99;
    Result *changedKeys = Modify(db, @[stale2], nil, CKRecordSaveChangedKeys, YES);
    CKRecord *afterChanged = [changedKeys[@"saved"] firstObject];
    MCI_CHECK([afterChanged[@"count"] isEqual:@99] && [afterChanged[@"title"] isEqual:@"Merged"], "CKRecordSaveChangedKeys merges onto the server record");

    // allKeys policy: the client record replaces the server record entirely.
    CKRecord *replacement = [[CKRecord alloc] initWithRecordType:@"Note" recordID:note.recordID];
    replacement[@"title"] = @"Replaced";
    Result *allKeys = Modify(db, @[replacement], nil, CKRecordSaveAllKeys, YES);
    CKRecord *afterAll = [allKeys[@"saved"] firstObject];
    MCI_CHECK([afterAll[@"title"] isEqual:@"Replaced"] && afterAll[@"body"] == nil, "CKRecordSaveAllKeys drops fields the client record lacks");

    // A brand new object reusing an existing name under the default policy is a conflict too.
    CKRecord *dup = [[CKRecord alloc] initWithRecordType:@"Note" recordID:note.recordID];
    dup[@"title"] = @"dup";
    MCI_CHECK(ItemError(Save(db, @[dup])[@"error"], dup.recordID).code == CKErrorServerRecordChanged, "new record with an existing name conflicts");

    // Atomic batches.
    CKRecord *good = [[CKRecord alloc] initWithRecordType:@"Note" recordID:RecordID(@"atomic-good", zone)];
    CKRecord *bad = [[CKRecord alloc] initWithRecordType:@"Note" recordID:RecordID(@"atomic-bad", ZoneID(@"NoSuchZone"))];
    Result *atomic = Modify(db, @[good, bad], nil, CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(ItemError(atomic[@"error"], good.recordID).code == CKErrorBatchRequestFailed, "atomic: the good record is rolled back (batchRequestFailed)");
    MCI_CHECK(ItemError(Fetch(db, @[good.recordID], nil)[@"error"], good.recordID).code == CKErrorUnknownItem, "atomic: nothing was saved");
    Result *nonAtomic = Modify(db, @[good, bad], nil, CKRecordSaveIfServerRecordUnchanged, NO);
    MCI_CHECK([Names(nonAtomic[@"saved"]) isEqual:@[@"atomic-good"]], "non-atomic: the good record is saved, the bad one is not");

    // Deletes.
    Result *del = Modify(db, nil, @[note.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK([del[@"deleted"] isEqual:@[note.recordID]] && del[@"error"] == nil, "record deleted");
    MCI_CHECK(ItemError(Fetch(db, @[note.recordID], nil)[@"error"], note.recordID).code == CKErrorUnknownItem, "deleted record is gone");
    MCI_CHECK(Modify(db, nil, @[note.recordID], CKRecordSaveIfServerRecordUnchanged, YES)[@"error"] == nil, "deleting twice is not an error");

    // Default zone.
    CKRecord *inDefault = [[CKRecord alloc] initWithRecordType:@"Note"];
    inDefault[@"title"] = @"default zone";
    CKRecord *savedDefault = SaveOne(db, inDefault);
    MCI_CHECK(savedDefault && [savedDefault.recordID.zoneID.zoneName isEqual:CKRecordZoneDefaultName], "records can live in the default zone");
}

static void TestServerLimits(void) {
    MCI_SECTION("server limits");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Limits");
    CreateZone(db, zone);
    NSMutableArray *many = [NSMutableArray array];
    for (int i = 0; i < 401; i++) [many addObject:[[CKRecord alloc] initWithRecordType:@"Bulk" recordID:RecordID([NSString stringWithFormat:@"bulk-%d", i], zone)]];
    Result *tooMany = Modify(db, many, nil, CKRecordSaveIfServerRecordUnchanged, NO);
    MCI_CHECK([tooMany[@"error"] code] == CKErrorLimitExceeded && tooMany[@"saved"] == nil, "401 records in one operation is limitExceeded, and nothing is saved");
    MCI_CHECK(FetchOne(db, RecordID(@"bulk-0", zone)) == nil, "...not even the first batch of them");
    Result *enough = Modify(db, [many subarrayWithRange:NSMakeRange(0, 400)], nil, CKRecordSaveIfServerRecordUnchanged, NO);
    MCI_CHECK(enough[@"error"] == nil && [enough[@"saved"] count] == 400, "400 records are accepted");
    NSMutableArray *ids = [NSMutableArray array];
    for (int i = 0; i < 401; i++) [ids addObject:RecordID([NSString stringWithFormat:@"bulk-%d", i], zone)];
    MCI_CHECK([Fetch(db, ids, nil)[@"error"] code] == CKErrorLimitExceeded, "fetching 401 record IDs is limitExceeded too");

    CKRecord *big = [[CKRecord alloc] initWithRecordType:@"Big" recordID:RecordID(@"big", zone)];
    big[@"blob"] = [NSMutableData dataWithLength:1100 * 1024];
    Result *tooBig = Save(db, @[big]);
    MCI_CHECK(ItemError(tooBig[@"error"], big.recordID).code == CKErrorLimitExceeded, "a record over 1 MB is limitExceeded");
    big[@"blob"] = [NSMutableData dataWithLength:900 * 1024];
    MCI_CHECK(SaveOne(db, big) != nil, "...and one under 1 MB is fine");
    NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"limits-asset.bin"]];
    [[NSMutableData dataWithLength:3 * 1024 * 1024] writeToURL:file atomically:YES];
    CKRecord *withAsset = [[CKRecord alloc] initWithRecordType:@"Big" recordID:RecordID(@"with-asset", zone)];
    withAsset[@"file"] = [[CKAsset alloc] initWithFileURL:file];
    MCI_CHECK(SaveOne(db, withAsset) != nil, "assets do not count towards the record size");
}

static void TestConvenienceAPI(void) {
    MCI_SECTION("convenience API (saveRecord:, fetchRecordWithID:, ...)");
    CKDatabase *db = PrivateDB();
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    CKRecordID *rid = RecordID(@"conv-1", nil);
    CKRecord *record = [[CKRecord alloc] initWithRecordType:@"Conv" recordID:rid];
    record[@"v"] = @1;

    __block CKRecord *saved = nil; __block NSError *error = nil;
    [db saveRecord:record completionHandler:^(CKRecord *r, NSError *e) { saved = r; error = e; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && saved && !error, "saveRecord:completionHandler:");

    __block CKRecord *fetched = nil;
    [db fetchRecordWithID:rid completionHandler:^(CKRecord *r, NSError *e) { fetched = r; error = e; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && [fetched[@"v"] isEqual:@1], "fetchRecordWithID:completionHandler:");

    [db fetchRecordWithID:RecordID(@"conv-missing", nil) completionHandler:^(CKRecord *r, NSError *e) { fetched = r; error = e; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && !fetched && error.code == CKErrorUnknownItem, "convenience fetch unwraps the item error (unknownItem)");

    CKRecord *dup = [[CKRecord alloc] initWithRecordType:@"Conv" recordID:rid];
    [db saveRecord:dup completionHandler:^(CKRecord *r, NSError *e) { error = e; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && error.code == CKErrorServerRecordChanged, "convenience save unwraps serverRecordChanged");

    __block NSArray *results = nil;
    CKQuery *query = [[CKQuery alloc] initWithRecordType:@"Conv" predicate:[NSPredicate predicateWithValue:YES]];
    [db performQuery:query inZoneWithID:nil completionHandler:^(NSArray *r, NSError *e) { results = r; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && results.count == 1, "performQuery:inZoneWithID:completionHandler:");

    __block CKRecordID *deleted = nil;
    [db deleteRecordWithID:rid completionHandler:^(CKRecordID *r, NSError *e) { deleted = r; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && [deleted isEqual:rid], "deleteRecordWithID:completionHandler:");

    __block NSArray *zones = nil;
    [db fetchAllRecordZonesWithCompletionHandler:^(NSArray *z, NSError *e) { zones = z; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && zones.count >= 2, "fetchAllRecordZonesWithCompletionHandler:");

    __block CKRecordZone *zone = nil;
    [db saveRecordZone:[[CKRecordZone alloc] initWithZoneName:@"ConvZone"] completionHandler:^(CKRecordZone *z, NSError *e) { zone = z; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && zone, "saveRecordZone:completionHandler:");
    __block CKRecordZoneID *deletedZone = nil;
    [db deleteRecordZoneWithID:zone.zoneID completionHandler:^(CKRecordZoneID *z, NSError *e) { deletedZone = z; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, kTimeout) && deletedZone, "deleteRecordZoneWithID:completionHandler:");
}

static void TestQueries(void) {
    MCI_SECTION("queries");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Notes");
    NSArray *names = @[@"apple", @"apricot", @"banana", @"cherry", @"avocado"];
    NSMutableArray *records = [NSMutableArray array];
    for (NSUInteger i = 0; i < names.count; i++) {
        CKRecord *r = [[CKRecord alloc] initWithRecordType:@"Item" recordID:RecordID([@"item-" stringByAppendingString:names[i]], zone)];
        r[@"name"] = names[i];
        r[@"rank"] = @(i + 1);
        r[@"tags"] = i % 2 ? @[@"odd"] : @[@"even", @"x"];
        [records addObject:r];
    }
    MCI_CHECK([Save(db, records)[@"saved"] count] == 5, "5 items saved");

    CKQuery *all = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithValue:YES]];
    MCI_CHECK([Query(db, all, zone, 0, nil)[@"records"] count] == 5, "TRUEPREDICATE returns everything");
    CKQuery *prefix = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithFormat:@"name BEGINSWITH %@", @"a"]];
    MCI_CHECK([Query(db, prefix, zone, 0, nil)[@"records"] count] == 3, "BEGINSWITH");
    CKQuery *range = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithFormat:@"rank > %d AND rank < %d", 2, 5]];
    MCI_CHECK([Names(Query(db, range, zone, 0, nil)[@"records"]) isEqual:(@[@"item-banana", @"item-cherry"])], "numeric range predicate");
    CKQuery *anyTag = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithFormat:@"ANY tags == %@", @"odd"]];
    MCI_CHECK([Query(db, anyTag, zone, 0, nil)[@"records"] count] == 2, "ANY list-field predicate");
    CKQuery *byRecordName = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithFormat:@"recordID == %@", RecordID(@"item-cherry", zone)]];
    MCI_CHECK([Query(db, byRecordName, zone, 0, nil)[@"records"] count] == 1, "recordID predicate");

    CKQuery *sorted = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithValue:YES]];
    sorted.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"rank" ascending:NO]];
    NSArray *sortedNames = [Query(db, sorted, zone, 0, nil)[@"records"] valueForKeyPath:@"recordID.recordName"];
    MCI_CHECK([sortedNames.firstObject isEqual:@"item-avocado"] && [sortedNames.lastObject isEqual:@"item-apple"], "sort descriptors (rank desc)");
    CKQuery *byCreation = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithValue:YES]];
    byCreation.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:YES]];
    MCI_CHECK([Query(db, byCreation, zone, 0, nil)[@"records"] count] == 5, "sorting by creationDate works");

    Result *paged = Query(db, sorted, zone, 2, nil);
    MCI_CHECK([paged[@"pages"] isEqual:(@[@2, @2, @1])], "resultsLimit pages through cursors (%s)", [[paged[@"pages"] componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK([[paged[@"records"] valueForKeyPath:@"recordID.recordName"] isEqual:sortedNames], "cursor pages keep the sort order");

    Result *keyed = Query(db, all, zone, 0, @[@"name"]);
    MCI_CHECK([[keyed[@"records"] firstObject] allKeys].count == 1, "desiredKeys applies to query results");

    CKQuery *unknownType = [[CKQuery alloc] initWithRecordType:@"NeverSeen" predicate:[NSPredicate predicateWithValue:YES]];
    Result *none = Query(db, unknownType, zone, 0, nil);
    MCI_CHECK([none[@"records"] count] == 0 && none[@"error"] == nil, "unknown record type yields an empty result");

    // zoneID nil on the private database searches every zone.
    CKRecord *inDefault = [[CKRecord alloc] initWithRecordType:@"Item" recordID:RecordID(@"item-default", nil)];
    inDefault[@"name"] = @"zebra"; inDefault[@"rank"] = @6;
    SaveOne(db, inDefault);
    MCI_CHECK([Query(db, all, nil, 0, nil)[@"records"] count] == 6, "zoneID nil searches all zones of the private database");
    MCI_CHECK([Query(db, all, [CKRecordZone defaultRecordZone].zoneID, 0, nil)[@"records"] count] == 1, "zoneID restricts to one zone");

    CKQuery *bad = [[CKQuery alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithFormat:@"FUNCTION(name, 'nonexistentSelector') == 1"]];
    Result *badResult = Query(db, bad, zone, 0, nil);
    MCI_CHECK([badResult[@"error"] code] == CKErrorInvalidArguments, "an unevaluable predicate reports invalidArguments instead of crashing");
}

static void TestServerSideQueryFeatures(void) {
    MCI_SECTION("server-side query features (case-insensitivity, full-text, distance, now, tokenize)");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Notes");

    NSArray<NSDictionary *> *docs = @[
        @{ @"id": @"doc-fox",  @"title": @"Quick Brown Fox", @"body": @"jumps over the fence" },
        @{ @"id": @"doc-dog",  @"title": @"Lazy dog",        @"body": @"sleeps all day" },
        @{ @"id": @"doc-cafe", @"title": @"Caf\u00e9 Ol\u00e9", @"body": @"the menu" },
    ];
    NSMutableArray *records = [NSMutableArray array];
    for (NSDictionary *d in docs) {
        CKRecord *r = [[CKRecord alloc] initWithRecordType:@"Doc" recordID:RecordID(d[@"id"], zone)];
        r[@"title"] = d[@"title"];
        r[@"body"] = d[@"body"];
        r[@"expires"] = [d[@"id"] isEqual:@"doc-dog"] ? [NSDate dateWithTimeIntervalSinceNow:3600] : [NSDate dateWithTimeIntervalSinceNow:-3600];
        [records addObject:r];
    }
    MCI_CHECK([Save(db, records)[@"saved"] count] == 3, "3 documents saved");
    NSArray *(^run)(NSString *, ...) = ^NSArray *(NSString *format, ...) {
        va_list args; va_start(args, format);
        NSPredicate *p = [NSPredicate predicateWithFormat:format arguments:args];
        va_end(args);
        CKQuery *q = [[CKQuery alloc] initWithRecordType:@"Doc" predicate:p];
        Result *r = Query(db, q, zone, 0, nil);
        return r[@"error"] ? @[@"ERROR"] : [[Names(r[@"records"]) sortedArrayUsingSelector:@selector(compare:)] copy];
    };

    MCI_CHECK([run(@"title == 'QUICK BROWN FOX'") isEqual:@[@"doc-fox"]], "string equality is case-insensitive");
    MCI_CHECK([run(@"title IN { 'lazy DOG', 'nothing' }") isEqual:@[@"doc-dog"]], "IN is case-insensitive");
    MCI_CHECK([run(@"ANY { 'LAZY DOG', 'zzz' } == title") isEqual:@[@"doc-dog"]], "ANY { list } == field is case-insensitive");
    MCI_CHECK([run(@"title BEGINSWITH 'Quick'") isEqual:@[@"doc-fox"]], "BEGINSWITH matches the exact case");
    MCI_CHECK([run(@"title BEGINSWITH 'quick'") count] == 0, "BEGINSWITH is case-sensitive");

    MCI_CHECK([run(@"self contains 'quick'") isEqual:@[@"doc-fox"]], "full-text: a word in a field");
    MCI_CHECK([run(@"self contains 'FENCE'") isEqual:@[@"doc-fox"]], "full-text: any string field, case-insensitive");
    MCI_CHECK([run(@"self contains 'qui'") count] == 0, "full-text: whole words, not substrings");
    MCI_CHECK(([run(@"self contains 'quick lazy'") isEqual:(@[@"doc-dog", @"doc-fox"])]), "full-text: several tokens match either");
    MCI_CHECK([run(@"self contains 'quick' AND self contains 'fence'") isEqual:@[@"doc-fox"]], "full-text: AND needs every token");
    MCI_CHECK([run(@"self contains 'quick' AND self contains 'lazy'") count] == 0, "full-text: AND of tokens in different records is empty");
    MCI_CHECK([run(@"self contains 'cafe OLE'") isEqual:@[@"doc-cafe"]], "full-text: diacritic-insensitive");
    MCI_CHECK([run(@"self contains %@", @"sleeps") isEqual:@[@"doc-dog"]], "full-text works with a substituted argument");
    MCI_CHECK([run(@"self contains 'doc'") count] == 0, "full-text does not search the record name");

    MCI_CHECK(([run(@"expires < now()") isEqual:(@[@"doc-cafe", @"doc-fox"])]), "now(): expired documents");
    MCI_CHECK([run(@"expires > now()") isEqual:@[@"doc-dog"]], "now(): documents that have not expired");
    MCI_CHECK([run(@"creationDate <= now()") count] == 3, "now() against a system field");

    // tokenize:using: turns a string into word tokens, so a word can be matched exactly.
    NSArray *tokenized = nil;
    @try { tokenized = run(@"ANY tokenize:using:(title, 'cd') == 'fox'"); } @catch (NSException *e) { tokenized = @[[@"THREW " stringByAppendingString:e.reason ?: @"?"]]; }
    MCI_CHECK([tokenized isEqual:@[@"doc-fox"]], "tokenize:using: (%s)", [[tokenized componentsJoinedByString:@","] UTF8String]);

    // Locations.
    CLLocation *centre = [[CLLocation alloc] initWithLatitude:42.6977 longitude:23.3219];     // Sofia
    NSDictionary<NSString *, CLLocation *> *places = @{
        @"place-centre":  centre,
        @"place-boyana":  [[CLLocation alloc] initWithLatitude:42.6446 longitude:23.2663],    // ~7 km away
        @"place-plovdiv": [[CLLocation alloc] initWithLatitude:42.1354 longitude:24.7453],    // ~130 km away
    };
    NSMutableArray *placeRecords = [NSMutableArray array];
    for (NSString *name in places) {
        CKRecord *r = [[CKRecord alloc] initWithRecordType:@"Place" recordID:RecordID(name, zone)];
        r[@"location"] = places[name];
        r[@"name"] = name;
        [placeRecords addObject:r];
    }
    Save(db, placeRecords);
    NSArray *(^near)(double) = ^NSArray *(double meters) {
        CKQuery *q = [[CKQuery alloc] initWithRecordType:@"Place" predicate:[NSPredicate predicateWithFormat:@"distanceToLocation:fromLocation:(location, %@) < %f", centre, meters]];
        Result *r = Query(db, q, zone, 0, nil);
        return r[@"error"] ? @[@"ERROR"] : [[Names(r[@"records"]) sortedArrayUsingSelector:@selector(compare:)] copy];
    };
    MCI_CHECK([near(1000) isEqual:@[@"place-centre"]], "distanceToLocation: within 1 km");
    MCI_CHECK(([near(10000) isEqual:(@[@"place-boyana", @"place-centre"])]), "distanceToLocation: within 10 km");
    MCI_CHECK([near(200000) count] == 3, "distanceToLocation: within 200 km");
    CKQuery *combined = [[CKQuery alloc] initWithRecordType:@"Place" predicate:[NSPredicate predicateWithFormat:@"distanceToLocation:fromLocation:(location, %@) < %f AND name == %@", centre, 10000.0, @"PLACE-BOYANA"]];
    MCI_CHECK([Names(Query(db, combined, zone, 0, nil)[@"records"]) isEqual:@[@"place-boyana"]], "distance combined with another condition");

    CKQuery *byDistance = [[CKQuery alloc] initWithRecordType:@"Place" predicate:[NSPredicate predicateWithValue:YES]];
    byDistance.sortDescriptors = @[[[CKLocationSortDescriptor alloc] initWithKey:@"location" relativeLocation:centre]];
    NSArray *sortedPlaces = Names(Query(db, byDistance, zone, 0, nil)[@"records"]);
    MCI_CHECK(([sortedPlaces isEqual:(@[@"place-centre", @"place-boyana", @"place-plovdiv"])]), "CKLocationSortDescriptor sorts by distance (%s)", [[sortedPlaces componentsJoinedByString:@","] UTF8String]);
}

static CKShare *FetchShare(CKDatabase *db, CKRecordID *shareID) {
    CKRecord *record = FetchOne(db, shareID);
    return [record isKindOfClass:[CKShare class]] ? (CKShare *)record : nil;
}

static NSArray<CKShareParticipant *> *NonOwners(CKShare *share) {
    NSMutableArray *list = [NSMutableArray array];
    for (CKShareParticipant *p in share.participants) if (p.role != CKShareParticipantRoleOwner) [list addObject:p];
    return list;
}

static CKRecordID *LocalUserID(void) {
    __block CKRecordID *userID = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [Container() fetchUserRecordIDWithCompletionHandler:^(CKRecordID *rid, NSError *e) { userID = rid; dispatch_semaphore_signal(sem); }];
    MCIWait(sem, kTimeout);
    return userID;
}

/// Runs a container-level operation and waits for its completion block (set by `configure`).
static void RunContainerOp(CKOperation *op) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    op.completionBlock = ^{ dispatch_semaphore_signal(done); };
    [Container() addOperation:op];
    MCI_CHECK(MCIWait(done, kTimeout), "%s finished", NSStringFromClass([op class]).UTF8String);
}

static CKShareParticipant *FetchParticipant(CKUserIdentityLookupInfo *info, NSError **errorOut) {
    CKFetchShareParticipantsOperation *op = [[CKFetchShareParticipantsOperation alloc] initWithUserIdentityLookupInfos:@[info]];
    __block CKShareParticipant *found = nil; __block NSError *error = nil;
    op.perShareParticipantCompletionBlock = ^(CKUserIdentityLookupInfo *lookup, CKShareParticipant *participant, NSError *e) { found = participant; error = e; };
    RunContainerOp(op);
    if (errorOut) *errorOut = error;
    return found;
}

static NSArray<CKRecordZone *> *AllZones(CKDatabase *db);

static void TestSharingOwnerSide(void) {
    MCI_SECTION("sharing: shares, participants, permissions (owner side)");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Shared1");
    CreateZone(db, zone);
    CKRecordID *me = LocalUserID();
    CKRecord *root = [[CKRecord alloc] initWithRecordType:@"Album" recordID:RecordID(@"album-root", zone)];
    root[@"title"] = @"Holiday";
    CKRecord *child = [[CKRecord alloc] initWithRecordType:@"Photo" recordID:RecordID(@"album-child", zone)];
    child[@"caption"] = @"Beach";
    child.parent = [[CKReference alloc] initWithRecord:root action:CKReferenceActionNone];

    CKShare *share = [[CKShare alloc] initWithRootRecord:root];
    share[CKShareTitleKey] = @"Holiday album";
    Result *saved = Save(db, @[root, child, share]);
    MCI_CHECK(saved[@"error"] == nil, "root, child and share saved together (%s)", [[saved[@"error"] description] UTF8String]);
    CKShare *savedShare = nil; CKRecord *savedRoot = nil;
    for (CKRecord *record in saved[@"saved"]) {
        if ([record isKindOfClass:[CKShare class]]) savedShare = (CKShare *)record;
        else if ([record.recordID isEqual:root.recordID]) savedRoot = record;
    }
    MCI_CHECK(savedShare != nil && savedRoot != nil, "the share and its root come back as CKShare / CKRecord");

    MCI_CHECK([savedShare.URL.host hasSuffix:@"icloud.com"] && [savedShare.URL.path hasPrefix:@"/share/"], "the server assigned a share URL (%s)", savedShare.URL.absoluteString.UTF8String);
    MCI_CHECK(savedShare.recordChangeTag.length > 0 && savedShare.creationDate != nil, "the share has system fields");
    MCI_CHECK([savedShare[CKShareTitleKey] isEqual:@"Holiday album"], "the share keeps its title");
    MCI_CHECK(savedShare.owner.role == CKShareParticipantRoleOwner && savedShare.owner.acceptanceStatus == CKShareParticipantAcceptanceStatusAccepted, "owner participant: role owner, accepted");
    MCI_CHECK([savedShare.owner.userIdentity.userRecordID isEqual:me] && savedShare.owner.userIdentity.hasiCloudAccount, "owner identity is the signed-in user");
    MCI_CHECK(savedShare.currentUserParticipant.role == CKShareParticipantRoleOwner, "the current user is the owner");
    MCI_CHECK(savedShare.participants.count == 1 && savedShare.publicPermission == CKShareParticipantPermissionNone, "a new share has only its owner and no public access");
    MCI_CHECK([savedRoot.share.recordID isEqual:savedShare.recordID], "the saved root record carries the share reference");
    MCI_CHECK(![savedRoot.recordChangeTag isEqual:root.recordChangeTag], "sharing gave the root a new change tag");

    CKShare *fetchedShare = FetchShare(db, savedShare.recordID);
    MCI_CHECK(fetchedShare != nil && [fetchedShare.URL isEqual:savedShare.URL], "the share can be fetched again with the same URL");
    MCI_CHECK([((id (*)(id, SEL))objc_msgSend)(fetchedShare, NSSelectorFromString(@"rootRecordID")) isEqual:root.recordID], "a fetched share knows its root record");
    MCI_CHECK([FetchOne(db, root.recordID).share.recordID isEqual:savedShare.recordID], "a fetched root carries the share reference");

    // Participants are discovered through lookups, then added to the share.
    NSError *lookupError = nil;
    CKShareParticipant *friend = FetchParticipant([[CKUserIdentityLookupInfo alloc] initWithEmailAddress:@"friend@example.com"], &lookupError);
    MCI_CHECK(friend != nil && lookupError == nil, "an e-mail lookup returns a participant (%s)", lookupError.description.UTF8String);
    MCI_CHECK(!friend.userIdentity.hasiCloudAccount && [friend.userIdentity.lookupInfo.emailAddress isEqual:@"friend@example.com"], "...without an iCloud account, remembering the lookup");
    CKShareParticipant *self_ = FetchParticipant([[CKUserIdentityLookupInfo alloc] initWithUserRecordID:me], NULL);
    MCI_CHECK(self_.userIdentity.hasiCloudAccount && [self_.userIdentity.userRecordID isEqual:me], "a lookup by the user's own record ID finds their iCloud account");

    friend.permission = CKShareParticipantPermissionReadWrite;
    [fetchedShare addParticipant:friend];
    MCI_CHECK(fetchedShare.participants.count == 2, "addParticipant: adds locally");
    CKShare *invited = (CKShare *)SaveOne(db, fetchedShare);
    MCI_CHECK(invited != nil && NonOwners(invited).count == 1, "the share with a new participant saved");
    CKShareParticipant *pending = NonOwners(invited).firstObject;
    MCI_CHECK(pending.acceptanceStatus == CKShareParticipantAcceptanceStatusPending, "a newly added participant is pending");
    MCI_CHECK(pending.permission == CKShareParticipantPermissionReadWrite && pending.role == CKShareParticipantRolePrivateUser, "...with the permission the owner chose, as a private user");
    MCI_CHECK([pending.userIdentity.lookupInfo.emailAddress isEqual:@"friend@example.com"], "...and the identity they were invited by");
    MCI_CHECK([invited.URL isEqual:savedShare.URL], "the URL stays the same when the share changes");

    // A participant's permission can change; participants can be removed.
    CKShareParticipant *toDemote = NonOwners(invited).firstObject;
    toDemote.permission = CKShareParticipantPermissionReadOnly;
    CKShare *demoted = (CKShare *)SaveOne(db, invited);
    MCI_CHECK(NonOwners(demoted).count == 1 && NonOwners(demoted).firstObject.permission == CKShareParticipantPermissionReadOnly, "a participant's permission can be changed");
    MCI_CHECK(NonOwners(demoted).firstObject.acceptanceStatus == CKShareParticipantAcceptanceStatusPending, "...without changing their status");
    [demoted removeParticipant:NonOwners(demoted).firstObject];
    CKShare *removed = (CKShare *)SaveOne(db, demoted);
    MCI_CHECK(NonOwners(removed).count == 0, "a participant can be removed");

    // Public access (CKShare itself drops pending invitations when it is switched on).
    removed.publicPermission = CKShareParticipantPermissionReadOnly;
    CKShare *publicShare = (CKShare *)SaveOne(db, removed);
    MCI_CHECK(publicShare.publicPermission == CKShareParticipantPermissionReadOnly, "public permission persists");
    MCI_CHECK(FetchShare(db, publicShare.recordID).publicPermission == CKShareParticipantPermissionReadOnly, "...and comes back when fetched");
    removed = publicShare;

    // A record can be in only one share.
    CKShare *second = [[CKShare alloc] initWithRootRecord:FetchOne(db, root.recordID)];
    Result *twice = Save(db, @[second]);
    MCI_CHECK(ItemError(twice[@"error"], second.recordID).code == CKErrorAlreadyShared, "a second share for the same root fails with alreadyShared (got %ld)", (long)ItemError(twice[@"error"], second.recordID).code);

    // The default zone cannot be shared; neither can a share exist without its root.
    CKRecord *inDefault = [[CKRecord alloc] initWithRecordType:@"Album" recordID:RecordID(@"default-album", nil)];
    CKShare *defaultShare = [[CKShare alloc] initWithRootRecord:inDefault];
    Result *defaultResult = Save(db, @[inDefault, defaultShare]);
    MCI_CHECK(ItemError(defaultResult[@"error"], defaultShare.recordID) != nil, "sharing in the default zone is rejected");
    CKRecord *missingRoot = [[CKRecord alloc] initWithRecordType:@"Album" recordID:RecordID(@"never-saved", zone)];
    CKShare *orphan = [[CKShare alloc] initWithRootRecord:missingRoot];
    MCI_CHECK(ItemError(Save(db, @[orphan])[@"error"], orphan.recordID).code == CKErrorUnknownItem, "a share whose root does not exist is rejected");

    // Zone-wide share.
    CKRecordZoneID *wholeZone = ZoneID(@"WholeZone");
    CreateZone(db, wholeZone);
    CKShare *zoneShare = [[CKShare alloc] initWithRecordZoneID:wholeZone];
    CKShare *savedZoneShare = (CKShare *)SaveOne(db, zoneShare);
    MCI_CHECK(savedZoneShare.URL != nil, "a zone-wide share gets a URL");
    MCI_CHECK([savedZoneShare.recordID.recordName isEqual:CKRecordNameZoneWideShare], "...under the fixed zone-share record name (%s)", savedZoneShare.recordID.recordName.UTF8String);

    CKRecordZone *sharedZoneInfo = nil;
    for (CKRecordZone *candidate in AllZones(db)) if ([candidate.zoneID isEqual:wholeZone]) sharedZoneInfo = candidate;
    CKReference *zoneShareReference = ((id (*)(id, SEL))objc_msgSend)(sharedZoneInfo, NSSelectorFromString(@"share"));
    MCI_CHECK([zoneShareReference.recordID isEqual:savedZoneShare.recordID], "a zone with a zone-wide share carries the share reference");

    // Deleting the share un-shares the root.
    Modify(db, nil, @[removed.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    CKRecord *unshared = FetchOne(db, root.recordID);
    MCI_CHECK(unshared != nil && unshared.share == nil, "deleting the share clears the root's share reference");
    MCI_CHECK(FetchShare(db, removed.recordID) == nil, "...and the share record is gone");
    CKShare *again = (CKShare *)SaveOne(db, [[CKShare alloc] initWithRootRecord:unshared]);
    MCI_CHECK(again != nil && ![again.URL isEqual:savedShare.URL], "the root can be shared again, with a new URL");

    // Deleting a shared root deletes its share.
    Modify(db, nil, @[root.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(FetchShare(db, again.recordID) == nil, "deleting a shared root deletes its share");
}

static CKDatabase *SharedDB(void) { return Container().sharedCloudDatabase; }

static CKRecord *NewRecord(NSString *type, NSString *name, CKRecordZoneID *zone, CKRecord *parent) {
    CKRecord *record = [[CKRecord alloc] initWithRecordType:type recordID:RecordID(name, zone)];
    if (parent) record.parent = [[CKReference alloc] initWithRecord:parent action:CKReferenceActionNone];
    return record;
}

static CKRecord *Named(NSArray<CKRecord *> *records, NSString *name) {
    for (CKRecord *record in records) if ([record.recordID.recordName isEqualToString:name]) return record;
    return nil;
}

static CKShareMetadata *FetchMetadata(NSURL *url, BOOL fetchRoot, NSArray<NSString *> *keys, NSError **errorOut) {
    CKFetchShareMetadataOperation *op = [[CKFetchShareMetadataOperation alloc] initWithShareURLs:@[url]];
    op.shouldFetchRootRecord = fetchRoot;
    op.rootRecordDesiredKeys = keys;
    __block CKShareMetadata *found = nil; __block NSError *itemError = nil, *opError = nil;
    op.perShareMetadataBlock = ^(NSURL *u, CKShareMetadata *metadata, NSError *e) { found = metadata; itemError = e; };
    op.fetchShareMetadataCompletionBlock = ^(NSError *e) { opError = e; };
    RunContainerOp(op);
    if (errorOut) *errorOut = itemError ?: opError;
    return found;
}

static CKShare *Accept(CKShareMetadata *metadata, NSError **errorOut) {
    CKAcceptSharesOperation *op = [[CKAcceptSharesOperation alloc] initWithShareMetadatas:@[metadata]];
    __block CKShare *accepted = nil; __block NSError *itemError = nil, *opError = nil;
    op.perShareCompletionBlock = ^(CKShareMetadata *m, CKShare *share, NSError *e) { accepted = share; itemError = e; };
    op.acceptSharesCompletionBlock = ^(NSError *e) { opError = e; };
    RunContainerOp(op);
    if (errorOut) *errorOut = itemError ?: opError;
    return accepted;
}

static NSArray<CKRecordZone *> *AllZones(CKDatabase *db) {
    CKFetchRecordZonesOperation *op = [CKFetchRecordZonesOperation fetchAllRecordZonesOperation];
    __block NSArray *zones = nil;
    op.fetchRecordZonesCompletionBlock = ^(NSDictionary *byID, NSError *e) { zones = byID.allValues; };
    AddAndWait(db, op);
    return zones ?: @[];
}

static NSArray<NSString *> *ZoneNames(NSArray<CKRecordZone *> *zones) {
    NSMutableArray *names = [NSMutableArray array];
    for (CKRecordZone *zone in zones) [names addObject:zone.zoneID.zoneName];
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

/// @{ changed: [CKRecordZoneID], deleted: [CKRecordZoneID], token }
static Result *DatabaseChanges(CKDatabase *db, CKServerChangeToken *token) {
    CKFetchDatabaseChangesOperation *op = [[CKFetchDatabaseChangesOperation alloc] initWithPreviousServerChangeToken:token];
    NSMutableArray *changed = [NSMutableArray array], *deleted = [NSMutableArray array];
    __block CKServerChangeToken *newToken = nil;
    op.recordZoneWithIDChangedBlock = ^(CKRecordZoneID *z) { [changed addObject:z]; };
    op.recordZoneWithIDWasDeletedBlock = ^(CKRecordZoneID *z) { [deleted addObject:z]; };
    op.fetchDatabaseChangesCompletionBlock = ^(CKServerChangeToken *t, BOOL more, NSError *e) { newToken = t; };
    AddAndWait(db, op);
    NSMutableDictionary *result = [@{ @"changed": changed, @"deleted": deleted } mutableCopy];
    if (newToken) result[@"token"] = newToken;
    return result;
}

static BOOL ZoneListContains(NSArray<CKRecordZoneID *> *zones, CKRecordZoneID *zone) { return [zones containsObject:zone]; }

/// Saves `root` (+ `others` already stored) into a share; returns the saved share.
static CKShare *ShareRoot(CKDatabase *db, CKRecord *root, void (^configure)(CKShare *share)) {
    CKShare *share = [[CKShare alloc] initWithRootRecord:root];
    if (configure) configure(share);
    Result *result = Save(db, @[root, share]);
    for (CKRecord *record in result[@"saved"]) if ([record isKindOfClass:[CKShare class]]) return (CKShare *)record;
    return nil;
}

static CKShareParticipant *InvitedFriend(NSString *email, CKShareParticipantPermission permission) {
    CKShareParticipant *friend = FetchParticipant([[CKUserIdentityLookupInfo alloc] initWithEmailAddress:email], NULL);
    friend.permission = permission;
    return friend;
}

static void TestSharingAsParticipant(void) {
    MCI_SECTION("sharing: accepting shares and the shared database");
    CKDatabase *priv = PrivateDB(), *shared = SharedDB();
    NSString *ownerName = LocalUserID().recordName;
    MCI_CHECK(AllZones(shared).count == 0, "before a share is accepted the shared database has no zones");

    CKRecordZoneID *zone = ZoneID(@"Trip");
    CKRecordZoneID *sharedZone = [[CKRecordZoneID alloc] initWithZoneName:@"Trip" ownerName:ownerName];
    CreateZone(priv, zone);
    CKRecord *root = NewRecord(@"Album", @"trip-root", zone, nil);
    root[@"title"] = @"Trip";
    root[@"secretNote"] = @"private note";
    CKRecord *photo = NewRecord(@"Photo", @"trip-photo", zone, root);
    photo[@"caption"] = @"Beach";
    photo[@"album"] = [[CKReference alloc] initWithRecord:root action:CKReferenceActionNone];
    CKRecord *secret = NewRecord(@"Photo", @"trip-secret", zone, nil);
    secret[@"caption"] = @"not shared";
    CKRecord *otherRoot = NewRecord(@"Album", @"other-root", zone, nil);
    CKRecord *otherChild = NewRecord(@"Photo", @"other-child", zone, otherRoot);
    NSArray *stored = Save(priv, @[root, photo, secret, otherRoot, otherChild])[@"saved"];
    CKShare *share = ShareRoot(priv, Named(stored, @"trip-root"), ^(CKShare *s) {
        s[CKShareTitleKey] = @"Trip photos";
        [s addParticipant:InvitedFriend(@"friend@example.com", CKShareParticipantPermissionReadWrite)];
    });
    MCI_CHECK(share != nil, "an album shared with a friend");

    // The invitation: share metadata.
    NSError *error = nil;
    CKShareMetadata *metadata = FetchMetadata(share.URL, YES, @[@"title"], &error);
    MCI_CHECK(metadata != nil && error == nil, "share metadata is fetched by URL (%s)", error.description.UTF8String);
    MCI_CHECK([metadata.share.URL isEqual:share.URL] && [metadata.share[CKShareTitleKey] isEqual:@"Trip photos"], "metadata carries the share");
    MCI_CHECK([metadata.containerIdentifier isEqual:Container().containerIdentifier], "...and the container (%s)", metadata.containerIdentifier.UTF8String);
    MCI_CHECK([metadata.ownerIdentity.userRecordID isEqual:LocalUserID()], "...the owner's identity");
    MCI_CHECK(metadata.participantStatus == CKShareParticipantAcceptanceStatusPending && metadata.participantPermission == CKShareParticipantPermissionReadWrite &&
              metadata.participantRole == CKShareParticipantRolePrivateUser, "...the invitee's status, permission and role");
    MCI_CHECK([metadata.rootRecord[@"title"] isEqual:@"Trip"] && metadata.rootRecord[@"secretNote"] == nil, "...the root record, limited to the desired keys");
    MCI_CHECK([metadata.rootRecord.recordID.zoneID isEqual:sharedZone], "...in the shared database's zone ID (owner %s)", metadata.rootRecord.recordID.zoneID.ownerName.UTF8String);
    MCI_CHECK([[metadata hierarchicalRootRecordID] isEqual:RecordID(@"trip-root", sharedZone)], "...and the root record ID");
    MCI_CHECK(FetchMetadata(share.URL, NO, nil, NULL).rootRecord == nil, "the root record is only fetched on request");

    NSError *missing = nil;
    MCI_CHECK(FetchMetadata([NSURL URLWithString:@"https://www.icloud.com/share/does-not-exist"], NO, nil, &missing) == nil, "an unknown share URL has no metadata");
    MCI_CHECK(missing.code == CKErrorUnknownItem || missing.code == CKErrorPartialFailure, "...and reports unknownItem (got %ld)", (long)missing.code);

    MCI_CHECK(AllZones(shared).count == 0 && FetchOne(shared, RecordID(@"trip-root", sharedZone)) == nil, "nothing is visible before accepting");

    // Accepting.
    CKShare *accepted = Accept(metadata, &error);
    MCI_CHECK(accepted != nil && error == nil, "the share is accepted (%s)", error.description.UTF8String);
    MCI_CHECK([accepted.recordID.zoneID isEqual:sharedZone] && [accepted.URL isEqual:share.URL], "the accepted share lives in the shared zone");
    MCI_CHECK(accepted.currentUserParticipant.role == CKShareParticipantRolePrivateUser && accepted.currentUserParticipant.acceptanceStatus == CKShareParticipantAcceptanceStatusAccepted &&
              accepted.currentUserParticipant.permission == CKShareParticipantPermissionReadWrite, "...with the participant as the current user");
    MCI_CHECK(accepted.owner.role == CKShareParticipantRoleOwner && accepted.owner != accepted.currentUserParticipant, "...and the owner as someone else");
    MCI_CHECK(Accept(metadata, NULL) != nil, "accepting twice is harmless");

    CKShare *ownersView = FetchShare(priv, share.recordID);
    MCI_CHECK(NonOwners(ownersView).firstObject.acceptanceStatus == CKShareParticipantAcceptanceStatusAccepted && NonOwners(ownersView).firstObject.userIdentity.hasiCloudAccount, "the owner sees the participant as accepted");
    MCI_CHECK(ownersView.currentUserParticipant.role == CKShareParticipantRoleOwner, "...and themselves as the owner");

    // The shared database.
    NSArray *zones = AllZones(shared);
    MCI_CHECK(zones.count == 1 && [[zones.firstObject zoneID] isEqual:sharedZone], "the shared database lists the zone under the owner's name");
    CKRecord *sharedRoot = FetchOne(shared, RecordID(@"trip-root", sharedZone));
    MCI_CHECK([sharedRoot[@"title"] isEqual:@"Trip"] && [sharedRoot.recordID.zoneID isEqual:sharedZone], "the root record is readable");
    MCI_CHECK([sharedRoot.share.recordID.zoneID isEqual:sharedZone], "...with its share reference in the shared zone");
    CKRecord *sharedPhoto = FetchOne(shared, RecordID(@"trip-photo", sharedZone));
    MCI_CHECK([sharedPhoto[@"caption"] isEqual:@"Beach"] && [sharedPhoto.parent.recordID.zoneID isEqual:sharedZone], "a child record is readable, its parent in the shared zone");
    MCI_CHECK([((CKReference *)sharedPhoto[@"album"]).recordID.zoneID isEqual:sharedZone], "...and so are its reference fields");
    MCI_CHECK(FetchOne(shared, RecordID(@"trip-secret", sharedZone)) == nil && FetchOne(shared, RecordID(@"other-root", sharedZone)) == nil &&
              FetchOne(shared, RecordID(@"other-child", sharedZone)) == nil, "records outside the share are not visible");
    MCI_CHECK(FetchShare(shared, accepted.recordID) != nil, "the share record itself is readable");

    Result *photos = Query(shared, [[CKQuery alloc] initWithRecordType:@"Photo" predicate:[NSPredicate predicateWithValue:YES]], sharedZone, 0, nil);
    MCI_CHECK([Names(photos[@"records"]) isEqual:@[@"trip-photo"]], "a query returns only shared records (%s)", [Names(photos[@"records"]) componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(Query(shared, [[CKQuery alloc] initWithRecordType:@"Photo" predicate:[NSPredicate predicateWithValue:YES]], ZoneID(@"Trip"), 0, nil)[@"error"] != nil, "a zone the participant only knows as the owner's own fails");

    // Change feeds follow what the owner does.
    Result *feed = ZoneChanges(shared, sharedZone, nil, 0, YES, nil);
    NSArray *firstNames = Names(feed[@"changed"]);
    MCI_CHECK([firstNames containsObject:@"trip-root"] && [firstNames containsObject:@"trip-photo"] && ![firstNames containsObject:@"trip-secret"] &&
              ![firstNames containsObject:@"other-child"], "the zone feed lists shared records only (%s)", [firstNames componentsJoinedByString:@","].UTF8String);
    BOOL hasShare = NO;
    for (CKRecord *record in feed[@"changed"]) if ([record isKindOfClass:[CKShare class]]) hasShare = YES;
    MCI_CHECK(hasShare, "...and the share");
    Result *dbFeed = DatabaseChanges(shared, nil);
    MCI_CHECK(ZoneListContains(dbFeed[@"changed"], sharedZone), "the database feed reports the shared zone");
    MCI_CHECK([DatabaseChanges(shared, dbFeed[@"token"])[@"changed"] count] == 0, "...and nothing more after that");

    CKRecord *ownerPhoto = FetchOne(priv, RecordID(@"trip-photo", zone));
    ownerPhoto[@"caption"] = @"Sunset";
    SaveOne(priv, ownerPhoto);
    CKRecord *ownerSecret = FetchOne(priv, RecordID(@"trip-secret", zone));
    ownerSecret[@"caption"] = @"still secret";
    SaveOne(priv, ownerSecret);
    CKRecord *ownerNew = NewRecord(@"Photo", @"trip-new", zone, Named(stored, @"trip-root"));
    SaveOne(priv, ownerNew);
    Result *feed2 = ZoneChanges(shared, sharedZone, feed[@"token"], 0, YES, nil);
    NSArray *secondNames = [Names(feed2[@"changed"]) sortedArrayUsingSelector:@selector(compare:)];
    MCI_CHECK([secondNames isEqual:(@[@"trip-new", @"trip-photo"])], "the owner's edits to shared records arrive, edits elsewhere do not (%s)", [secondNames componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(ZoneListContains(DatabaseChanges(shared, dbFeed[@"token"])[@"changed"], sharedZone), "...and the zone is reported as changed");
    Modify(priv, nil, @[ownerNew.recordID, ownerSecret.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    Result *feed3 = ZoneChanges(shared, sharedZone, feed2[@"token"], 0, YES, nil);
    NSArray *goneIDs = [feed3[@"deleted"] valueForKeyPath:@"id.recordName"];
    MCI_CHECK([goneIDs isEqual:@[@"trip-new"]], "a deletion inside the share is reported, one outside is not (%s)", [goneIDs componentsJoinedByString:@","].UTF8String);
    MCI_CHECK([[feed3[@"deleted"] firstObject][@"id"] zoneID] != nil && [[[feed3[@"deleted"] firstObject][@"id"] zoneID] isEqual:sharedZone], "...with the shared zone ID");

    // Writing as a read-write participant.
    sharedPhoto = FetchOne(shared, RecordID(@"trip-photo", sharedZone));
    CKRecord *stale = FetchOne(shared, RecordID(@"trip-photo", sharedZone));
    sharedPhoto[@"caption"] = @"Edited by the participant";
    CKRecord *edited = SaveOne(shared, sharedPhoto);
    MCI_CHECK(edited != nil && [edited.recordID.zoneID isEqual:sharedZone] && ![edited.recordChangeTag isEqual:stale.recordChangeTag], "a read-write participant can save (%s)", edited ? "" : "failed");
    MCI_CHECK([FetchOne(priv, RecordID(@"trip-photo", zone))[@"caption"] isEqual:@"Edited by the participant"], "...and the owner sees the change");
    stale[@"caption"] = @"Conflicting edit";
    Result *conflict = Save(shared, @[stale]);
    NSError *conflictError = ItemError(conflict[@"error"], stale.recordID);
    MCI_CHECK(conflictError.code == CKErrorServerRecordChanged, "a stale save conflicts (got %ld)", (long)conflictError.code);
    CKRecord *serverRecord = conflictError.userInfo[CKRecordChangedErrorServerRecordKey];
    MCI_CHECK([serverRecord[@"caption"] isEqual:@"Edited by the participant"] && [serverRecord.recordID.zoneID isEqual:sharedZone] &&
              [((CKRecord *)conflictError.userInfo[CKRecordChangedErrorClientRecordKey]).recordID.zoneID isEqual:sharedZone], "...with the records in the shared zone");

    CKRecord *guest = NewRecord(@"Photo", @"trip-guest", sharedZone, FetchOne(shared, RecordID(@"trip-root", sharedZone)));
    guest[@"caption"] = @"Added by the participant";
    MCI_CHECK(SaveOne(shared, guest) != nil, "a participant can add a record under the shared root");
    CKRecord *guestInOwnerView = FetchOne(priv, RecordID(@"trip-guest", zone));
    MCI_CHECK([guestInOwnerView[@"caption"] isEqual:@"Added by the participant"] && [guestInOwnerView.parent.recordID isEqual:RecordID(@"trip-root", zone)], "...which the owner sees, parent included");
    CKRecord *orphan = NewRecord(@"Photo", @"trip-orphan", sharedZone, nil);
    Result *orphaned = Save(shared, @[orphan]);
    MCI_CHECK(ItemError(orphaned[@"error"], orphan.recordID).code == CKErrorPermissionFailure, "a new record outside the share's hierarchy is refused");
    CKRecord *good = NewRecord(@"Photo", @"trip-batch", sharedZone, FetchOne(shared, RecordID(@"trip-root", sharedZone)));
    CKRecord *bad = NewRecord(@"Photo", @"trip-batch-bad", sharedZone, nil);
    Result *batch = Save(shared, @[good, bad]);
    MCI_CHECK(ItemError(batch[@"error"], good.recordID).code == CKErrorBatchRequestFailed && FetchOne(priv, RecordID(@"trip-batch", zone)) == nil, "an atomic batch with a refused record saves nothing");
    CKRecord *outside = NewRecord(@"Album", @"other-root", sharedZone, nil);
    NSError *outsideError = ItemError(Save(shared, @[outside])[@"error"], outside.recordID);
    MCI_CHECK(outsideError.code == CKErrorUnknownItem, "a record outside the share cannot be overwritten (got %ld)", (long)outsideError.code);
    MCI_CHECK(ItemError(Save(shared, @[[[CKRecord alloc] initWithRecordType:@"Photo" recordID:RecordID(@"x", ZoneID(@"Nowhere"))]])[@"error"], RecordID(@"x", ZoneID(@"Nowhere"))).code == CKErrorZoneNotFound, "an unknown zone is zoneNotFound");
    MCI_CHECK(ItemError(Modify(shared, nil, @[RecordID(@"trip-root", sharedZone)], CKRecordSaveIfServerRecordUnchanged, YES)[@"error"], RecordID(@"trip-root", sharedZone)).code == CKErrorPermissionFailure &&
              FetchOne(priv, RecordID(@"trip-root", zone)) != nil, "a participant cannot delete the root record");
    MCI_CHECK(ItemError(Save(shared, @[FetchShare(shared, accepted.recordID)])[@"error"], accepted.recordID).code == CKErrorPermissionFailure, "a participant cannot change the share");
    Modify(shared, nil, @[RecordID(@"trip-guest", sharedZone)], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(FetchOne(priv, RecordID(@"trip-guest", zone)) == nil, "a participant can delete a record in the share");

    // Read-only participant, in a second zone.
    CKRecordZoneID *roZone = ZoneID(@"Reading"), *roShared = [[CKRecordZoneID alloc] initWithZoneName:@"Reading" ownerName:ownerName];
    CreateZone(priv, roZone);
    NSArray *roStored = Save(priv, @[NewRecord(@"Album", @"ro-root", roZone, nil)])[@"saved"];
    CKShare *roShare = ShareRoot(priv, roStored.firstObject, ^(CKShare *s) { [s addParticipant:InvitedFriend(@"reader@example.com", CKShareParticipantPermissionReadOnly)]; });
    CKShareMetadata *roMetadata = FetchMetadata(roShare.URL, NO, nil, NULL);
    MCI_CHECK(roMetadata.participantPermission == CKShareParticipantPermissionReadOnly, "metadata of a read-only invitation says so");
    MCI_CHECK(Accept(roMetadata, NULL) != nil, "a read-only share is accepted");
    MCI_CHECK([ZoneNames(AllZones(shared)) isEqual:(@[@"Reading", @"Trip"])], "the shared database now has both zones");
    CKRecord *roRoot = FetchOne(shared, RecordID(@"ro-root", roShared));
    roRoot[@"title"] = @"nope";
    MCI_CHECK(roRoot != nil && ItemError(Save(shared, @[roRoot])[@"error"], roRoot.recordID).code == CKErrorPermissionFailure, "a read-only participant can read but not write");
    MCI_CHECK(ItemError(Modify(shared, nil, @[roRoot.recordID], CKRecordSaveIfServerRecordUnchanged, YES)[@"error"], roRoot.recordID).code == CKErrorPermissionFailure, "...or delete");

    // Public access: anyone with the link.
    CKRecordZoneID *pubZone = ZoneID(@"Public"), *pubShared = [[CKRecordZoneID alloc] initWithZoneName:@"Public" ownerName:ownerName];
    CreateZone(priv, pubZone);
    NSArray *pubStored = Save(priv, @[NewRecord(@"Album", @"pub-root", pubZone, nil)])[@"saved"];
    CKShare *pubShare = ShareRoot(priv, pubStored.firstObject, ^(CKShare *s) { s.publicPermission = CKShareParticipantPermissionReadWrite; });
    CKShareMetadata *pubMetadata = FetchMetadata(pubShare.URL, NO, nil, NULL);
    MCI_CHECK(pubMetadata.participantRole == CKShareParticipantRolePublicUser && pubMetadata.participantPermission == CKShareParticipantPermissionReadWrite, "a public link makes the user a public participant");
    NSError *pubErr = nil;
    CKShare *pubAccepted = Accept(pubMetadata, &pubErr);
    MCI_CHECK(pubAccepted != nil, "a public link is accepted (%s)", pubErr.description.UTF8String);
    MCI_CHECK(pubAccepted.currentUserParticipant.role == CKShareParticipantRolePublicUser && pubAccepted.currentUserParticipant.acceptanceStatus == CKShareParticipantAcceptanceStatusAccepted, "...accepted as such");
    CKRecord *pubChild = NewRecord(@"Photo", @"pub-child", pubShared, FetchOne(shared, RecordID(@"pub-root", pubShared)));
    MCI_CHECK(SaveOne(shared, pubChild) != nil, "...who can write when the link allows it");
    MCI_CHECK(NonOwners(FetchShare(priv, pubShare.recordID)).firstObject.role == CKShareParticipantRolePublicUser, "the owner sees the public participant");
    CKShare *pubResave = FetchShare(priv, pubShare.recordID);
    pubResave[CKShareTitleKey] = @"Renamed by the owner";
    MCI_CHECK(SaveOne(priv, pubResave) != nil && NonOwners(FetchShare(priv, pubShare.recordID)).firstObject.role == CKShareParticipantRolePublicUser,
              "...and still does after the owner edits the share");

    // Nobody invited: the owner opens their own share.
    CKRecordZoneID *soloZone = ZoneID(@"Solo"), *soloShared = [[CKRecordZoneID alloc] initWithZoneName:@"Solo" ownerName:ownerName];
    CreateZone(priv, soloZone);
    NSArray *soloStored = Save(priv, @[NewRecord(@"Album", @"solo-root", soloZone, nil)])[@"saved"];
    CKShare *soloShare = ShareRoot(priv, soloStored.firstObject, nil);
    CKShareMetadata *soloMetadata = FetchMetadata(soloShare.URL, NO, nil, NULL);
    MCI_CHECK(soloMetadata.participantRole == CKShareParticipantRoleOwner, "a share nobody was invited to opens as the owner");
    MCI_CHECK(Accept(soloMetadata, NULL) != nil && FetchOne(shared, RecordID(@"solo-root", soloShared)) != nil, "...and can still be accepted");

    // Zone-wide share.
    CKRecordZoneID *wholeZone = ZoneID(@"Everything"), *wholeShared = [[CKRecordZoneID alloc] initWithZoneName:@"Everything" ownerName:ownerName];
    CreateZone(priv, wholeZone);
    Save(priv, @[NewRecord(@"Note", @"whole-a", wholeZone, nil), NewRecord(@"Note", @"whole-b", wholeZone, nil)]);
    CKShare *wholeShare = [[CKShare alloc] initWithRecordZoneID:wholeZone];
    [wholeShare addParticipant:InvitedFriend(@"team@example.com", CKShareParticipantPermissionReadWrite)];
    wholeShare = (CKShare *)SaveOne(priv, wholeShare);
    MCI_CHECK(Accept(FetchMetadata(wholeShare.URL, NO, nil, NULL), NULL) != nil, "a zone-wide share is accepted");
    CKRecordZone *wholeSharedZone = nil;
    for (CKRecordZone *candidate in AllZones(shared)) if ([candidate.zoneID isEqual:wholeShared]) wholeSharedZone = candidate;
    CKReference *wholeZoneShare = ((id (*)(id, SEL))objc_msgSend)(wholeSharedZone, NSSelectorFromString(@"share"));
    MCI_CHECK([wholeZoneShare.recordID.zoneID isEqual:wholeShared], "...and its zone points at the share, in the shared zone");
    MCI_CHECK(FetchOne(shared, RecordID(@"whole-a", wholeShared)) != nil && FetchOne(shared, RecordID(@"whole-b", wholeShared)) != nil, "...and exposes every record of the zone");
    CKRecord *wholeNew = NewRecord(@"Note", @"whole-new", wholeShared, nil);
    MCI_CHECK(SaveOne(shared, wholeNew) != nil && FetchOne(priv, RecordID(@"whole-new", wholeZone)) != nil, "...and accepts records without a parent");

    // Leaving: deleting the zone from the shared database.
    Result *beforeLeaving = DatabaseChanges(shared, nil);
    __block NSError *leaveError = nil;
    CKModifyRecordZonesOperation *leave = [[CKModifyRecordZonesOperation alloc] initWithRecordZonesToSave:nil recordZoneIDsToDelete:@[roShared]];
    leave.modifyRecordZonesCompletionBlock = ^(NSArray *saved, NSArray *deleted, NSError *e) { leaveError = e; };
    AddAndWait(shared, leave);
    MCI_CHECK(leaveError == nil, "a participant can leave by deleting the zone (%s)", leaveError.description.UTF8String);
    MCI_CHECK(![ZoneNames(AllZones(shared)) containsObject:@"Reading"] && FetchOne(shared, RecordID(@"ro-root", roShared)) == nil, "...which then disappears from the shared database");
    MCI_CHECK(ZoneListContains(DatabaseChanges(shared, beforeLeaving[@"token"])[@"deleted"], roShared), "...and is reported as deleted");
    MCI_CHECK(FetchOne(priv, RecordID(@"ro-root", roZone)) != nil && NonOwners(FetchShare(priv, roShare.recordID)).count == 0, "the owner keeps the data and loses the participant");

    // Leaving by deleting the share record.
    Modify(shared, nil, @[wholeShare.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    CKRecordID *wholeShareInShared = [[CKRecordID alloc] initWithRecordName:wholeShare.recordID.recordName zoneID:wholeShared];
    Modify(shared, nil, @[wholeShareInShared], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(![ZoneNames(AllZones(shared)) containsObject:@"Everything"], "deleting the share record also leaves the share");

    // The owner ends the share.
    Result *beforeRevoke = DatabaseChanges(shared, nil);
    Modify(priv, nil, @[share.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(![ZoneNames(AllZones(shared)) containsObject:@"Trip"] && FetchOne(shared, RecordID(@"trip-root", sharedZone)) == nil, "when the owner deletes the share, its zone disappears");
    MCI_CHECK(ZoneListContains(DatabaseChanges(shared, beforeRevoke[@"token"])[@"deleted"], sharedZone), "...and is reported as deleted");
    MCI_CHECK(ZoneChanges(shared, sharedZone, nil, 0, YES, nil)[@"zoneError"] != nil || ZoneChanges(shared, sharedZone, nil, 0, YES, nil)[@"error"] != nil, "...and its change feed is gone");
    MCI_CHECK(FetchOne(priv, RecordID(@"trip-root", zone)) != nil, "the owner's records stay");

    // The owner deletes a shared root.
    Modify(priv, nil, @[RecordID(@"pub-root", pubZone)], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(![ZoneNames(AllZones(shared)) containsObject:@"Public"], "when the owner deletes the root record, the share ends");
    MCI_CHECK(FetchShare(priv, pubShare.recordID) == nil, "...along with the share");

    // And when the owner deletes the zone.
    CKModifyRecordZonesOperation *dropZone = [[CKModifyRecordZonesOperation alloc] initWithRecordZonesToSave:nil recordZoneIDsToDelete:@[soloZone]];
    AddAndWait(priv, dropZone);
    MCI_CHECK(![ZoneNames(AllZones(shared)) containsObject:@"Solo"], "when the owner deletes the zone, the share ends");
    MCI_CHECK(AllZones(shared).count == 0, "nothing is left in the shared database");
}

static void OnMain(void (^block)(void)) { dispatch_sync(dispatch_get_main_queue(), block); }

static void TestSharingUI(void) {
    MCI_SECTION("sharing UI does not take the app down");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"UIShare");
    CreateZone(db, zone);
    CKRecord *root = NewRecord(@"Album", @"ui-root", zone, nil);
    CKShare *share = ShareRoot(db, root, ^(CKShare *s) { s[CKShareTitleKey] = @"UI share"; });

    // UICloudSharingController's sheet is a view served by another system process that refuses an app without iCloud
    // entitlements, so it closes again by itself; creating and presenting it must not crash the app.
    __block UICloudSharingController *controller = nil;
    __block UIViewController *presenter = nil;
    __block BOOL presented = NO;
    OnMain(^{
        controller = [[UICloudSharingController alloc] initWithShare:share container:Container()];
        presenter = UIApplication.sharedApplication.delegate.window.rootViewController;
        [presenter presentViewController:controller animated:NO completion:nil];
        presented = presenter.presentedViewController == controller;
    });
    MCI_CHECK(controller != nil && presented, "a UICloudSharingController can be created and presented");
    [NSThread sleepForTimeInterval:1.5];
    OnMain(^{ [presenter dismissViewControllerAnimated:NO completion:nil]; });
    for (int i = 0; i < 40; i++) {
        __block BOOL gone = NO;
        OnMain(^{ gone = presenter.presentedViewController == nil; });
        if (gone) break;
        [NSThread sleepForTimeInterval:0.1];
    }

    __block UICloudSharingController *preparing = nil;
    __block BOOL preparedPresented = NO;
    OnMain(^{
        preparing = [[UICloudSharingController alloc] initWithPreparationHandler:^(UICloudSharingController *c, void (^completion)(CKShare *, CKContainer *, NSError *)) {
            completion(share, Container(), nil);
        }];
        [presenter presentViewController:preparing animated:NO completion:nil];
        preparedPresented = presenter.presentedViewController == preparing;
    });
    [NSThread sleepForTimeInterval:1.5];
    OnMain(^{ [presenter dismissViewControllerAnimated:NO completion:nil]; });
    MCI_CHECK(preparing != nil && preparedPresented, "a controller with a preparation handler can be created and presented");

    if (@available(iOS 15.0, *)) {
        NSItemProvider *provider = [NSItemProvider new];
        [provider registerCKShareWithContainer:Container() allowedSharingOptions:[[CKAllowedSharingOptions alloc] initWithAllowedParticipantPermissionOptions:CKSharingParticipantPermissionOptionAny allowedParticipantAccessOptions:CKSharingParticipantAccessOptionAny]
                             preparationHandler:^(void (^completion)(CKShare *, NSError *)) { completion(share, nil); }];
        MCI_CHECK(provider.registeredTypeIdentifiers.count > 0, "an item provider can carry a share (%s)", provider.registeredTypeIdentifiers.description.UTF8String);
        NSItemProvider *existing = [NSItemProvider new];
        [existing registerCKShare:share container:Container() allowedSharingOptions:[[CKAllowedSharingOptions alloc] initWithAllowedParticipantPermissionOptions:CKSharingParticipantPermissionOptionAny allowedParticipantAccessOptions:CKSharingParticipantAccessOptionAny]];
        MCI_CHECK(existing.registeredTypeIdentifiers.count > 0, "...and an existing share can be registered with one");
    }
}

#pragma mark - Push notifications and other devices

static NSDictionary *Simulate(NSDictionary *command) {
    static NSDictionary *(*simulate)(NSDictionary *);
    if (!simulate) simulate = dlsym(RTLD_DEFAULT, "MasteriCloudSimulateRemoteChange");
    return simulate ? simulate(command) : @{ @"ok": @NO, @"error": @"MasteriCloudSimulateRemoteChange is not exported" };
}

static NSUInteger PushCount(void) { @synchronized (MCIReceivedPushes) { return MCIReceivedPushes.count; } }

/// The pushes delivered after `from`, waiting until `expected` arrived (or a short while if none are expected).
static NSArray<NSDictionary *> *PushesSince(NSUInteger from, NSUInteger expected) {
    for (int i = 0; i < 60; i++) {
        if (PushCount() >= from + expected) break;
        [NSThread sleepForTimeInterval:0.05];
    }
    if (expected == 0) [NSThread sleepForTimeInterval:0.4];
    @synchronized (MCIReceivedPushes) { return [MCIReceivedPushes subarrayWithRange:NSMakeRange(from, MCIReceivedPushes.count - from)]; }
}

static NSArray<CKNotification *> *Notifications(NSArray<NSDictionary *> *pushes) {
    NSMutableArray *list = [NSMutableArray array];
    for (NSDictionary *push in pushes) {
        CKNotification *notification = [CKNotification notificationFromRemoteNotificationDictionary:push];
        if (notification) [list addObject:notification];
    }
    return list;
}

static id OfKind(NSArray<CKNotification *> *list, Class cls) {
    for (CKNotification *notification in list) if ([notification isKindOfClass:cls]) return notification;
    return nil;
}

/// @{ notifications, token, error } from CKFetchNotificationChangesOperation. The operation is marked unavailable in
/// recent SDKs but apps built earlier still use it, so it is driven through the runtime.
static Result *FetchNotifications(CKServerChangeToken *token) {
    Class cls = NSClassFromString(@"CKFetchNotificationChangesOperation");
    CKOperation *op = ((id (*)(id, SEL))objc_msgSend)([cls alloc], NSSelectorFromString(@"init"));
    ((void (*)(id, SEL, id))objc_msgSend)(op, NSSelectorFromString(@"setPreviousServerChangeToken:"), token);   // the initialiser ignores its argument on current systems
    NSMutableArray *list = [NSMutableArray array];
    __block CKServerChangeToken *newToken = nil; __block NSError *error = nil;
    void (^changed)(CKNotification *) = ^(CKNotification *n) { [list addObject:n]; };
    void (^completion)(CKServerChangeToken *, NSError *) = ^(CKServerChangeToken *t, NSError *e) { newToken = t; error = e; };
    ((void (*)(id, SEL, id))objc_msgSend)(op, NSSelectorFromString(@"setNotificationChangedBlock:"), changed);
    ((void (*)(id, SEL, id))objc_msgSend)(op, NSSelectorFromString(@"setFetchNotificationChangesCompletionBlock:"), completion);
    RunContainerOp(op);
    NSMutableDictionary *result = [@{ @"notifications": list } mutableCopy];
    if (newToken) result[@"token"] = newToken;
    if (error) result[@"error"] = error;
    return result;
}

static void TestPushNotifications(void) {
    MCI_SECTION("push notifications from another device");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Push");
    CreateZone(db, zone);

    CKQuerySubscription *query = [[CKQuerySubscription alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithFormat:@"kind == %@", @"important"] subscriptionID:@"push-query"
                                                                         options:CKQuerySubscriptionOptionsFiresOnRecordCreation | CKQuerySubscriptionOptionsFiresOnRecordUpdate | CKQuerySubscriptionOptionsFiresOnRecordDeletion];
    CKNotificationInfo *queryInfo = [CKNotificationInfo new];
    queryInfo.alertBody = @"An important item changed";
    queryInfo.desiredKeys = @[@"kind", @"title"];
    queryInfo.shouldSendContentAvailable = YES;
    query.notificationInfo = queryInfo;
    CKRecordZoneSubscription *zoneSub = [[CKRecordZoneSubscription alloc] initWithZoneID:zone subscriptionID:@"push-zone"];
    CKNotificationInfo *quiet = [CKNotificationInfo new];
    quiet.shouldSendContentAvailable = YES;
    zoneSub.notificationInfo = quiet;
    CKDatabaseSubscription *dbSub = [[CKDatabaseSubscription alloc] initWithSubscriptionID:@"push-db"];
    dbSub.notificationInfo = quiet;
    CKModifySubscriptionsOperation *subscribe = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:@[query, zoneSub, dbSub] subscriptionIDsToDelete:nil];
    __block NSError *subscribeError = nil;
    subscribe.modifySubscriptionsCompletionBlock = ^(NSArray *saved, NSArray *deleted, NSError *e) { subscribeError = e; };
    AddAndWait(db, subscribe);
    MCI_CHECK(subscribeError == nil, "three subscriptions saved");

    NSUInteger start = PushCount();
    SaveOne(db, NewRecord(@"Item", @"mine", zone, nil));
    MCI_CHECK(PushesSince(start, 0).count == 0, "the device's own writes produce no push");

    // Another device creates a matching record.
    start = PushCount();
    NSDictionary *created = Simulate(@{ @"op": @"save", @"zone": @"Push", @"type": @"Item", @"name": @"remote-1", @"fields": @{ @"kind": @"important", @"title": @"Remote title", @"count": @7 } });
    MCI_CHECK([created[@"ok"] boolValue] && [created[@"notifications"] integerValue] == 3, "a simulated save is applied and notifies three subscriptions (%s)", created.description.UTF8String);
    NSArray *pushes = PushesSince(start, 3);
    NSArray<CKNotification *> *notes = Notifications(pushes);
    MCI_CHECK(pushes.count == 3 && notes.count == 3, "the app delegate receives all three pushes (%lu)", (unsigned long)pushes.count);
    CKQueryNotification *queryNote = OfKind(notes, [CKQueryNotification class]);
    MCI_CHECK(queryNote.queryNotificationReason == CKQueryNotificationReasonRecordCreated && [queryNote.recordID.recordName isEqual:@"remote-1"] && [queryNote.subscriptionID isEqual:@"push-query"],
              "the query push says record created (%s)", queryNote.description.UTF8String);
    MCI_CHECK([queryNote.recordFields[@"title"] isEqual:@"Remote title"] && queryNote.recordFields[@"count"] == nil, "...with exactly the desired fields");
    MCI_CHECK(queryNote.databaseScope == CKDatabaseScopePrivate, "...for the private database (scope %ld)", (long)queryNote.databaseScope);
    MCI_CHECK([queryNote.containerIdentifier isEqual:Container().containerIdentifier], "...from this container (%s)", queryNote.containerIdentifier.UTF8String);
    MCI_CHECK([queryNote.alertBody isEqual:@"An important item changed"], "...with the alert (%s)", queryNote.alertBody.UTF8String);
    MCI_CHECK([queryNote.subscriptionOwnerUserRecordID.recordName isEqual:LocalUserID().recordName], "...from the signed-in user's subscription");
    CKRecordZoneNotification *zoneNote = OfKind(notes, [CKRecordZoneNotification class]);
    MCI_CHECK([zoneNote.recordZoneID isEqual:zone] && [zoneNote.subscriptionID isEqual:@"push-zone"], "the zone push names the zone");
    CKDatabaseNotification *dbNote = OfKind(notes, [CKDatabaseNotification class]);
    MCI_CHECK([dbNote.subscriptionID isEqual:@"push-db"], "the database push names the subscription (%s)", dbNote.subscriptionID.UTF8String);
    MCI_CHECK(dbNote.databaseScope == CKDatabaseScopePrivate, "...and the database (scope %ld)", (long)dbNote.databaseScope);
    CKRecord *remote = FetchOne(db, RecordID(@"remote-1", zone));
    MCI_CHECK([remote[@"title"] isEqual:@"Remote title"] && [remote[@"count"] isEqual:@7], "the change is really in the store");

    // A change the query does not match still moves the zone and the database.
    start = PushCount();
    Simulate(@{ @"op": @"save", @"zone": @"Push", @"type": @"Item", @"name": @"remote-2", @"fields": @{ @"kind": @"boring" } });
    NSArray<CKNotification *> *boring = Notifications(PushesSince(start, 2));
    MCI_CHECK(boring.count == 2 && OfKind(boring, [CKQueryNotification class]) == nil, "a record the predicate rejects only notifies zone and database");

    // Updating and deleting.
    start = PushCount();
    Simulate(@{ @"op": @"save", @"zone": @"Push", @"name": @"remote-1", @"fields": @{ @"title": @"Edited remotely" } });
    CKQueryNotification *updateNote = OfKind(Notifications(PushesSince(start, 3)), [CKQueryNotification class]);
    MCI_CHECK(updateNote.queryNotificationReason == CKQueryNotificationReasonRecordUpdated && [updateNote.recordFields[@"title"] isEqual:@"Edited remotely"], "an update says record updated, with the new field");
    start = PushCount();
    Simulate(@{ @"op": @"delete", @"zone": @"Push", @"name": @"remote-1" });
    CKQueryNotification *deleteNote = OfKind(Notifications(PushesSince(start, 3)), [CKQueryNotification class]);
    MCI_CHECK(deleteNote.queryNotificationReason == CKQueryNotificationReasonRecordDeleted && FetchOne(db, RecordID(@"remote-1", zone)) == nil, "a delete says record deleted and removes the record");

    // Field types.
    Simulate(@{ @"op": @"save", @"zone": @"Push", @"type": @"Typed", @"name": @"typed", @"parent": @"mine", @"fields": @{
        @"when": @{ @"$date": @"2026-01-02T03:04:05Z" }, @"ref": @{ @"$ref": @"mine" }, @"tags": @[@"a", @"b"], @"blob": @{ @"$data": @"AQID" }, @"note": @{ @"$asset": @{ @"text": @"hello asset" } },
        @"flag": @YES, @"where": @{ @"$location": @{ @"latitude": @48.5, @"longitude": @2.5 } } } });
    CKRecord *typed = FetchOne(db, RecordID(@"typed", zone));
    MCI_CHECK([typed[@"when"] isKindOfClass:[NSDate class]] && [typed[@"ref"] isKindOfClass:[CKReference class]] && [typed[@"tags"] isEqual:(@[@"a", @"b"])] &&
              [typed[@"blob"] isEqual:[NSData dataWithBytes:"\x01\x02\x03" length:3]] && typed.parent != nil, "dates, references, lists, data and parents come through");
    MCI_CHECK([[NSString stringWithContentsOfURL:((CKAsset *)typed[@"note"]).fileURL encoding:NSUTF8StringEncoding error:NULL] isEqual:@"hello asset"], "...and assets");
    MCI_CHECK(typed[@"where"] != nil, "...and locations");

    // The notification log.
    Result *fetched = FetchNotifications(nil);
    NSArray *all = fetched[@"notifications"];
    MCI_CHECK(all.count >= 9 && fetched[@"token"] != nil, "CKFetchNotificationChangesOperation returns what was delivered (%lu)", (unsigned long)all.count);
    MCI_CHECK([FetchNotifications(fetched[@"token"])[@"notifications"] count] == 0, "...and nothing new after its token");
    Simulate(@{ @"op": @"save", @"zone": @"Push", @"type": @"Item", @"name": @"remote-3", @"fields": @{ @"kind": @"important" } });
    Result *newer = FetchNotifications(fetched[@"token"]);
    MCI_CHECK([newer[@"notifications"] count] == 3, "...but the next change (%lu)", (unsigned long)[newer[@"notifications"] count]);
    Class markClass = NSClassFromString(@"CKMarkNotificationsReadOperation");
    CKOperation *mark = ((id (*)(id, SEL))objc_msgSend)([markClass alloc], NSSelectorFromString(@"init"));
    ((void (*)(id, SEL, id))objc_msgSend)(mark, NSSelectorFromString(@"setNotificationIDs:"), [[newer[@"notifications"] valueForKey:@"notificationID"] copy]);
    __block NSArray *marked = nil;
    void (^markDone)(NSArray *, NSError *) = ^(NSArray *ids, NSError *e) { marked = ids; };
    ((void (*)(id, SEL, id))objc_msgSend)(mark, NSSelectorFromString(@"setMarkNotificationsReadCompletionBlock:"), markDone);
    RunContainerOp(mark);
    MCI_CHECK(marked.count == 3, "notifications can be marked read");
    MCI_CHECK([FetchNotifications(nil)[@"notifications"] count] == all.count, "...and read ones are no longer returned from the start (%lu)", (unsigned long)[FetchNotifications(nil)[@"notifications"] count]);

    // A subscription that fires once.
    CKQuerySubscription *once = [[CKQuerySubscription alloc] initWithRecordType:@"Once" predicate:[NSPredicate predicateWithValue:YES] subscriptionID:@"push-once" options:CKQuerySubscriptionOptionsFiresOnRecordCreation | CKQuerySubscriptionOptionsFiresOnce];
    once.notificationInfo = quiet;
    CKModifySubscriptionsOperation *subscribeOnce = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:@[once] subscriptionIDsToDelete:nil];
    AddAndWait(db, subscribeOnce);
    start = PushCount();
    Simulate(@{ @"op": @"save", @"zone": @"Push", @"type": @"Once", @"name": @"o1" });
    PushesSince(start, 3);
    start = PushCount();
    Simulate(@{ @"op": @"save", @"zone": @"Push", @"type": @"Once", @"name": @"o2" });
    NSArray<CKNotification *> *second = Notifications(PushesSince(start, 2));
    MCI_CHECK(OfKind(second, [CKQueryNotification class]) == nil, "a subscription that fires once fires once");

    // Notifications without a change, raw payloads, zones.
    start = PushCount();
    Simulate(@{ @"op": @"notify", @"subscription": @"push-db" });
    MCI_CHECK([OfKind(Notifications(PushesSince(start, 1)), [CKDatabaseNotification class]) subscriptionID] != nil, "a notification can be sent for a subscription without a change");
    start = PushCount();
    Simulate(@{ @"op": @"push", @"payload": @{ @"ck": @{ @"met": @{ @"dbs": @2, @"sid": @"raw" } }, @"aps": @{ @"content-available": @1 } } });
    CKDatabaseNotification *raw = OfKind(Notifications(PushesSince(start, 1)), [CKDatabaseNotification class]);
    MCI_CHECK([raw.subscriptionID isEqual:@"raw"], "a raw payload is delivered as given");
    start = PushCount();
    Simulate(@{ @"op": @"createZone", @"zone": @"Brand New" });
    NSArray<CKNotification *> *zoneEvent = Notifications(PushesSince(start, 1));
    MCI_CHECK(OfKind(zoneEvent, [CKDatabaseNotification class]) != nil && [ZoneNames(AllZones(db)) containsObject:@"Brand New"], "a zone created elsewhere notifies the database subscription");

    // Failures are reported, not thrown.
    MCI_CHECK(![Simulate(@{ @"op": @"explode" })[@"ok"] boolValue], "an unknown command is reported as failed");
    MCI_CHECK(![Simulate(@{ @"op": @"save", @"zone": @"Push", @"name": @"x" })[@"ok"] boolValue], "a record without a type is reported as failed");

    // The inbox and the in-process trigger.
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *inbox = [documents stringByAppendingPathComponent:@"MasteriCloud/Inbox"];
    [[NSFileManager defaultManager] createDirectoryAtPath:inbox withIntermediateDirectories:YES attributes:nil error:NULL];
    NSData *file = [NSJSONSerialization dataWithJSONObject:@[ @{ @"op": @"save", @"zone": @"Push", @"type": @"Item", @"name": @"from-file", @"fields": @{ @"kind": @"important" } } ] options:0 error:NULL];
    start = PushCount();
    [file writeToFile:[inbox stringByAppendingPathComponent:@"001-test.json"] atomically:YES];
    MCI_CHECK(PushesSince(start, 3).count >= 3, "a JSON file dropped in the inbox is run");
    [NSThread sleepForTimeInterval:0.3];
    MCI_CHECK(FetchOne(db, RecordID(@"from-file", zone)) != nil, "...and its change is in the store");
    MCI_CHECK([[NSFileManager defaultManager] fileExistsAtPath:[inbox stringByAppendingPathComponent:@"Done/001-test.json"]] &&
              [[NSFileManager defaultManager] fileExistsAtPath:[inbox stringByAppendingPathComponent:@"Done/001-test.json.result.json"]], "...then moved aside with its result");
    start = PushCount();
    [[NSNotificationCenter defaultCenter] postNotificationName:@"MasteriCloudRemoteCommand" object:nil userInfo:@{ @"op": @"save", @"zone": @"Push", @"type": @"Item", @"name": @"from-notification", @"fields": @{ @"kind": @"important" } }];
    MCI_CHECK(PushesSince(start, 3).count >= 3 && FetchOne(db, RecordID(@"from-notification", zone)) != nil, "posting MasteriCloudRemoteCommand does the same");

    CKModifySubscriptionsOperation *cleanup = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:nil subscriptionIDsToDelete:@[@"push-query", @"push-zone", @"push-db", @"push-once"]];
    AddAndWait(db, cleanup);
}

static void TestEncryptedValues(void) {
    MCI_SECTION("encrypted values (CKRecord.encryptedValues)");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Notes");
    CKRecord *record = [[CKRecord alloc] initWithRecordType:@"Secret" recordID:RecordID(@"secret-1", zone)];
    record[@"plain"] = @"visible";
    record.encryptedValues[@"diary"] = @"dear diary";
    record.encryptedValues[@"pin"] = @1234;
    CKRecord *saved = SaveOne(db, record);
    MCI_CHECK(saved != nil, "record with encrypted values saved");
    MCI_CHECK([saved.encryptedValues[@"diary"] isEqual:@"dear diary"] && [saved.encryptedValues[@"pin"] isEqual:@1234], "encrypted values come back from save");
    MCI_CHECK([saved[@"plain"] isEqual:@"visible"], "plain values still there");

    CKRecord *fetched = FetchOne(db, record.recordID);
    MCI_CHECK([fetched.encryptedValues[@"diary"] isEqual:@"dear diary"], "encrypted value readable after fetch");
    MCI_CHECK(fetched.changedKeys.count == 0, "fetched record is clean (%s)", [fetched.changedKeys componentsJoinedByString:@","].UTF8String);

    fetched.encryptedValues[@"diary"] = @"dear diary, part 2";
    CKRecord *updated = SaveOne(db, fetched);
    MCI_CHECK([updated.encryptedValues[@"diary"] isEqual:@"dear diary, part 2"] && [updated.encryptedValues[@"pin"] isEqual:@1234], "updating one encrypted value keeps the other");
    MCI_CHECK([updated[@"plain"] isEqual:@"visible"], "... and the plain value");
    CKRecord *again = FetchOne(db, record.recordID);
    MCI_CHECK([again.encryptedValues[@"diary"] isEqual:@"dear diary, part 2"], "update persisted");

    // Clearing a plain field and clearing an encrypted field in the same update.
    again[@"plain"] = nil;
    again.encryptedValues[@"pin"] = nil;
    CKRecord *cleared = SaveOne(db, again);
    MCI_CHECK(cleared[@"plain"] == nil, "a plain field can be removed");
    MCI_CHECK(cleared.encryptedValues[@"pin"] == nil && [cleared.encryptedValues[@"diary"] isEqual:@"dear diary, part 2"], "an encrypted field can be removed without touching the others");
    CKRecord *final = FetchOne(db, record.recordID);
    MCI_CHECK(final[@"plain"] == nil && final.encryptedValues[@"pin"] == nil && final.encryptedValues[@"diary"] != nil, "removals persisted");
}

static void TestAssets(void) {
    MCI_SECTION("assets");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Notes");
    NSString *dir = NSTemporaryDirectory();
    NSURL *file1 = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"photo.jpg"]];
    NSURL *file2 = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"second.txt"]];
    NSData *payload1 = [@"JPEGDATA-1234567890" dataUsingEncoding:NSUTF8StringEncoding];
    [payload1 writeToURL:file1 atomically:YES];
    [[@"second" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file2 atomically:YES];

    CKRecord *record = [[CKRecord alloc] initWithRecordType:@"Photo" recordID:RecordID(@"photo-1", zone)];
    record[@"image"] = [[CKAsset alloc] initWithFileURL:file1];
    record[@"extras"] = @[[[CKAsset alloc] initWithFileURL:file1], [[CKAsset alloc] initWithFileURL:file2]];
    CKRecord *saved = SaveOne(db, record);
    MCI_CHECK(saved != nil, "record with assets saved");

    CKRecord *fetched = FetchOne(db, record.recordID);
    CKAsset *image = fetched[@"image"];
    MCI_CHECK([image isKindOfClass:[CKAsset class]] && [NSData dataWithContentsOfURL:image.fileURL].length == payload1.length, "asset content readable after fetch");
    MCI_CHECK([[NSData dataWithContentsOfURL:image.fileURL] isEqual:payload1], "asset bytes identical");
    MCI_CHECK([image.fileURL.pathExtension isEqual:@"jpg"], "asset keeps its file extension");
    MCI_CHECK([image.fileURL.path containsString:@"/Documents/MasteriCloud/"], "asset lives in Documents/MasteriCloud (%s)", image.fileURL.path.UTF8String);
    MCI_CHECK([fetched[@"extras"] count] == 2 && [[fetched[@"extras"] lastObject] isKindOfClass:[CKAsset class]], "asset arrays round-trip");
    [[NSFileManager defaultManager] removeItemAtURL:file1 error:NULL];
    MCI_CHECK([NSData dataWithContentsOfURL:image.fileURL].length == payload1.length, "the stored asset does not depend on the app's temp file");

    // Re-saving the fetched record (assets untouched) keeps them; replacing one removes the old payload.
    fetched[@"title"] = @"touched";
    CKRecord *resaved = SaveOne(db, fetched);
    MCI_CHECK(resaved && [[NSData dataWithContentsOfURL:[(CKAsset *)resaved[@"image"] fileURL]] isEqual:payload1], "untouched assets survive an update");
    NSURL *oldURL = [(CKAsset *)resaved[@"image"] fileURL];
    NSURL *file3 = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"new.png"]];
    [[@"NEW" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file3 atomically:YES];
    resaved[@"image"] = [[CKAsset alloc] initWithFileURL:file3];
    CKRecord *replaced = SaveOne(db, resaved);
    MCI_CHECK([[NSString stringWithContentsOfURL:[(CKAsset *)replaced[@"image"] fileURL] encoding:NSUTF8StringEncoding error:NULL] isEqual:@"NEW"], "replaced asset has the new content");
    MCI_CHECK(![[NSFileManager defaultManager] fileExistsAtPath:oldURL.path], "the replaced asset's old payload is deleted");
    Modify(db, nil, @[record.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(![[NSFileManager defaultManager] fileExistsAtPath:[(CKAsset *)replaced[@"image"] fileURL].path], "deleting the record deletes its assets");
}

static void TestReferences(void) {
    MCI_SECTION("references and cascade delete");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Notes");
    CKRecord *parent = [[CKRecord alloc] initWithRecordType:@"Album" recordID:RecordID(@"album-1", zone)];
    CKRecord *child = [[CKRecord alloc] initWithRecordType:@"Song" recordID:RecordID(@"song-1", zone)];
    CKRecord *grandchild = [[CKRecord alloc] initWithRecordType:@"Lyric" recordID:RecordID(@"lyric-1", zone)];
    CKRecord *unrelated = [[CKRecord alloc] initWithRecordType:@"Song" recordID:RecordID(@"song-2", zone)];
    child[@"album"] = [[CKReference alloc] initWithRecord:parent action:CKReferenceActionDeleteSelf];
    grandchild[@"song"] = [[CKReference alloc] initWithRecord:child action:CKReferenceActionDeleteSelf];
    unrelated[@"album"] = [[CKReference alloc] initWithRecord:parent action:CKReferenceActionNone];
    MCI_CHECK([Save(db, @[parent, child, grandchild, unrelated])[@"saved"] count] == 4, "graph saved");

    CKQuery *q = [[CKQuery alloc] initWithRecordType:@"Song" predicate:[NSPredicate predicateWithFormat:@"album == %@", [[CKReference alloc] initWithRecord:parent action:CKReferenceActionDeleteSelf]]];
    MCI_CHECK([Query(db, q, zone, 0, nil)[@"records"] count] >= 1, "reference equality query finds children");

    Modify(db, nil, @[parent.recordID], CKRecordSaveIfServerRecordUnchanged, YES);
    MCI_CHECK(FetchOne(db, child.recordID) == nil, "deleteSelf child is deleted with its parent");
    MCI_CHECK(FetchOne(db, grandchild.recordID) == nil, "... transitively");
    MCI_CHECK(FetchOne(db, unrelated.recordID) != nil, "a CKReferenceActionNone referrer survives");
}

static void TestChangeFeeds(void) {
    MCI_SECTION("change feeds (zone changes + database changes)");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Feed");
    CreateZone(db, zone);

    Result *empty = ZoneChanges(db, zone, nil, 0, YES, nil);
    MCI_CHECK(empty[@"token"] != nil && [empty[@"changed"] count] == 0, "empty zone: no changes, a token is returned");
    CKServerChangeToken *t0 = empty[@"token"];

    NSMutableArray *batch = [NSMutableArray array];
    for (NSString *n in @[@"a", @"b", @"c"]) {
        CKRecord *r = [[CKRecord alloc] initWithRecordType:@"Doc" recordID:RecordID(n, zone)];
        r[@"v"] = n;
        [batch addObject:r];
    }
    NSArray<CKRecord *> *saved = Save(db, batch)[@"saved"];

    Result *first = ZoneChanges(db, zone, t0, 0, YES, nil);
    MCI_CHECK([[Names(first[@"changed"]) sortedArrayUsingSelector:@selector(compare:)] isEqual:(@[@"a", @"b", @"c"])], "3 new records reported since the empty token");
    MCI_CHECK([first[@"tokenCallbacks"] intValue] >= 1, "recordZoneChangeTokensUpdatedBlock fired");
    CKServerChangeToken *t1 = first[@"token"];
    MCI_CHECK([ZoneChanges(db, zone, t1, 0, YES, nil)[@"changed"] count] == 0, "nothing new since the latest token");

    CKRecord *bUpdated = [saved[1] copy];
    bUpdated[@"v"] = @"b2";
    SaveOne(db, bUpdated);
    Modify(db, nil, @[RecordID(@"c", zone)], CKRecordSaveIfServerRecordUnchanged, YES);
    CKRecord *d = [[CKRecord alloc] initWithRecordType:@"Doc" recordID:RecordID(@"d", zone)];
    d[@"v"] = @"d";
    SaveOne(db, d);

    Result *delta = ZoneChanges(db, zone, RoundTrip(t1), 0, YES, nil);   // token that went through NSKeyedArchiver
    MCI_CHECK([[Names(delta[@"changed"]) sortedArrayUsingSelector:@selector(compare:)] isEqual:(@[@"b", @"d"])], "delta contains the updated and the new record only");
    NSDictionary *deletion = [delta[@"deleted"] firstObject];
    MCI_CHECK([delta[@"deleted"] count] == 1 && [[deletion[@"id"] recordName] isEqual:@"c"] && [deletion[@"type"] isEqual:@"Doc"], "deletion reported with its record type");
    MCI_CHECK(![delta[@"token"] isEqual:t1], "token advanced");

    Result *everything = ZoneChanges(db, zone, nil, 0, YES, nil);
    MCI_CHECK([everything[@"changed"] count] == 3 && [everything[@"deleted"] count] == 1, "fetching from nil replays the full history");

    // The deprecated pre-iOS-10 change feed.
    CKFetchRecordChangesOperation *legacy = [[CKFetchRecordChangesOperation alloc] initWithRecordZoneID:zone previousServerChangeToken:nil];
    NSMutableArray *legacyChanged = [NSMutableArray array], *legacyDeleted = [NSMutableArray array];
    __block CKServerChangeToken *legacyToken = nil;
    legacy.recordChangedBlock = ^(CKRecord *r) { [legacyChanged addObject:r.recordID.recordName]; };
    legacy.recordWithIDWasDeletedBlock = ^(CKRecordID *rid) { [legacyDeleted addObject:rid.recordName]; };
    legacy.fetchRecordChangesCompletionBlock = ^(CKServerChangeToken *t, NSData *d, NSError *e) { legacyToken = t; };
    AddAndWait(db, legacy);
    MCI_CHECK(legacyChanged.count == 3 && [legacyDeleted isEqual:@[@"c"]] && legacyToken != nil, "CKFetchRecordChangesOperation (deprecated) reports changes, deletions and a token");

    Result *limited = ZoneChanges(db, zone, nil, 1, NO, nil);
    MCI_CHECK([limited[@"more"] boolValue] && [limited[@"changed"] count] + [limited[@"deleted"] count] == 1, "resultsLimit with fetchAllChanges=NO stops early with moreComing");
    Result *drained = ZoneChanges(db, zone, nil, 1, YES, nil);
    MCI_CHECK(![drained[@"more"] boolValue] && [drained[@"changed"] count] == 3 && [drained[@"tokenCallbacks"] intValue] >= 3, "fetchAllChanges=YES keeps going until drained");
    Result *keyed = ZoneChanges(db, zone, nil, 0, YES, @[@"v"]);
    MCI_CHECK([[[keyed[@"changed"] firstObject] allKeys] isEqual:@[@"v"]], "desiredKeys applies to change feeds");

    CKServerChangeToken *bogus = nil;
    {
        id raw = [CKServerChangeToken alloc];
        SEL init = NSSelectorFromString(@"initWithData:");
        if ([raw respondsToSelector:init]) bogus = ((id (*)(id, SEL, NSData *))objc_msgSend)(raw, init, [@"not-ours" dataUsingEncoding:NSUTF8StringEncoding]);
    }
    if (bogus) {
        Result *expired = ZoneChanges(db, zone, bogus, 0, YES, nil);
        MCI_CHECK([expired[@"zoneError"] code] == CKErrorChangeTokenExpired, "a token that was not issued here is reported as expired");
    }

    // Database-level feed.
    CKFetchDatabaseChangesOperation *dbOp = [[CKFetchDatabaseChangesOperation alloc] initWithPreviousServerChangeToken:nil];
    NSMutableArray *changedZones = [NSMutableArray array], *deletedZones = [NSMutableArray array];
    __block CKServerChangeToken *dbToken = nil;
    __block BOOL dbMore = YES;
    dbOp.recordZoneWithIDChangedBlock = ^(CKRecordZoneID *z) { [changedZones addObject:z.zoneName]; };
    dbOp.recordZoneWithIDWasDeletedBlock = ^(CKRecordZoneID *z) { [deletedZones addObject:z.zoneName]; };
    dbOp.fetchDatabaseChangesCompletionBlock = ^(CKServerChangeToken *t, BOOL more, NSError *e) { dbToken = t; dbMore = more; };
    AddAndWait(db, dbOp);
    MCI_CHECK([changedZones containsObject:@"Feed"] && [changedZones containsObject:@"Notes"], "database changes list the custom zones (%s)", [changedZones componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(![changedZones containsObject:CKRecordZoneDefaultName], "... but not the default zone");
    MCI_CHECK(dbToken != nil && !dbMore, "database changes return a token");

    CKRecord *poke = [[CKRecord alloc] initWithRecordType:@"Doc" recordID:RecordID(@"e", zone)];
    SaveOne(db, poke);
    CKFetchDatabaseChangesOperation *again = [[CKFetchDatabaseChangesOperation alloc] initWithPreviousServerChangeToken:RoundTrip(dbToken)];
    NSMutableArray *changedAgain = [NSMutableArray array];
    again.recordZoneWithIDChangedBlock = ^(CKRecordZoneID *z) { [changedAgain addObject:z.zoneName]; };
    __block CKServerChangeToken *dbToken2 = nil;
    again.fetchDatabaseChangesCompletionBlock = ^(CKServerChangeToken *t, BOOL more, NSError *e) { dbToken2 = t; };
    AddAndWait(db, again);
    MCI_CHECK([changedAgain isEqual:@[@"Feed"]], "only the zone that changed is reported (%s)", [changedAgain componentsJoinedByString:@","].UTF8String);

    CKModifyRecordZonesOperation *drop = [[CKModifyRecordZonesOperation alloc] initWithRecordZonesToSave:nil recordZoneIDsToDelete:@[zone]];
    AddAndWait(db, drop);
    CKFetchDatabaseChangesOperation *afterDrop = [[CKFetchDatabaseChangesOperation alloc] initWithPreviousServerChangeToken:dbToken2];
    NSMutableArray *deletedAfter = [NSMutableArray array];
    afterDrop.recordZoneWithIDWasDeletedBlock = ^(CKRecordZoneID *z) { [deletedAfter addObject:z.zoneName]; };
    AddAndWait(db, afterDrop);
    MCI_CHECK([deletedAfter isEqual:@[@"Feed"]], "a deleted zone is reported as deleted");
    MCI_CHECK(FetchOne(db, RecordID(@"a", zone)) == nil, "the deleted zone's records are gone");
}

static void TestSubscriptions(void) {
    MCI_SECTION("subscriptions");
    CKDatabase *db = PrivateDB();
    CKQuerySubscription *query = [[CKQuerySubscription alloc] initWithRecordType:@"Item" predicate:[NSPredicate predicateWithValue:YES] subscriptionID:@"sub-query" options:CKQuerySubscriptionOptionsFiresOnRecordCreation];
    CKRecordZoneSubscription *zone = [[CKRecordZoneSubscription alloc] initWithZoneID:ZoneID(@"Notes") subscriptionID:@"sub-zone"];
    CKDatabaseSubscription *database = [[CKDatabaseSubscription alloc] initWithSubscriptionID:@"sub-db"];
    for (CKSubscription *s in @[query, zone, database]) {
        CKNotificationInfo *info = [CKNotificationInfo new];
        info.shouldSendContentAvailable = YES;
        s.notificationInfo = info;
    }
    CKModifySubscriptionsOperation *save = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:@[query, zone, database] subscriptionIDsToDelete:nil];
    __block NSArray *savedSubs = nil; __block NSError *saveError = nil;
    save.modifySubscriptionsCompletionBlock = ^(NSArray *s, NSArray *d, NSError *e) { savedSubs = s; saveError = e; };
    AddAndWait(db, save);
    MCI_CHECK(savedSubs.count == 3 && !saveError, "3 subscriptions saved");

    CKFetchSubscriptionsOperation *fetchAll = [CKFetchSubscriptionsOperation fetchAllSubscriptionsOperation];
    __block NSDictionary *subs = nil;
    fetchAll.fetchSubscriptionCompletionBlock = ^(NSDictionary *s, NSError *e) { subs = s; };
    AddAndWait(db, fetchAll);
    MCI_CHECK(subs.count == 3 && [subs[@"sub-query"] isKindOfClass:[CKQuerySubscription class]], "fetch all subscriptions (types preserved)");
    MCI_CHECK([[(CKQuerySubscription *)subs[@"sub-query"] recordType] isEqual:@"Item"] && [(CKSubscription *)subs[@"sub-zone"] notificationInfo].shouldSendContentAvailable, "subscription details round-trip");

    CKModifySubscriptionsOperation *drop = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:nil subscriptionIDsToDelete:@[@"sub-query", @"sub-zone", @"sub-db"]];
    __block NSArray *dropped = nil;
    drop.modifySubscriptionsCompletionBlock = ^(NSArray *s, NSArray *d, NSError *e) { dropped = d; };
    AddAndWait(db, drop);
    MCI_CHECK(dropped.count == 3, "subscriptions deleted");

    CKFetchSubscriptionsOperation *gone = [[CKFetchSubscriptionsOperation alloc] initWithSubscriptionIDs:@[@"sub-query"]];
    __block NSError *goneError = nil;
    gone.fetchSubscriptionCompletionBlock = ^(NSDictionary *s, NSError *e) { goneError = e; };
    AddAndWait(db, gone);
    MCI_CHECK(ItemError(goneError, @"sub-query").code == CKErrorUnknownItem, "deleted subscription is unknown");
}

static void TestOperationSemantics(void) {
    MCI_SECTION("operation lifecycle");
    CKDatabase *db = PrivateDB();
    NSMutableArray *order = [NSMutableArray array];

    CKFetchRecordsOperation *first = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[RecordID(@"dep-1", nil)]];
    CKFetchRecordsOperation *second = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[RecordID(@"dep-2", nil)]];
    first.fetchRecordsCompletionBlock = ^(NSDictionary *r, NSError *e) { @synchronized (order) { [order addObject:@"first"]; } };
    second.fetchRecordsCompletionBlock = ^(NSDictionary *r, NSError *e) { @synchronized (order) { [order addObject:@"second"]; } };
    [second addDependency:first];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    second.completionBlock = ^{ dispatch_semaphore_signal(done); };
    [db addOperation:second];   // added first on purpose
    [db addOperation:first];
    MCI_CHECK(MCIWait(done, kTimeout) && [order isEqual:(@[@"first", @"second"])], "addDependency is honoured (%s)", [order componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(first.isFinished && second.isFinished && !first.isExecuting, "operations report isFinished");

    CKFetchRecordsOperation *waited = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[RecordID(@"w", nil)]];
    __block BOOL called = NO;
    waited.fetchRecordsCompletionBlock = ^(NSDictionary *r, NSError *e) { called = YES; };
    [db addOperation:waited];
    [waited waitUntilFinished];
    MCI_CHECK(called && waited.isFinished, "waitUntilFinished returns after the blocks ran");

    // An operation that is cancelled before it can run still reports to its completion block.
    NSOperation *blocker = [NSBlockOperation blockOperationWithBlock:^{ [NSThread sleepForTimeInterval:0.5]; }];
    CKFetchRecordsOperation *cancelled = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[RecordID(@"c", nil)]];
    [cancelled addDependency:blocker];
    __block NSError *cancelError = nil;
    dispatch_semaphore_t cancelDone = dispatch_semaphore_create(0);
    cancelled.fetchRecordsCompletionBlock = ^(NSDictionary *r, NSError *e) { cancelError = e; dispatch_semaphore_signal(cancelDone); };
    [db addOperation:cancelled];
    [[NSOperationQueue new] addOperation:blocker];
    [cancelled cancel];
    MCI_CHECK(MCIWait(cancelDone, kTimeout) && cancelError.code == CKErrorOperationCancelled, "cancelled operation completes with CKErrorOperationCancelled");

    // The real framework runs callbacks on their own queues, so apps may block in one until a later operation
    // completes. That must not deadlock the emulation's (otherwise strictly ordered) operation queue.
    {
        CKFetchRecordsOperation *blocking = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[RecordID(@"blocking-1", nil)]];
        CKFetchRecordsOperation *later = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[RecordID(@"blocking-2", nil)]];
        dispatch_semaphore_t laterDone = dispatch_semaphore_create(0), blockingDone = dispatch_semaphore_create(0);
        __block BOOL sawLater = NO;
        later.fetchRecordsCompletionBlock = ^(NSDictionary *r, NSError *e) { dispatch_semaphore_signal(laterDone); };
        blocking.fetchRecordsCompletionBlock = ^(NSDictionary *r, NSError *e) {
            sawLater = MCIWait(laterDone, 10);   // waits for an operation queued behind this one
            dispatch_semaphore_signal(blockingDone);
        };
        [db addOperation:blocking];
        [db addOperation:later];
        MCI_CHECK(MCIWait(blockingDone, 20) && sawLater, "a callback may block on a later operation without deadlocking the queue");
    }

    // Container-level add: defaults to the private database.
    CKRecord *viaContainer = [[CKRecord alloc] initWithRecordType:@"Via" recordID:RecordID(@"via-container", nil)];
    CKModifyRecordsOperation *op = [[CKModifyRecordsOperation alloc] initWithRecordsToSave:@[viaContainer] recordIDsToDelete:nil];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSArray *savedVia = nil;
    op.modifyRecordsCompletionBlock = ^(NSArray *s, NSArray *d, NSError *e) { savedVia = s; dispatch_semaphore_signal(sem); };
    [Container() addOperation:op];
    MCI_CHECK(MCIWait(sem, kTimeout) && savedVia.count == 1, "CKContainer addOperation: runs database operations");

    // Public database is independent from the private one.
    CKRecord *pub = [[CKRecord alloc] initWithRecordType:@"Pub" recordID:RecordID(@"pub-1", nil)];
    pub[@"x"] = @1;
    SaveOne(PublicDB(), pub);
    MCI_CHECK(FetchOne(PublicDB(), pub.recordID) != nil && FetchOne(PrivateDB(), pub.recordID) == nil, "public and private databases are separate");
    CKRecord *shared = [[CKRecord alloc] initWithRecordType:@"Sh" recordID:RecordID(@"sh-1", nil)];
    Result *sharedSave = Save(Container().sharedCloudDatabase, @[shared]);
    MCI_CHECK(sharedSave[@"error"] != nil, "the shared database is read-only");

    CKFetchWebAuthTokenOperation *webToken = [[CKFetchWebAuthTokenOperation alloc] initWithAPIToken:@"api-token"];
    __block NSString *token = nil; __block NSError *tokenError = nil;
    dispatch_semaphore_t tokenSem = dispatch_semaphore_create(0);
    webToken.fetchWebAuthTokenCompletionBlock = ^(NSString *t, NSError *e) { token = t; tokenError = e; dispatch_semaphore_signal(tokenSem); };
    [Container() addOperation:webToken];
    MCI_CHECK(MCIWait(tokenSem, kTimeout) && token.length >= 32 && !tokenError, "CKFetchWebAuthTokenOperation returns a token");

    // Sharing and identity APIs answer politely instead of crashing.
    CKFetchShareMetadataOperation *meta = [[CKFetchShareMetadataOperation alloc] initWithShareURLs:@[[NSURL URLWithString:@"https://www.icloud.com/share/x"]]];
    __block NSError *metaError = nil;
    dispatch_semaphore_t metaSem = dispatch_semaphore_create(0);
    meta.fetchShareMetadataCompletionBlock = ^(NSError *e) { metaError = e; dispatch_semaphore_signal(metaSem); };
    [Container() addOperation:meta];
    MCI_CHECK(MCIWait(metaSem, kTimeout) && metaError != nil, "share operations fail cleanly (%ld)", (long)metaError.code);
}

static void TestPersistence(void) {
    MCI_SECTION("persistence (simulated relaunch)");
    CKDatabase *db = PrivateDB();
    CKRecordZoneID *zone = ZoneID(@"Persist");
    CreateZone(db, zone);
    CKRecord *record = [[CKRecord alloc] initWithRecordType:@"P" recordID:RecordID(@"persist-1", zone)];
    record[@"v"] = @"survives";
    CKRecord *saved = SaveOne(db, record);
    CKServerChangeToken *token = ZoneChanges(db, zone, nil, 0, YES, nil)[@"token"];
    CKRecord *second = [[CKRecord alloc] initWithRecordType:@"P" recordID:RecordID(@"persist-2", zone)];
    SaveOne(db, second);

    NSURL *root = [NSURL fileURLWithPath:[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"MasteriCloud/CloudKit"]];
    NSDirectoryEnumerator *walk = [[NSFileManager defaultManager] enumeratorAtURL:root includingPropertiesForKeys:nil options:0 errorHandler:nil];
    int ckrecords = 0;
    for (NSURL *url in walk) if ([url.pathExtension isEqual:@"ckrecord"]) ckrecords++;
    MCI_CHECK(ckrecords >= 2, "records are real files under Documents/MasteriCloud/CloudKit (%d .ckrecord files)", ckrecords);

    void (*reset)(void) = dlsym(RTLD_DEFAULT, "MCICloudKitResetForTesting");
    MCI_CHECK(reset != NULL, "test hook available");
    if (!reset) return;
    reset();   // forget every in-memory store, like a new process

    CKDatabase *fresh = [CKContainer defaultContainer].privateCloudDatabase;
    CKRecord *again = FetchOne(fresh, record.recordID);
    MCI_CHECK([again[@"v"] isEqual:@"survives"], "record survives a reload from disk");
    MCI_CHECK([again.recordChangeTag isEqual:saved.recordChangeTag] && [again.creationDate isEqual:saved.creationDate], "system fields survive a reload");
    Result *delta = ZoneChanges(fresh, zone, RoundTrip(token), 0, YES, nil);
    MCI_CHECK([Names(delta[@"changed"]) isEqual:@[@"persist-2"]], "a change token issued before the reload still works after it");
    CKFetchRecordZonesOperation *zones = [CKFetchRecordZonesOperation fetchAllRecordZonesOperation];
    __block NSDictionary *found = nil;
    zones.fetchRecordZonesCompletionBlock = ^(NSDictionary *z, NSError *e) { found = z; };
    AddAndWait(fresh, zones);
    MCI_CHECK(found[zone] != nil, "zones survive a reload");
}

/// Waits (up to `seconds`) until `condition` holds.
static BOOL WaitFor(double seconds, BOOL (^condition)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([deadline timeIntervalSinceNow] > 0) {
        if (condition()) return YES;
        [NSThread sleepForTimeInterval:0.1];
    }
    return condition();
}

static NSArray<NSString *> *TitlesOfThings(NSManagedObjectContext *context) {
    __block NSArray *titles = @[];
    [context performBlockAndWait:^{
        NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"Thing"];
        request.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"title" ascending:YES]];
        titles = [[context executeFetchRequest:request error:NULL] valueForKey:@"title"] ?: @[];
    }];
    return titles;
}

static void TestCoreDataMirroring(void) {
    MCI_SECTION("NSPersistentCloudKitContainer (Core Data's own mirroring, on the local store)");
    NSAttributeDescription *title = [NSAttributeDescription new];
    title.name = @"title";
    title.attributeType = NSStringAttributeType;
    title.optional = YES;
    NSEntityDescription *entity = [NSEntityDescription new];
    entity.name = @"Thing";
    entity.properties = @[title];
    NSManagedObjectModel *model = [NSManagedObjectModel new];
    model.entities = @[entity];

    NSString *containerName = @"iCloud.com.example.mirror";
    NSPersistentCloudKitContainer *container = [[NSPersistentCloudKitContainer alloc] initWithName:@"Mirror" managedObjectModel:model];
    NSURL *storeURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"Mirror.sqlite"]];
    [[NSFileManager defaultManager] removeItemAtURL:storeURL error:NULL];
    NSPersistentStoreDescription *description = [[NSPersistentStoreDescription alloc] initWithURL:storeURL];
    description.cloudKitContainerOptions = [[NSPersistentCloudKitContainerOptions alloc] initWithContainerIdentifier:containerName];
    description.shouldMigrateStoreAutomatically = YES;
    [description setOption:@YES forKey:NSPersistentHistoryTrackingKey];
    [description setOption:@YES forKey:NSPersistentStoreRemoteChangeNotificationPostOptionKey];
    container.persistentStoreDescriptions = @[description];

    // Core Data announces every mirroring step (setup / import / export).
    NSMutableArray<NSString *> *events = [NSMutableArray array];
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName:NSPersistentCloudKitContainerEventChangedNotification object:container queue:nil usingBlock:^(NSNotification *note) {
        NSPersistentCloudKitContainerEvent *event = note.userInfo[NSPersistentCloudKitContainerEventUserInfoKey];
        if (!event.endDate) return;
        @synchronized (events) {
            [events addObject:[NSString stringWithFormat:@"%ld:%@", (long)event.type, event.succeeded ? @"ok" : (event.error.localizedDescription ?: @"failed")]];
        }
    }];
    BOOL (^succeeded)(NSString *) = ^BOOL(NSString *prefix) {
        @synchronized (events) { return [events containsObject:[prefix stringByAppendingString:@"ok"]]; }
    };
    __block NSError *loadError = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [container loadPersistentStoresWithCompletionHandler:^(NSPersistentStoreDescription *d, NSError *e) { loadError = e; dispatch_semaphore_signal(sem); }];
    MCI_CHECK(MCIWait(sem, 30) && !loadError, "container loads without the iCloud entitlement (%s)", loadError.description.UTF8String);
    MCI_CHECK(description.cloudKitContainerOptions != nil, "the app still sees the options it configured");
    MCI_CHECK(WaitFor(20, ^BOOL { return succeeded(@"0:"); }), "Core Data sets its mirroring up (%s)", [[events componentsJoinedByString:@","] UTF8String]);

    NSManagedObjectContext *context = container.viewContext;
    [context performBlockAndWait:^{
        NSManagedObject *o = [NSEntityDescription insertNewObjectForEntityForName:@"Thing" inManagedObjectContext:context];
        [o setValue:@"saved locally" forKey:@"title"];
        NSError *saveError = nil;
        [context save:&saveError];
        MCI_CHECK(saveError == nil, "save succeeds");
    }];
    MCI_CHECK([TitlesOfThings(context) isEqual:@[@"saved locally"]], "data is stored and readable");
    MCI_CHECK([[NSFileManager defaultManager] fileExistsAtPath:storeURL.path], "the SQLite store is a local file");

    // The export lands in CloudKit as records: they are in the local CloudKit store like any other app's.
    CKDatabase *cloud = [[CKContainer containerWithIdentifier:containerName] privateCloudDatabase];
    __block CKRecordZoneID *mirrorZone = nil;
    BOOL exported = WaitFor(25, ^BOOL {
        for (CKRecordZone *zone in AllZones(cloud)) if ([zone.zoneID.zoneName hasPrefix:@"com.apple.coredata"]) mirrorZone = zone.zoneID;
        return mirrorZone && [ZoneChanges(cloud, mirrorZone, nil, 0, YES, nil)[@"changed"] count] > 0;
    });
    MCI_CHECK(exported, "Core Data exports its objects to CloudKit (zone %s)", mirrorZone.zoneName.UTF8String);
    CKRecord *mirrored = nil;
    for (CKRecord *record in ZoneChanges(cloud, mirrorZone, nil, 0, YES, nil)[@"changed"]) if ([record.recordType isEqual:@"CD_Thing"]) mirrored = record;
    MCI_CHECK([mirrored[@"CD_title"] isEqual:@"saved locally"] && [mirrored[@"CD_entityName"] isEqual:@"Thing"], "...as a CD_Thing record carrying the title (%s)", mirrored.allKeys.description.UTF8String);
    MCI_CHECK(WaitFor(20, ^BOOL { return succeeded(@"2:"); }), "...and reports the export as succeeded (%s)", [[events componentsJoinedByString:@","] UTF8String]);

    // Another device edits and adds objects: the push wakes Core Data, which imports them.
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSString *key in mirrored.allKeys) {
        id value = mirrored[key];
        if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]]) fields[key] = value;
    }
    fields[@"CD_title"] = @"from another device";
    NSString *remoteName = [NSUUID UUID].UUIDString;
    NSDictionary *saved = Simulate(@{ @"op": @"save", @"container": containerName, @"zone": mirrorZone.zoneName, @"type": @"CD_Thing", @"name": remoteName, @"fields": fields });
    MCI_CHECK([saved[@"ok"] boolValue], "a record from another device is saved into the mirroring zone (%s)", saved.description.UTF8String);
    BOOL imported = WaitFor(25, ^BOOL { return [TitlesOfThings(context) containsObject:@"from another device"]; });
    MCI_CHECK(imported, "Core Data imports it without being asked (%s)", [TitlesOfThings(context) componentsJoinedByString:@","].UTF8String);
    MCI_CHECK(succeeded(@"1:"), "...and reports an import (%s)", [[events componentsJoinedByString:@","] UTF8String]);
    Simulate(@{ @"op": @"delete", @"container": containerName, @"zone": mirrorZone.zoneName, @"name": remoteName });
    MCI_CHECK(WaitFor(25, ^BOOL { return ![TitlesOfThings(context) containsObject:@"from another device"]; }), "a deletion on the other device removes the object");

    // Debug builds commonly call this; it must not take the app down (an NSException would).
    BOOL threw = NO, initialized = NO;
    NSError *schemaError = nil;
    @try {
        initialized = [container initializeCloudKitSchemaWithOptions:NSPersistentCloudKitContainerSchemaInitializationOptionsNone error:&schemaError];
    } @catch (NSException *exception) {
        threw = YES;
        printf("        initializeCloudKitSchema threw: %s\n", exception.reason.UTF8String);
    }
    MCI_CHECK(!threw && initialized && !schemaError, "initializeCloudKitSchema succeeds (%s)", schemaError ? schemaError.localizedDescription.UTF8String : "no error");
    MCI_CHECK([TitlesOfThings(context) isEqual:@[@"saved locally"]], "...and leaves the app's data alone");
    [[NSNotificationCenter defaultCenter] removeObserver:observer];
    @synchronized (events) {
        for (NSString *e in events) if (![e hasSuffix:@"ok"]) printf("        mirroring event: %s\n", e.UTF8String);
        BOOL anyFailed = NO;
        for (NSString *e in events) if (![e hasSuffix:@"ok"]) anyFailed = YES;
        MCI_CHECK(!anyFailed, "no mirroring step failed (%lu events)", (unsigned long)events.count);
    }
}

#pragma mark - Entry

extern void MCIRunSwiftTests(void) __attribute__((weak_import));

void MCIRunTests(void) {
    TestContainerAndAccount();
    TestZones();
    TestRecordLifecycle();
    TestConvenienceAPI();
    TestServerLimits();
    TestQueries();
    TestServerSideQueryFeatures();
    TestSharingOwnerSide();
    TestSharingAsParticipant();
    TestSharingUI();
    TestPushNotifications();
    TestEncryptedValues();
    TestAssets();
    TestReferences();
    TestChangeFeeds();
    TestSubscriptions();
    TestOperationSemantics();
    TestPersistence();
    TestCoreDataMirroring();
    if (MCIRunSwiftTests) MCIRunSwiftTests();
}
