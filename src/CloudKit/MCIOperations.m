//
//  MCIOperations.m
//  MasteriCloud
//
//  Executes CloudKit operations against the local store.
//
//  Every CKOperation subclass funnels into CKOperation's start/main. We keep NSOperation's own state
//  machine (so dependencies, completionBlock, isFinished KVO, waitUntilFinished all behave) by
//  restoring NSOperation's start/isExecuting/isFinished/... implementations on CKOperation, and
//  replacing -main with a dispatcher that runs the operation against MCICloudStore. The operation's
//  blocks are invoked synchronously from -main, in the order the real framework uses.
//

#import "MCICloudKit.h"
#import "MCICloudKitInternal.h"
#import "MCICloudStoreInternal.h"
#import "MCISharing.h"
#import "MCINotifications.h"
#import <objc/message.h>

#pragma mark - Reflection helpers (block properties differ between OS versions)

static id MCIObj(id object, const char *selector) {
    SEL sel = sel_registerName(selector);
    return [object respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(object, sel) : nil;
}

static NSUInteger MCIUInt(id object, const char *selector) {
    SEL sel = sel_registerName(selector);
    return [object respondsToSelector:sel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(object, sel) : 0;
}

static BOOL MCIBoolProp(id object, const char *selector, BOOL fallback) {
    SEL sel = sel_registerName(selector);
    return [object respondsToSelector:sel] ? ((BOOL (*)(id, SEL))objc_msgSend)(object, sel) : fallback;
}

static BOOL MCIBoolIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    return ivar ? *(BOOL *)((__bridge void *)object + ivar_getOffset(ivar)) : NO;
}

static BOOL MCIIs(id object, const char *className) {
    Class cls = objc_getClass(className);
    return cls && [object isKindOfClass:cls];
}

static const void *kOperationContainerKey = &kOperationContainerKey;

void MCISetOperationContainer(CKOperation *operation, MCIContainer *container) {
    objc_setAssociatedObject(operation, kOperationContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static MCIContainer *MCIContainerForOperation(CKOperation *op) {
    MCIContainer *container = objc_getAssociatedObject(op, kOperationContainerKey);
    if (container) return container;
    id candidate = [MCIObj(op, "configuration") valueForKey:@"container"];
    if ([candidate isKindOfClass:[MCIContainer class]]) return candidate;
    return (MCIContainer *)MCIContainerForIdentifier(nil);
}

static MCIDatabase *MCIDatabaseForOperation(CKOperation *op) {
    CKDatabase *database = MCIObj(op, "database");
    if ([database isKindOfClass:[MCIDatabase class]]) return (MCIDatabase *)database;
    return (MCIDatabase *)MCIContainerForOperation(op).privateCloudDatabase;
}

static NSArray *MCIArrayOrEmpty(NSArray *array) { return array ?: @[]; }

#pragma mark - Failing an operation as a whole

/// Delivers `error` to the operation's final completion block, the way the framework does for
/// cancelled, rejected or unsupported operations.
static void MCIFailOperation(CKOperation *op, NSError *error) {
    if (MCIIs(op, "CKModifyRecordsOperation")) {
        void (^block)(NSArray *, NSArray *, NSError *) = MCIObj(op, "modifyRecordsCompletionBlock");
        if (block) block(nil, nil, error);
    } else if (MCIIs(op, "CKFetchRecordsOperation")) {
        void (^block)(NSDictionary *, NSError *) = MCIObj(op, "fetchRecordsCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKQueryOperation")) {
        void (^block)(CKQueryCursor *, NSError *) = MCIObj(op, "queryCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKFetchRecordZoneChangesOperation")) {
        void (^block)(NSError *) = MCIObj(op, "fetchRecordZoneChangesCompletionBlock");
        if (block) block(error);
    } else if (MCIIs(op, "CKFetchDatabaseChangesOperation")) {
        void (^block)(CKServerChangeToken *, BOOL, NSError *) = MCIObj(op, "fetchDatabaseChangesCompletionBlock");
        if (block) block(nil, NO, error);
    } else if (MCIIs(op, "CKModifyRecordZonesOperation")) {
        void (^block)(NSArray *, NSArray *, NSError *) = MCIObj(op, "modifyRecordZonesCompletionBlock");
        if (block) block(nil, nil, error);
    } else if (MCIIs(op, "CKFetchRecordZonesOperation")) {
        void (^block)(NSDictionary *, NSError *) = MCIObj(op, "fetchRecordZonesCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKModifySubscriptionsOperation")) {
        void (^block)(NSArray *, NSArray *, NSError *) = MCIObj(op, "modifySubscriptionsCompletionBlock");
        if (block) block(nil, nil, error);
    } else if (MCIIs(op, "CKFetchSubscriptionsOperation")) {
        void (^block)(NSDictionary *, NSError *) = MCIObj(op, "fetchSubscriptionCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKFetchRecordChangesOperation")) {
        void (^block)(CKServerChangeToken *, NSData *, NSError *) = MCIObj(op, "fetchRecordChangesCompletionBlock");
        if (block) block(nil, nil, error);
    } else if (MCIIs(op, "CKFetchShareParticipantsOperation")) {
        void (^block)(NSError *) = MCIObj(op, "fetchShareParticipantsCompletionBlock");
        if (block) block(error);
    } else if (MCIIs(op, "CKFetchShareMetadataOperation")) {
        void (^block)(NSError *) = MCIObj(op, "fetchShareMetadataCompletionBlock");
        if (block) block(error);
    } else if (MCIIs(op, "CKAcceptSharesOperation")) {
        void (^block)(NSError *) = MCIObj(op, "acceptSharesCompletionBlock");
        if (block) block(error);
    } else if (MCIIs(op, "CKFetchWebAuthTokenOperation")) {
        void (^block)(NSString *, NSError *) = MCIObj(op, "fetchWebAuthTokenCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKFetchNotificationChangesOperation")) {
        void (^block)(CKServerChangeToken *, NSError *) = MCIObj(op, "fetchNotificationChangesCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKMarkNotificationsReadOperation")) {
        void (^block)(NSArray *, NSError *) = MCIObj(op, "markNotificationsReadCompletionBlock");
        if (block) block(nil, error);
    } else if (MCIIs(op, "CKModifyBadgeOperation")) {
        void (^block)(NSError *) = MCIObj(op, "modifyBadgeCompletionBlock");
        if (block) block(error);
    } else if (MCIIs(op, "CKDiscoverAllUserIdentitiesOperation")) {
        void (^block)(NSError *) = MCIObj(op, "discoverAllUserIdentitiesCompletionBlock");
        if (block) block(error);
    } else if (MCIIs(op, "CKDiscoverUserIdentitiesOperation")) {
        void (^block)(NSError *) = MCIObj(op, "discoverUserIdentitiesCompletionBlock");
        if (block) block(error);
    } else {
        MCILog(@"CloudKit: unsupported operation %@ finished with %@", NSStringFromClass([op class]), error);
    }
}

#pragma mark - Records

/// CloudKit takes at most this many records (saves plus deletions) or record IDs in one request.
static const NSUInteger kMCIMaxItemsPerRequest = 400;

static NSError *MCIRequestTooLargeError(NSUInteger count) {
    return MCICKError(CKErrorLimitExceeded, [NSString stringWithFormat:@"The request has %lu items; CloudKit accepts at most %lu per operation", (unsigned long)count, (unsigned long)kMCIMaxItemsPerRequest], nil);
}

static void MCIRunModifyRecords(CKModifyRecordsOperation *op, MCIDatabase *database) {
    NSArray<CKRecord *> *toSave = MCIArrayOrEmpty(op.recordsToSave);
    NSArray<CKRecordID *> *toDelete = MCIArrayOrEmpty(op.recordIDsToDelete);
    if (toSave.count + toDelete.count > kMCIMaxItemsPerRequest) {
        MCIFailOperation(op, MCIRequestTooLargeError(toSave.count + toDelete.count));
        return;
    }
    MCIModifyResult *result = [database.databaseStore saveRecords:toSave deleteIDs:toDelete policy:op.savePolicy atomic:op.atomic];

    NSMutableDictionary<CKRecordID *, CKRecord *> *savedByID = [NSMutableDictionary dictionary];
    for (CKRecord *record in result.saved) savedByID[record.recordID] = record;
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];

    void (^progress)(CKRecord *, double) = MCIObj(op, "perRecordProgressBlock");
    void (^perSave)(CKRecordID *, CKRecord *, NSError *) = MCIObj(op, "perRecordSaveBlock");
    void (^perComplete)(CKRecord *, NSError *) = MCIObj(op, "perRecordCompletionBlock");
    for (CKRecord *original in toSave) {
        CKRecordID *recordID = original.recordID;
        NSError *error = result.saveErrors[recordID];
        CKRecord *saved = savedByID[recordID];
        if (error) {
            itemErrors[recordID] = error;
            if (perSave) perSave(recordID, nil, error);
            if (perComplete) perComplete(original, error);
        } else if (saved) {
            if (progress) progress(saved, 1.0);
            if (perSave) perSave(recordID, saved, nil);
            if (perComplete) perComplete(saved, nil);
        }
    }
    void (^perDelete)(CKRecordID *, NSError *) = MCIObj(op, "perRecordDeleteBlock");
    for (CKRecordID *recordID in toDelete) {
        NSError *error = result.deleteErrors[recordID];
        if (error) itemErrors[recordID] = error;
        if (perDelete) perDelete(recordID, error);
    }

    void (^completion)(NSArray *, NSArray *, NSError *) = MCIObj(op, "modifyRecordsCompletionBlock");
    if (completion) {
        NSError *opError = itemErrors.count ? MCIPartialFailureError(itemErrors) : nil;
        BOOL totalFailure = opError && !result.saved.count && !result.deleted.count;
        completion(totalFailure ? nil : result.saved, totalFailure ? nil : result.deleted, opError);
    }
}

static CKRecord *MCICurrentUserRecord(void) {
    CKRecord *record = [[CKRecord alloc] initWithRecordType:CKRecordTypeUserRecord recordID:MCILocalUserRecordID()];
    MCIMarkRecordClean(record);
    return record;
}

static void MCIRunFetchRecords(CKFetchRecordsOperation *op, MCIDatabase *database) {
    NSArray<CKRecordID *> *ids = op.recordIDs;
    if (MCIBoolIvar(op, "_isFetchCurrentUserOperation")) ids = @[MCILocalUserRecordID()];
    if (ids.count > kMCIMaxItemsPerRequest) {
        MCIFailOperation(op, MCIRequestTooLargeError(ids.count));
        return;
    }

    NSMutableDictionary<CKRecordID *, CKRecord *> *fetched = [NSMutableDictionary dictionary];
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    void (^perRecord)(CKRecord *, CKRecordID *, NSError *) = MCIObj(op, "perRecordCompletionBlock");
    void (^progress)(CKRecordID *, double) = MCIObj(op, "perRecordProgressBlock");
    for (CKRecordID *recordID in MCIArrayOrEmpty(ids)) {
        NSError *error = nil;
        CKRecord *record;
        if ([recordID.recordName isEqualToString:MCILocalUserName]) {
            record = MCICurrentUserRecord();
        } else {
            record = [database.databaseStore fetchRecordID:recordID desiredKeys:op.desiredKeys error:&error];
        }
        if (record) {
            fetched[recordID] = record;
            if (progress) progress(recordID, 1.0);
            if (perRecord) perRecord(record, recordID, nil);
        } else {
            itemErrors[recordID] = error;
            if (perRecord) perRecord(nil, recordID, error);
        }
    }
    void (^completion)(NSDictionary *, NSError *) = MCIObj(op, "fetchRecordsCompletionBlock");
    if (completion) completion(itemErrors.count && !fetched.count ? nil : fetched, itemErrors.count ? MCIPartialFailureError(itemErrors) : nil);
}

#pragma mark - Queries

/// Cursors are opaque to apps; ours are ids into this in-memory registry of the not-yet-delivered records.
static NSMutableDictionary<NSString *, NSArray<CKRecord *> *> *MCICursorRegistry(void) {
    static NSMutableDictionary *registry;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ registry = [NSMutableDictionary dictionary]; });
    return registry;
}

static CKQueryCursor *MCIMakeCursor(NSString *identifier, CKRecordZoneID *zoneID) {
    CKQueryCursor *cursor = MCIAllocRaw([CKQueryCursor class]);
    SEL initSel = sel_registerName("initWithData:zoneID:");
    if (![cursor respondsToSelector:initSel]) return nil;
    return ((id (*)(id, SEL, NSData *, CKRecordZoneID *))objc_msgSend)(cursor, initSel, [identifier dataUsingEncoding:NSUTF8StringEncoding], zoneID);
}

static NSString *MCICursorIdentifier(CKQueryCursor *cursor) {
    NSData *data = MCIObj(cursor, "data");
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

static void MCIRunQuery(CKQueryOperation *op, MCIDatabase *database) {
    NSArray<CKRecord *> *remaining = nil;
    NSError *error = nil;
    CKRecordZoneID *zoneID = op.zoneID;
    if (op.cursor) {
        NSString *identifier = MCICursorIdentifier(op.cursor);
        @synchronized (MCICursorRegistry()) {
            remaining = MCICursorRegistry()[identifier ?: @""];
            [MCICursorRegistry() removeObjectForKey:identifier ?: @""];
        }
        zoneID = MCIObj(op.cursor, "zoneID");
        if (!remaining) error = MCICKError(CKErrorInvalidArguments, @"The query cursor is no longer valid", nil);
    } else if (op.query) {
        remaining = [database.databaseStore recordsMatchingQuery:op.query inZoneID:zoneID error:&error];
    } else {
        error = MCICKError(CKErrorInvalidArguments, @"A query or a cursor is required", nil);
    }

    void (^completion)(CKQueryCursor *, NSError *) = MCIObj(op, "queryCompletionBlock");
    if (error) {
        if (completion) completion(nil, error);
        return;
    }

    NSUInteger limit = op.resultsLimit;   // 0 = CKQueryOperationMaximumResults: deliver everything at once
    NSArray<CKRecord *> *page = remaining;
    CKQueryCursor *next = nil;
    if (limit > 0 && remaining.count > limit) {
        page = [remaining subarrayWithRange:NSMakeRange(0, limit)];
        NSString *identifier = [NSUUID UUID].UUIDString;
        @synchronized (MCICursorRegistry()) {
            MCICursorRegistry()[identifier] = [remaining subarrayWithRange:NSMakeRange(limit, remaining.count - limit)];
            if (MCICursorRegistry().count > 64) [MCICursorRegistry() removeObjectForKey:MCICursorRegistry().allKeys.firstObject];
        }
        next = MCIMakeCursor(identifier, zoneID ?: [CKRecordZone defaultRecordZone].zoneID);
    }

    void (^matched)(CKRecordID *, CKRecord *, NSError *) = MCIObj(op, "recordMatchedBlock");
    void (^fetched)(CKRecord *) = MCIObj(op, "recordFetchedBlock");
    for (CKRecord *record in page) {
        MCIFilterRecordToKeys(record, op.desiredKeys);
        if (matched) matched(record.recordID, record, nil);
        if (fetched) fetched(record);
    }
    if (completion) completion(next, nil);
}

#pragma mark - Zones

static void MCIRunModifyZones(CKModifyRecordZonesOperation *op, MCIDatabase *database) {
    MCIDatabaseStore *store = database.databaseStore;
    NSMutableArray<CKRecordZone *> *saved = [NSMutableArray array];
    NSMutableArray<CKRecordZoneID *> *deleted = [NSMutableArray array];
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    void (^perSave)(CKRecordZoneID *, CKRecordZone *, NSError *) = MCIObj(op, "perRecordZoneSaveBlock");
    void (^perDelete)(CKRecordZoneID *, NSError *) = MCIObj(op, "perRecordZoneDeleteBlock");

    for (CKRecordZone *zone in MCIArrayOrEmpty(op.recordZonesToSave)) {
        NSError *error = nil;
        CKRecordZone *result = [store saveZone:zone error:&error];
        if (result) [saved addObject:result]; else itemErrors[zone.zoneID] = error;
        if (perSave) perSave(zone.zoneID, result, error);
    }
    for (CKRecordZoneID *zoneID in MCIArrayOrEmpty(op.recordZoneIDsToDelete)) {
        NSError *error = nil;
        if ([store deleteZoneID:zoneID error:&error]) [deleted addObject:zoneID]; else itemErrors[zoneID] = error;
        if (perDelete) perDelete(zoneID, error);
    }
    void (^completion)(NSArray *, NSArray *, NSError *) = MCIObj(op, "modifyRecordZonesCompletionBlock");
    if (completion) {
        NSError *opError = itemErrors.count ? MCIPartialFailureError(itemErrors) : nil;
        BOOL totalFailure = opError && !saved.count && !deleted.count;
        completion(totalFailure ? nil : saved, totalFailure ? nil : deleted, opError);
    }
}

static void MCIRunFetchZones(CKFetchRecordZonesOperation *op, MCIDatabase *database) {
    MCIDatabaseStore *store = database.databaseStore;
    NSMutableDictionary<CKRecordZoneID *, CKRecordZone *> *fetched = [NSMutableDictionary dictionary];
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    void (^perZone)(CKRecordZoneID *, CKRecordZone *, NSError *) = MCIObj(op, "perRecordZoneCompletionBlock");

    if (!op.recordZoneIDs) {
        for (CKRecordZone *zone in [store allZones]) {
            fetched[zone.zoneID] = zone;
            if (perZone) perZone(zone.zoneID, zone, nil);
        }
    } else {
        for (CKRecordZoneID *zoneID in op.recordZoneIDs) {
            CKRecordZone *zone = [store zoneForID:zoneID];
            NSError *error = zone ? nil : MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
            if (zone) fetched[zoneID] = zone; else itemErrors[zoneID] = error;
            if (perZone) perZone(zoneID, zone, error);
        }
    }
    void (^completion)(NSDictionary *, NSError *) = MCIObj(op, "fetchRecordZonesCompletionBlock");
    if (completion) completion(itemErrors.count && !fetched.count ? nil : fetched, itemErrors.count ? MCIPartialFailureError(itemErrors) : nil);
}

#pragma mark - Change feeds

static void MCIRunFetchZoneChanges(CKFetchRecordZoneChangesOperation *op, MCIDatabase *database) {
    MCIDatabaseStore *store = database.databaseStore;
    NSDictionary *configs = MCIObj(op, "configurationsByRecordZoneID") ?: MCIObj(op, "optionsByRecordZoneID");
    BOOL fetchAll = MCIBoolProp(op, "fetchAllChanges", YES);

    void (^changedOld)(CKRecord *) = MCIObj(op, "recordChangedBlock");
    void (^changed)(CKRecordID *, CKRecord *, NSError *) = MCIObj(op, "recordWasChangedBlock");
    void (^deletedBlock)(CKRecordID *, CKRecordType) = MCIObj(op, "recordWithIDWasDeletedBlock");
    void (^tokenUpdated)(CKRecordZoneID *, CKServerChangeToken *, NSData *) = MCIObj(op, "recordZoneChangeTokensUpdatedBlock");
    void (^zoneDone)(CKRecordZoneID *, CKServerChangeToken *, NSData *, BOOL, NSError *) = MCIObj(op, "recordZoneFetchCompletionBlock");

    NSMutableDictionary *zoneErrors = [NSMutableDictionary dictionary];
    for (CKRecordZoneID *zoneID in MCIArrayOrEmpty(op.recordZoneIDs)) {
        id config = configs[zoneID];
        CKServerChangeToken *token = MCIObj(config, "previousServerChangeToken");
        NSUInteger limit = MCIUInt(config, "resultsLimit");
        NSArray *keys = MCIObj(config, "desiredKeys");
        while (YES) {
            NSError *error = nil;
            MCIRecordChanges *changes = [store changesInZoneID:zoneID since:token limit:limit desiredKeys:keys error:&error];
            if (!changes) {
                zoneErrors[zoneID] = error;
                if (zoneDone) zoneDone(zoneID, nil, nil, NO, error);
                break;
            }
            for (CKRecord *record in changes.changed) {
                if (changed) changed(record.recordID, record, nil);
                if (changedOld) changedOld(record);
            }
            for (NSDictionary *deletion in changes.deleted) {
                if (deletedBlock) deletedBlock(deletion[@"id"], deletion[@"type"]);
            }
            if (tokenUpdated) tokenUpdated(zoneID, changes.token, nil);
            token = changes.token;
            if (changes.moreComing && fetchAll) continue;
            if (zoneDone) zoneDone(zoneID, changes.token, nil, changes.moreComing, nil);
            break;
        }
    }
    void (^completion)(NSError *) = MCIObj(op, "fetchRecordZoneChangesCompletionBlock");
    if (completion) completion(zoneErrors.count ? MCIPartialFailureError(zoneErrors) : nil);
}

static void MCIRunFetchDatabaseChanges(CKFetchDatabaseChangesOperation *op, MCIDatabase *database) {
    MCIDatabaseStore *store = database.databaseStore;
    BOOL fetchAll = MCIBoolProp(op, "fetchAllChanges", YES);
    void (^zoneChanged)(CKRecordZoneID *) = MCIObj(op, "recordZoneWithIDChangedBlock");
    void (^zoneDeleted)(CKRecordZoneID *) = MCIObj(op, "recordZoneWithIDWasDeletedBlock");
    void (^tokenUpdated)(CKServerChangeToken *) = MCIObj(op, "changeTokenUpdatedBlock");
    void (^completion)(CKServerChangeToken *, BOOL, NSError *) = MCIObj(op, "fetchDatabaseChangesCompletionBlock");

    CKServerChangeToken *token = op.previousServerChangeToken;
    while (YES) {
        NSError *error = nil;
        MCIDatabaseChanges *changes = [store databaseChangesSince:token limit:op.resultsLimit error:&error];
        if (!changes) {
            if (completion) completion(nil, NO, error);
            return;
        }
        for (CKRecordZoneID *zoneID in changes.changedZones) if (zoneChanged) zoneChanged(zoneID);
        for (CKRecordZoneID *zoneID in changes.deletedZones) if (zoneDeleted) zoneDeleted(zoneID);
        if (tokenUpdated) tokenUpdated(changes.token);
        token = changes.token;
        if (changes.moreComing && fetchAll) continue;
        if (completion) completion(changes.token, changes.moreComing, nil);
        return;
    }
}

/// Deprecated CKFetchRecordChangesOperation: same data as a zone change feed, older callbacks.
static void MCIRunFetchRecordChanges(CKOperation *op, MCIDatabase *database) {
    CKRecordZoneID *zoneID = MCIObj(op, "recordZoneID");
    CKServerChangeToken *previous = MCIObj(op, "previousServerChangeToken");
    void (^changed)(CKRecord *) = MCIObj(op, "recordChangedBlock");
    void (^deleted)(CKRecordID *) = MCIObj(op, "recordWithIDWasDeletedBlock");
    void (^completion)(CKServerChangeToken *, NSData *, NSError *) = MCIObj(op, "fetchRecordChangesCompletionBlock");
    NSError *error = nil;
    MCIRecordChanges *changes = [database.databaseStore changesInZoneID:zoneID since:previous limit:0 desiredKeys:MCIObj(op, "desiredKeys") error:&error];
    if (!changes) {
        if (completion) completion(nil, nil, error);
        return;
    }
    for (CKRecord *record in changes.changed) if (changed) changed(record);
    for (NSDictionary *deletion in changes.deleted) if (deleted) deleted(deletion[@"id"]);
    if (completion) completion(changes.token, nil, nil);
}

#pragma mark - Subscriptions

static void MCIRunModifySubscriptions(CKModifySubscriptionsOperation *op, MCIDatabase *database) {
    MCIDatabaseStore *store = database.databaseStore;
    NSMutableArray *saved = [NSMutableArray array], *deleted = [NSMutableArray array];
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    void (^perSave)(NSString *, CKSubscription *, NSError *) = MCIObj(op, "perSubscriptionSaveBlock");
    void (^perDelete)(NSString *, NSError *) = MCIObj(op, "perSubscriptionDeleteBlock");

    for (CKSubscription *subscription in MCIArrayOrEmpty(op.subscriptionsToSave)) {
        CKSubscription *stored = [store saveSubscription:subscription];
        [saved addObject:stored];
        if (perSave) perSave(stored.subscriptionID, stored, nil);
    }
    for (NSString *subscriptionID in MCIArrayOrEmpty(op.subscriptionIDsToDelete)) {
        BOOL removed = [store deleteSubscriptionID:subscriptionID];
        NSError *error = removed ? nil : MCICKError(CKErrorUnknownItem, @"Subscription not found", nil);
        if (removed) [deleted addObject:subscriptionID]; else itemErrors[subscriptionID] = error;
        if (perDelete) perDelete(subscriptionID, error);
    }
    void (^completion)(NSArray *, NSArray *, NSError *) = MCIObj(op, "modifySubscriptionsCompletionBlock");
    if (completion) {
        NSError *opError = itemErrors.count ? MCIPartialFailureError(itemErrors) : nil;
        BOOL totalFailure = opError && !saved.count && !deleted.count;
        completion(totalFailure ? nil : saved, totalFailure ? nil : deleted, opError);
    }
}

static void MCIRunFetchSubscriptions(CKFetchSubscriptionsOperation *op, MCIDatabase *database) {
    MCIDatabaseStore *store = database.databaseStore;
    NSMutableDictionary<NSString *, CKSubscription *> *fetched = [NSMutableDictionary dictionary];
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    void (^perSubscription)(NSString *, CKSubscription *, NSError *) = MCIObj(op, "perSubscriptionCompletionBlock");

    if (!op.subscriptionIDs) {
        for (CKSubscription *subscription in [store allSubscriptions]) {
            fetched[subscription.subscriptionID] = subscription;
            if (perSubscription) perSubscription(subscription.subscriptionID, subscription, nil);
        }
    } else {
        for (NSString *subscriptionID in op.subscriptionIDs) {
            CKSubscription *subscription = [store subscriptionForID:subscriptionID];
            NSError *error = subscription ? nil : MCICKError(CKErrorUnknownItem, @"Subscription not found", nil);
            if (subscription) fetched[subscriptionID] = subscription; else itemErrors[subscriptionID] = error;
            if (perSubscription) perSubscription(subscriptionID, subscription, error);
        }
    }
    void (^completion)(NSDictionary *, NSError *) = MCIObj(op, "fetchSubscriptionCompletionBlock");
    if (completion) completion(itemErrors.count && !fetched.count ? nil : fetched, itemErrors.count ? MCIPartialFailureError(itemErrors) : nil);
}

#pragma mark - Sharing and identities

static MCISharedDatabaseStore *MCISharedStoreOfContainer(MCIContainer *container) {
    return (MCISharedDatabaseStore *)[container.store databaseForScope:CKDatabaseScopeShared];
}

/// What a participant lookup returns: the identity the lookup names (the signed-in user, or someone without an
/// iCloud account, which is how the server answers for addresses it does not know), ready to be invited.
CKShareParticipant *MCIParticipantForLookup(CKUserIdentityLookupInfo *info) {
    return MCINewParticipant(MCIUserIdentityForLookupInfo(info), MCIParticipantRolePrivateUser, MCIParticipantPermissionReadWrite, MCIParticipantStatusUnknown);
}

static void MCIRunFetchShareParticipants(CKOperation *op) {
    void (^perParticipant)(CKUserIdentityLookupInfo *, CKShareParticipant *, NSError *) = MCIObj(op, "perShareParticipantCompletionBlock");
    void (^fetched)(CKShareParticipant *) = MCIObj(op, "shareParticipantFetchedBlock");
    for (CKUserIdentityLookupInfo *info in MCIArrayOrEmpty(MCIObj(op, "userIdentityLookupInfos"))) {
        CKShareParticipant *participant = MCIParticipantForLookup(info);
        if (perParticipant) perParticipant(info, participant, nil);
        if (fetched) fetched(participant);
    }
    void (^completion)(NSError *) = MCIObj(op, "fetchShareParticipantsCompletionBlock");
    if (completion) completion(nil);
}

static void MCIRunFetchShareMetadata(CKOperation *op, MCIContainer *container) {
    void (^perMetadata)(NSURL *, CKShareMetadata *, NSError *) = MCIObj(op, "perShareMetadataBlock");
    void (^fetched)(CKShareMetadata *) = MCIObj(op, "shareMetadataFetchedBlock");
    BOOL fetchRoot = MCIBoolProp(op, "shouldFetchRootRecord", NO);
    NSArray *keys = MCIObj(op, "rootRecordDesiredKeys");
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    for (NSURL *url in MCIArrayOrEmpty(MCIObj(op, "shareURLs"))) {
        NSError *error = nil;
        CKShareMetadata *metadata = [MCISharedStoreOfContainer(container) metadataForShareURL:url containerIdentifier:container.containerIdentifier
                                                                               fetchRootRecord:fetchRoot desiredKeys:keys error:&error];
        if (metadata) {
            if (perMetadata) perMetadata(url, metadata, nil);
            if (fetched) fetched(metadata);
        } else {
            itemErrors[url] = error;
            if (perMetadata) perMetadata(url, nil, error);
        }
    }
    void (^completion)(NSError *) = MCIObj(op, "fetchShareMetadataCompletionBlock");
    if (completion) completion(itemErrors.count ? MCIPartialFailureError(itemErrors) : nil);
}

static void MCIRunAcceptShares(CKOperation *op, MCIContainer *container) {
    void (^perShare)(CKShareMetadata *, CKShare *, NSError *) = MCIObj(op, "perShareCompletionBlock");
    void (^accepted)(CKShare *) = MCIObj(op, "shareAcceptedBlock");
    NSMutableDictionary *itemErrors = [NSMutableDictionary dictionary];
    for (CKShareMetadata *metadata in MCIArrayOrEmpty(MCIObj(op, "shareMetadatas"))) {
        NSError *error = nil;
        CKShare *share = [MCISharedStoreOfContainer(container) acceptShareForMetadata:metadata error:&error];
        if (share) {
            if (perShare) perShare(metadata, share, nil);
            if (accepted) accepted(share);
        } else {
            itemErrors[metadata] = error;
            if (perShare) perShare(metadata, nil, error);
        }
    }
    void (^completion)(NSError *) = MCIObj(op, "acceptSharesCompletionBlock");
    if (completion) completion(itemErrors.count ? MCIPartialFailureError(itemErrors) : nil);
}

/// Only the signed-in user can be discovered: nobody else has an iCloud account here.
static void MCIRunDiscoverUserIdentities(CKOperation *op) {
    void (^discovered)(CKUserIdentity *, CKUserIdentityLookupInfo *) = MCIObj(op, "userIdentityDiscoveredBlock");
    for (CKUserIdentityLookupInfo *info in MCIArrayOrEmpty(MCIObj(op, "userIdentityLookupInfos"))) {
        if ([info.userRecordID.recordName isEqualToString:MCILocalUserName] && discovered) discovered(MCILocalUserIdentity(), info);
    }
    void (^completion)(NSError *) = MCIObj(op, "discoverUserIdentitiesCompletionBlock");
    if (completion) completion(nil);
}

#pragma mark - Notifications (what CKFetchNotificationChangesOperation sees; see MCINotifications.m)

static void MCIRunFetchNotificationChanges(CKOperation *op, MCIContainer *container) {
    CKServerChangeToken *previous = MCIObj(op, "previousServerChangeToken");
    int64_t since = previous ? MCITokenSerial(previous) : 0;
    void (^completion)(CKServerChangeToken *, NSError *) = MCIObj(op, "fetchNotificationChangesCompletionBlock");
    if (since < 0) {
        if (completion) completion(nil, MCICKError(CKErrorChangeTokenExpired, @"The change token is not valid for notifications", nil));
        return;
    }
    void (^changed)(CKNotification *) = MCIObj(op, "notificationChangedBlock");
    for (NSDictionary *entry in MCINotificationsSince(container.store, since, since > 0)) {
        CKNotification *notification = [CKNotification notificationFromRemoteNotificationDictionary:entry[@"userInfo"]];
        if (notification && changed) changed(notification);
    }
    if (completion) completion(MCIMakeToken(MCILatestNotificationSerial(container.store)), nil);
}

static void MCIRunMarkNotificationsRead(CKOperation *op, MCIContainer *container) {
    NSArray *ids = MCIArrayOrEmpty(MCIObj(op, "notificationIDs"));
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    for (id notificationID in ids) {
        id uuid = MCIObj(notificationID, "notificationUUID");
        [uuids addObject:[uuid isKindOfClass:[NSUUID class]] ? [(NSUUID *)uuid UUIDString] : [uuid description] ?: @""];
    }
    MCIMarkNotificationsRead(container.store, uuids);
    void (^completion)(NSArray *, NSError *) = MCIObj(op, "markNotificationsReadCompletionBlock");
    if (completion) completion(ids, nil);
}

static void MCIRunModifyBadge(CKOperation *op, MCIContainer *container) {
    MCISetBadgeValue(container.store, MCIUInt(op, "badgeValue"));
    void (^completion)(NSError *) = MCIObj(op, "modifyBadgeCompletionBlock");
    if (completion) completion(nil);
}

/// Identity discovery across contacts finds nobody: no other iCloud users exist here.
static BOOL MCIRunInertOperation(CKOperation *op) {
    if (MCIIs(op, "CKDiscoverAllUserIdentitiesOperation")) {
        void (^block)(NSError *) = MCIObj(op, "discoverAllUserIdentitiesCompletionBlock");
        if (block) block(nil);
        return YES;
    }
    return NO;
}

#pragma mark - Diagnostics

struct MCIBlockLayout {
    void *isa;
    int flags;
    int reserved;
    void (*invoke)(void);
    struct { unsigned long reserved, size; void (*copy)(void), (*dispose)(void); const char *signature; } *descriptor;
};

static const char *MCIBlockSignature(id block) {
    struct MCIBlockLayout *layout = (__bridge void *)block;
    if (!(layout->flags & (1 << 30))) return "(no signature)";
    return (layout->flags & (1 << 25)) ? layout->descriptor->signature : ((const char **)layout->descriptor)[2];
}

/// With MASTERICLOUD_VERBOSE: lists every block-typed ivar that is set on the operation (public blocks and the
/// private *_wrapper ones the framework's own Swift code installs).
static void MCIDumpBlocks(CKOperation *op) {
    if (!MCIIsVerbose()) return;
    for (Class cls = [op class]; cls && cls != [NSOperation class]; cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned i = 0; i < count; i++) {
            if (strcmp(ivar_getTypeEncoding(ivars[i]), "@?") != 0) continue;
            id block = object_getIvar(op, ivars[i]);
            if (block) MCILogVerbose(@"   %@.%s = block %s", NSStringFromClass(cls), ivar_getName(ivars[i]), MCIBlockSignature(block));
        }
        free(ivars);
    }
}

#pragma mark - Dispatcher

static void MCIRunOperation(CKOperation *op) {
    MCILogVerbose(@"CloudKit: running %@", NSStringFromClass([op class]));
    MCIDumpBlocks(op);

    // Long-lived operations announce when the daemon has persisted them; running in-process, that is right away.
    void (^persisted)(void) = MCIObj(op, "longLivedOperationWasPersistedBlock");
    id configuration = MCIObj(op, "configuration");
    if (persisted && MCIBoolProp(configuration ?: op, "isLongLived", NO)) persisted();
    if (MCIRunInertOperation(op)) return;

    if (MCIIs(op, "CKFetchWebAuthTokenOperation")) {
        // CloudKit JS sign-in: any unguessable token will do for a local account.
        NSString *token = [[[NSUUID UUID].UUIDString stringByAppendingString:[NSUUID UUID].UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
        void (^block)(NSString *, NSError *) = MCIObj(op, "fetchWebAuthTokenCompletionBlock");
        if (block) block(token, nil);
        return;
    }
    if (MCIIs(op, "CKFetchNotificationChangesOperation")) { MCIRunFetchNotificationChanges(op, MCIContainerForOperation(op)); return; }
    if (MCIIs(op, "CKMarkNotificationsReadOperation")) { MCIRunMarkNotificationsRead(op, MCIContainerForOperation(op)); return; }
    if (MCIIs(op, "CKModifyBadgeOperation")) { MCIRunModifyBadge(op, MCIContainerForOperation(op)); return; }
    if (MCIIs(op, "CKFetchShareParticipantsOperation")) { MCIRunFetchShareParticipants(op); return; }
    if (MCIIs(op, "CKDiscoverUserIdentitiesOperation")) { MCIRunDiscoverUserIdentities(op); return; }
    if (MCIIs(op, "CKFetchShareMetadataOperation")) { MCIRunFetchShareMetadata(op, MCIContainerForOperation(op)); return; }
    if (MCIIs(op, "CKAcceptSharesOperation")) { MCIRunAcceptShares(op, MCIContainerForOperation(op)); return; }

    MCIDatabase *database = MCIDatabaseForOperation(op);
    if (MCIIs(op, "CKModifyRecordsOperation")) MCIRunModifyRecords((CKModifyRecordsOperation *)op, database);
    else if (MCIIs(op, "CKFetchRecordsOperation")) MCIRunFetchRecords((CKFetchRecordsOperation *)op, database);
    else if (MCIIs(op, "CKQueryOperation")) MCIRunQuery((CKQueryOperation *)op, database);
    else if (MCIIs(op, "CKModifyRecordZonesOperation")) MCIRunModifyZones((CKModifyRecordZonesOperation *)op, database);
    else if (MCIIs(op, "CKFetchRecordZonesOperation")) MCIRunFetchZones((CKFetchRecordZonesOperation *)op, database);
    else if (MCIIs(op, "CKFetchRecordZoneChangesOperation")) MCIRunFetchZoneChanges((CKFetchRecordZoneChangesOperation *)op, database);
    else if (MCIIs(op, "CKFetchDatabaseChangesOperation")) MCIRunFetchDatabaseChanges((CKFetchDatabaseChangesOperation *)op, database);
    else if (MCIIs(op, "CKFetchRecordChangesOperation")) MCIRunFetchRecordChanges(op, database);
    else if (MCIIs(op, "CKModifySubscriptionsOperation")) MCIRunModifySubscriptions((CKModifySubscriptionsOperation *)op, database);
    else if (MCIIs(op, "CKFetchSubscriptionsOperation")) MCIRunFetchSubscriptions((CKFetchSubscriptionsOperation *)op, database);
    else MCIFailOperation(op, MCICKError(CKErrorInternalError,
                                         [NSString stringWithFormat:@"MasteriCloud does not implement %@", NSStringFromClass([op class])], nil));
}

#pragma mark - CKOperation patching

static void (*MCINSOperationStart)(id, SEL);

static void MCIOperationStart(CKOperation *self, SEL _cmd) {
    // NSOperation's start skips main for cancelled operations; the framework still reports the cancellation.
    if (self.isCancelled && !self.isFinished) {
        MCIFailOperation(self, MCICKError(CKErrorOperationCancelled, @"Operation cancelled", nil));
    }
    MCINSOperationStart(self, _cmd);
}

static NSOperationQueue *MCIQueue(void);

/// Operations run one at a time so submission order is execution order (the usual "create zone, then save
/// record" pair has no dependency between them). Callbacks run inline though, and the real framework runs
/// them on separate queues, so apps may block in a callback until a *later* operation completes. If an
/// operation is still running after this long, the queue admits one more until it finishes, like a thread
/// pool compensating for a blocked worker.
static const int64_t kBlockedOperationGraceNanoseconds = 50 * NSEC_PER_MSEC;

static void MCIOperationMain(CKOperation *self, SEL _cmd) {
    NSObject *token = [NSObject new];
    __block BOOL finished = NO, compensating = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kBlockedOperationGraceNanoseconds), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @synchronized (token) {
            if (!finished) {
                compensating = YES;
                MCIQueue().maxConcurrentOperationCount += 1;
            }
        }
    });
    @autoreleasepool {
        MCIRunOperation(self);
    }
    @synchronized (token) {
        finished = YES;
        if (compensating) MCIQueue().maxConcurrentOperationCount -= 1;
    }
}

static NSOperationQueue *MCIQueue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [[NSOperationQueue alloc] init];
        queue.name = @"com.mastericloud.cloudkit";
        queue.maxConcurrentOperationCount = 1;   // submission order == execution order, like a single CloudKit connection
    });
    return queue;
}

NSOperationQueue *MCISharedOperationQueue(void) { return MCIQueue(); }

void MCIEnqueueOperation(NSOperation *operation) {
    MCILogVerbose(@"CloudKit: enqueue %@ (%lu dependencies)", NSStringFromClass([operation class]), (unsigned long)operation.dependencies.count);
    [MCIQueue() addOperation:operation];
}

void MCIInstallOperationEngine(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class ckOperation = objc_getClass("CKOperation");
        if (!ckOperation) return;

        // Give CKOperation plain NSOperation semantics again (its overrides drive the XPC daemon).
        // (setCompletionBlock: is wrapped to fire from the daemon-driven finish path, so it must go too.)
        const char *inherited[] = { "isConcurrent", "isAsynchronous", "isExecuting", "isFinished", "cancel",
                                    "setCompletionBlock:", "qualityOfService", "setQualityOfService:" };
        for (size_t i = 0; i < sizeof(inherited) / sizeof(inherited[0]); i++) {
            SEL sel = sel_registerName(inherited[i]);
            Method base = class_getInstanceMethod([NSOperation class], sel);
            if (base) class_replaceMethod(ckOperation, sel, method_getImplementation(base), method_getTypeEncoding(base));
        }
        Method baseStart = class_getInstanceMethod([NSOperation class], @selector(start));
        MCINSOperationStart = (void (*)(id, SEL))method_getImplementation(baseStart);
        class_replaceMethod(ckOperation, @selector(start), (IMP)MCIOperationStart, method_getTypeEncoding(baseStart));
        class_replaceMethod(ckOperation, @selector(main), (IMP)MCIOperationMain, "v@:");
        MCILogVerbose(@"CloudKit: CKOperation engine installed");
    });
}
