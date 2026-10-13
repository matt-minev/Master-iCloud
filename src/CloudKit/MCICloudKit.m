//
//  MCICloudKit.m
//  MasteriCloud
//
//  MCIContainer / MCIDatabase: runtime stand-ins for CKContainer and CKDatabase. Hooked factories hand
//  these out instead of the real objects (whose initialisers throw without an iCloud entitlement);
//  their whole public API is implemented here on top of the operation engine and the local store.
//

#import "MCICloudKit.h"
#import "MCICloudKitInternal.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wobjc-property-synthesis"

static dispatch_queue_t MCICallbackQueue(void) {
    return dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
}

/// A partial failure wrapping exactly one item becomes that item's error for the single-item convenience APIs.
static NSError *MCIItemError(NSError *operationError, id itemID) {
    if (operationError.code == CKErrorPartialFailure && [operationError.domain isEqualToString:CKErrorDomain]) {
        NSError *item = operationError.userInfo[CKPartialErrorsByItemIDKey][itemID];
        if (item) return item;
    }
    return operationError;
}

#pragma mark - MCIContainer

@implementation MCIContainer {
    NSString *_identifier;
    MCICloudStore *_store;
    MCIDatabase *_privateDatabase, *_publicDatabase, *_sharedDatabase;
    id _implementation;
    id _convenienceConfiguration;
}

- (void)mci_setupWithIdentifier:(NSString *)identifier {
    _identifier = [identifier copy];
    _store = [MCICloudStore storeForContainerIdentifier:identifier];
    _implementation = MCICreateContainerImplementation(self);
    _privateDatabase = MCIAllocRaw([MCIDatabase class]);
    _publicDatabase = MCIAllocRaw([MCIDatabase class]);
    _sharedDatabase = MCIAllocRaw([MCIDatabase class]);
    [_privateDatabase mci_setupWithContainer:self scope:CKDatabaseScopePrivate];
    [_publicDatabase mci_setupWithContainer:self scope:CKDatabaseScopePublic];
    [_sharedDatabase mci_setupWithContainer:self scope:CKDatabaseScopeShared];
}

/// Swift's configuredWith(...) makes a configured copy of a container through this initialiser. The copy answers
/// for the same container, so it shares the original's store and databases and only carries the configuration.
- (instancetype)initWithImplementation:(id)implementation convenienceConfiguration:(id)configuration {
    MCIContainer *original = MCIOwnerOfImplementation(implementation);
    if (![original isKindOfClass:[MCIContainer class]]) original = (MCIContainer *)MCIContainerForIdentifier(nil);
    _identifier = original->_identifier;
    _store = original->_store;
    _privateDatabase = original->_privateDatabase;
    _publicDatabase = original->_publicDatabase;
    _sharedDatabase = original->_sharedDatabase;
    _implementation = original->_implementation;
    _convenienceConfiguration = configuration;
    return self;
}

- (MCICloudStore *)store { return _store; }
- (NSString *)containerIdentifier { return _identifier; }
- (NSString *)description { return [NSString stringWithFormat:@"<MCIContainer: %p; containerIdentifier=%@>", self, _identifier]; }

- (CKDatabase *)privateCloudDatabase { return _privateDatabase; }
- (CKDatabase *)publicCloudDatabase { return _publicDatabase; }
- (CKDatabase *)sharedCloudDatabase { return _sharedDatabase; }

- (CKDatabase *)databaseWithDatabaseScope:(CKDatabaseScope)scope {
    switch (scope) {
        case CKDatabaseScopePublic: return _publicDatabase;
        case CKDatabaseScopeShared: return _sharedDatabase;
        default: return _privateDatabase;
    }
}

// Private accessors the framework's own Swift code (async/await API) reads off a container.
- (id)implementation { return _implementation; }
- (id)containerID { return MCIContainerIDForIdentifier(_identifier); }
- (id)convenienceConfiguration { return _convenienceConfiguration ?: MCISharedConvenienceConfiguration(); }
- (void)registerSystemSharingUIObserver:(id)observer {}   // sharing UI does not exist here
- (void)pushEnvironmentWithCompletionHandler:(void (^)(NSString *, NSError *))handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(@"development", nil); });
}
- (void)accountInfoWithCompletionHandler:(void (^)(id, NSError *))handler { MCIAccountInfoWithCompletionHandler(handler); }
- (id)forwardingTargetForSelector:(SEL)selector {
    if ([[self class] instancesRespondToSelector:selector]) return nil;   // a method we have, not a missing one
    MCILogVerbose(@"CloudKit: MCIContainer forwards %@ to its implementation", NSStringFromSelector(selector));
    return _implementation;
}

- (void)addOperation:(CKOperation *)operation {
    MCISetOperationContainer(operation, self);
    if ([operation isKindOfClass:[CKDatabaseOperation class]] && ![(CKDatabaseOperation *)operation database]) {
        [(CKDatabaseOperation *)operation setDatabase:_privateDatabase];
    }
    MCIEnqueueOperation(operation);
}

#pragma mark Account

- (void)accountStatusWithCompletionHandler:(void (^)(CKAccountStatus, NSError *))handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(CKAccountStatusAvailable, nil); });
}

- (void)statusForApplicationPermission:(CKApplicationPermissions)permission completionHandler:(CKApplicationPermissionBlock)handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(CKApplicationPermissionStatusGranted, nil); });
}

- (void)requestApplicationPermission:(CKApplicationPermissions)permission completionHandler:(CKApplicationPermissionBlock)handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(CKApplicationPermissionStatusGranted, nil); });
}

- (void)fetchUserRecordIDWithCompletionHandler:(void (^)(CKRecordID *, NSError *))handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(MCILocalUserRecordID(), nil); });
}

#pragma mark Identities and sharing

- (void)discoverAllIdentitiesWithCompletionHandler:(void (^)(NSArray<CKUserIdentity *> *, NSError *))handler {
    MCIContainerDiscoverAllIdentities(self, handler);
}

- (void)discoverUserIdentityWithEmailAddress:(NSString *)email completionHandler:(void (^)(CKUserIdentity *, NSError *))handler {
    MCIContainerDiscoverIdentity(self, [[CKUserIdentityLookupInfo alloc] initWithEmailAddress:email], handler);
}

- (void)discoverUserIdentityWithPhoneNumber:(NSString *)phoneNumber completionHandler:(void (^)(CKUserIdentity *, NSError *))handler {
    MCIContainerDiscoverIdentity(self, [[CKUserIdentityLookupInfo alloc] initWithPhoneNumber:phoneNumber], handler);
}

- (void)discoverUserIdentityWithUserRecordID:(CKRecordID *)userRecordID completionHandler:(void (^)(CKUserIdentity *, NSError *))handler {
    MCIContainerDiscoverIdentity(self, [[CKUserIdentityLookupInfo alloc] initWithUserRecordID:userRecordID], handler);
}

- (void)fetchShareParticipantWithEmailAddress:(NSString *)emailAddress completionHandler:(void (^)(CKShareParticipant *, NSError *))handler {
    MCIContainerFetchParticipant(self, [[CKUserIdentityLookupInfo alloc] initWithEmailAddress:emailAddress], handler);
}

- (void)fetchShareParticipantWithPhoneNumber:(NSString *)phoneNumber completionHandler:(void (^)(CKShareParticipant *, NSError *))handler {
    MCIContainerFetchParticipant(self, [[CKUserIdentityLookupInfo alloc] initWithPhoneNumber:phoneNumber], handler);
}

- (void)fetchShareParticipantWithUserRecordID:(CKRecordID *)userRecordID completionHandler:(void (^)(CKShareParticipant *, NSError *))handler {
    MCIContainerFetchParticipant(self, [[CKUserIdentityLookupInfo alloc] initWithUserRecordID:userRecordID], handler);
}

- (void)fetchShareMetadataWithURL:(NSURL *)url completionHandler:(void (^)(CKShareMetadata *, NSError *))handler {
    MCIContainerFetchShareMetadata(self, url, handler);
}

- (void)acceptShareMetadata:(CKShareMetadata *)metadata completionHandler:(void (^)(CKShare *, NSError *))handler {
    MCIContainerAcceptShareMetadata(self, metadata, handler);
}

#pragma mark Long-lived operations (everything runs in-process, so none outlive the app)

- (void)fetchAllLongLivedOperationIDsWithCompletionHandler:(void (^)(NSArray<CKOperationID> *, NSError *))handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(@[], nil); });
}

- (void)fetchLongLivedOperationWithID:(CKOperationID)operationID completionHandler:(void (^)(CKOperation *, NSError *))handler {
    dispatch_async(MCICallbackQueue(), ^{ handler(nil, nil); });
}

@end

#pragma mark - MCIDatabase

@implementation MCIDatabase {
    MCIContainer *_container;
    CKDatabaseScope _scope;
    MCIDatabaseStore *_databaseStore;
    id _implementation;
}

- (void)mci_setupWithContainer:(MCIContainer *)container scope:(CKDatabaseScope)scope {
    _container = container;
    _scope = scope;
    _databaseStore = [container.store databaseForScope:scope];
    _implementation = MCICreateDatabaseImplementation(self);
}

/// The configured-copy initialiser (see MCIContainer): share the original database's store, scope and container.
- (instancetype)initInternalWithImplementation:(id)implementation container:(CKContainer *)container {
    MCIDatabase *original = MCIOwnerOfImplementation(implementation);
    if (![original isKindOfClass:[MCIDatabase class]]) original = (MCIDatabase *)[MCIContainerForIdentifier(nil) privateCloudDatabase];
    _container = [container isKindOfClass:[MCIContainer class]] ? (MCIContainer *)container : original->_container;
    _scope = original->_scope;
    _databaseStore = original->_databaseStore;
    _implementation = implementation;
    return self;
}

- (MCIDatabaseStore *)databaseStore { return _databaseStore; }
- (CKDatabaseScope)databaseScope { return _scope; }
- (CKContainer *)container { return _container; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<MCIDatabase: %p; scope=%ld; container=%@>", self, (long)_scope, _container.containerIdentifier];
}

// Private accessors the framework's own Swift code (async/await API) reads off a database.
- (id)implementation { return _implementation; }
- (NSOperationQueue *)operationQueue { return MCISharedOperationQueue(); }
- (CKDatabaseScope)scope { return _scope; }
- (id)forwardingTargetForSelector:(SEL)selector {
    if ([[self class] instancesRespondToSelector:selector]) return nil;   // a method we have, not a missing one
    MCILogVerbose(@"CloudKit: MCIDatabase forwards %@ to its implementation", NSStringFromSelector(selector));
    return _implementation;
}

- (void)addOperation:(CKDatabaseOperation *)operation {
    operation.database = self;
    MCISetOperationContainer(operation, _container);
    MCIEnqueueOperation(operation);
}

#pragma mark Convenience methods (each is one operation, like the framework)

- (void)fetchRecordWithID:(CKRecordID *)recordID completionHandler:(void (^)(CKRecord *, NSError *))handler {
    CKFetchRecordsOperation *op = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[recordID]];
    op.fetchRecordsCompletionBlock = ^(NSDictionary<CKRecordID *, CKRecord *> *records, NSError *error) {
        CKRecord *record = records[recordID];
        handler(record, record ? nil : MCIItemError(error, recordID));
    };
    [self addOperation:op];
}

- (void)saveRecord:(CKRecord *)record completionHandler:(void (^)(CKRecord *, NSError *))handler {
    CKModifyRecordsOperation *op = [[CKModifyRecordsOperation alloc] initWithRecordsToSave:@[record] recordIDsToDelete:nil];
    op.savePolicy = CKRecordSaveIfServerRecordUnchanged;
    op.modifyRecordsCompletionBlock = ^(NSArray<CKRecord *> *saved, NSArray<CKRecordID *> *deleted, NSError *error) {
        CKRecord *result = saved.firstObject;
        handler(result, result ? nil : MCIItemError(error, record.recordID));
    };
    [self addOperation:op];
}

- (void)deleteRecordWithID:(CKRecordID *)recordID completionHandler:(void (^)(CKRecordID *, NSError *))handler {
    CKModifyRecordsOperation *op = [[CKModifyRecordsOperation alloc] initWithRecordsToSave:nil recordIDsToDelete:@[recordID]];
    op.modifyRecordsCompletionBlock = ^(NSArray<CKRecord *> *saved, NSArray<CKRecordID *> *deleted, NSError *error) {
        CKRecordID *result = deleted.firstObject;
        handler(result, result ? nil : MCIItemError(error, recordID));
    };
    [self addOperation:op];
}

- (void)performQuery:(CKQuery *)query inZoneWithID:(CKRecordZoneID *)zoneID completionHandler:(void (^)(NSArray<CKRecord *> *, NSError *))handler {
    NSMutableArray<CKRecord *> *results = [NSMutableArray array];
    CKQueryOperation *op = [[CKQueryOperation alloc] initWithQuery:query];
    op.zoneID = zoneID;
    op.recordFetchedBlock = ^(CKRecord *record) { [results addObject:record]; };
    op.queryCompletionBlock = ^(CKQueryCursor *cursor, NSError *error) {
        handler(error ? nil : results, error);
    };
    [self addOperation:op];
}

- (void)fetchAllRecordZonesWithCompletionHandler:(void (^)(NSArray<CKRecordZone *> *, NSError *))handler {
    CKFetchRecordZonesOperation *op = [CKFetchRecordZonesOperation fetchAllRecordZonesOperation];
    op.fetchRecordZonesCompletionBlock = ^(NSDictionary<CKRecordZoneID *, CKRecordZone *> *zones, NSError *error) {
        handler(error ? nil : zones.allValues, error);
    };
    [self addOperation:op];
}

- (void)fetchRecordZoneWithID:(CKRecordZoneID *)zoneID completionHandler:(void (^)(CKRecordZone *, NSError *))handler {
    CKFetchRecordZonesOperation *op = [[CKFetchRecordZonesOperation alloc] initWithRecordZoneIDs:@[zoneID]];
    op.fetchRecordZonesCompletionBlock = ^(NSDictionary<CKRecordZoneID *, CKRecordZone *> *zones, NSError *error) {
        CKRecordZone *zone = zones[zoneID];
        handler(zone, zone ? nil : MCIItemError(error, zoneID));
    };
    [self addOperation:op];
}

- (void)saveRecordZone:(CKRecordZone *)zone completionHandler:(void (^)(CKRecordZone *, NSError *))handler {
    CKModifyRecordZonesOperation *op = [[CKModifyRecordZonesOperation alloc] initWithRecordZonesToSave:@[zone] recordZoneIDsToDelete:nil];
    op.modifyRecordZonesCompletionBlock = ^(NSArray<CKRecordZone *> *saved, NSArray<CKRecordZoneID *> *deleted, NSError *error) {
        CKRecordZone *result = saved.firstObject;
        handler(result, result ? nil : MCIItemError(error, zone.zoneID));
    };
    [self addOperation:op];
}

- (void)deleteRecordZoneWithID:(CKRecordZoneID *)zoneID completionHandler:(void (^)(CKRecordZoneID *, NSError *))handler {
    CKModifyRecordZonesOperation *op = [[CKModifyRecordZonesOperation alloc] initWithRecordZonesToSave:nil recordZoneIDsToDelete:@[zoneID]];
    op.modifyRecordZonesCompletionBlock = ^(NSArray<CKRecordZone *> *saved, NSArray<CKRecordZoneID *> *deleted, NSError *error) {
        CKRecordZoneID *result = deleted.firstObject;
        handler(result, result ? nil : MCIItemError(error, zoneID));
    };
    [self addOperation:op];
}

- (void)fetchSubscriptionWithID:(CKSubscriptionID)subscriptionID completionHandler:(void (^)(CKSubscription *, NSError *))handler {
    CKFetchSubscriptionsOperation *op = [[CKFetchSubscriptionsOperation alloc] initWithSubscriptionIDs:@[subscriptionID]];
    op.fetchSubscriptionCompletionBlock = ^(NSDictionary<CKSubscriptionID, CKSubscription *> *subscriptions, NSError *error) {
        CKSubscription *subscription = subscriptions[subscriptionID];
        handler(subscription, subscription ? nil : MCIItemError(error, subscriptionID));
    };
    [self addOperation:op];
}

- (void)fetchAllSubscriptionsWithCompletionHandler:(void (^)(NSArray<CKSubscription *> *, NSError *))handler {
    CKFetchSubscriptionsOperation *op = [CKFetchSubscriptionsOperation fetchAllSubscriptionsOperation];
    op.fetchSubscriptionCompletionBlock = ^(NSDictionary<CKSubscriptionID, CKSubscription *> *subscriptions, NSError *error) {
        handler(error ? nil : subscriptions.allValues, error);
    };
    [self addOperation:op];
}

- (void)saveSubscription:(CKSubscription *)subscription completionHandler:(void (^)(CKSubscription *, NSError *))handler {
    CKModifySubscriptionsOperation *op = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:@[subscription] subscriptionIDsToDelete:nil];
    op.modifySubscriptionsCompletionBlock = ^(NSArray<CKSubscription *> *saved, NSArray<CKSubscriptionID> *deleted, NSError *error) {
        CKSubscription *result = saved.firstObject;
        handler(result, result ? nil : MCIItemError(error, subscription.subscriptionID));
    };
    [self addOperation:op];
}

- (void)deleteSubscriptionWithID:(CKSubscriptionID)subscriptionID completionHandler:(void (^)(CKSubscriptionID, NSError *))handler {
    CKModifySubscriptionsOperation *op = [[CKModifySubscriptionsOperation alloc] initWithSubscriptionsToSave:nil subscriptionIDsToDelete:@[subscriptionID]];
    op.modifySubscriptionsCompletionBlock = ^(NSArray<CKSubscription *> *saved, NSArray<CKSubscriptionID> *deleted, NSError *error) {
        CKSubscriptionID result = deleted.firstObject;
        handler(result, result ? nil : MCIItemError(error, subscriptionID));
    };
    [self addOperation:op];
}

@end

#pragma mark - Container-level sharing helpers (shared by MCIContainer and the container implementation)

static MCIContainer *MCIContainerOrDefault(CKContainer *container) {
    return [container isKindOfClass:[MCIContainer class]] ? (MCIContainer *)container : (MCIContainer *)MCIContainerForIdentifier(nil);
}

void MCIContainerFetchParticipant(CKContainer *container, CKUserIdentityLookupInfo *info, void (^handler)(CKShareParticipant *, NSError *)) {
    CKFetchShareParticipantsOperation *op = [[CKFetchShareParticipantsOperation alloc] initWithUserIdentityLookupInfos:@[info]];
    __block CKShareParticipant *found = nil;
    op.shareParticipantFetchedBlock = ^(CKShareParticipant *participant) { found = participant; };
    op.fetchShareParticipantsCompletionBlock = ^(NSError *error) { handler(found, found ? nil : error); };
    [MCIContainerOrDefault(container) addOperation:op];
}

void MCIContainerFetchShareMetadata(CKContainer *container, NSURL *url, void (^handler)(CKShareMetadata *, NSError *)) {
    CKFetchShareMetadataOperation *op = [[CKFetchShareMetadataOperation alloc] initWithShareURLs:@[url]];
    __block CKShareMetadata *found = nil;
    op.perShareMetadataBlock = ^(NSURL *shareURL, CKShareMetadata *metadata, NSError *error) { found = metadata; };
    op.fetchShareMetadataCompletionBlock = ^(NSError *error) { handler(found, found ? nil : MCIItemError(error, url)); };
    [MCIContainerOrDefault(container) addOperation:op];
}

void MCIContainerAcceptShareMetadata(CKContainer *container, CKShareMetadata *metadata, void (^handler)(CKShare *, NSError *)) {
    CKAcceptSharesOperation *op = [[CKAcceptSharesOperation alloc] initWithShareMetadatas:@[metadata]];
    __block CKShare *found = nil;
    op.perShareCompletionBlock = ^(CKShareMetadata *shareMetadata, CKShare *share, NSError *error) { found = share; };
    op.acceptSharesCompletionBlock = ^(NSError *error) { handler(found, found ? nil : MCIItemError(error, metadata)); };
    [MCIContainerOrDefault(container) addOperation:op];
}

void MCIContainerDiscoverIdentity(CKContainer *container, CKUserIdentityLookupInfo *info, void (^handler)(CKUserIdentity *, NSError *)) {
    CKDiscoverUserIdentitiesOperation *op = [[CKDiscoverUserIdentitiesOperation alloc] initWithUserIdentityLookupInfos:@[info]];
    __block CKUserIdentity *found = nil;
    op.userIdentityDiscoveredBlock = ^(CKUserIdentity *identity, CKUserIdentityLookupInfo *lookup) { found = identity; };
    op.discoverUserIdentitiesCompletionBlock = ^(NSError *error) { handler(found, error); };
    [MCIContainerOrDefault(container) addOperation:op];
}

void MCIContainerDiscoverAllIdentities(CKContainer *container, void (^handler)(NSArray<CKUserIdentity *> *, NSError *)) {
    CKDiscoverAllUserIdentitiesOperation *op = [[CKDiscoverAllUserIdentitiesOperation alloc] init];
    NSMutableArray *found = [NSMutableArray array];
    op.userIdentityDiscoveredBlock = ^(CKUserIdentity *identity) { [found addObject:identity]; };
    op.discoverAllUserIdentitiesCompletionBlock = ^(NSError *error) { handler(found, error); };
    [MCIContainerOrDefault(container) addOperation:op];
}

#pragma mark - Entry points

static NSMutableDictionary<NSString *, MCIContainer *> *MCIContainers(void) {
    static NSMutableDictionary *containers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ containers = [NSMutableDictionary dictionary]; });
    return containers;
}

void MCICloudKitResetForTesting(void) {
    @synchronized (MCIContainers()) { [MCIContainers() removeAllObjects]; }
    [MCICloudStore resetForTesting];
}

CKContainer *MCIContainerForIdentifier(NSString *identifier) {
    static dispatch_once_t traceOnce;
    dispatch_once(&traceOnce, ^{
        MCIInstallTrace([MCIContainer class]);
        MCIInstallTrace([MCIDatabase class]);
    });
    NSMutableDictionary<NSString *, MCIContainer *> *containers = MCIContainers();
    NSString *resolved = identifier.length ? identifier : MCIDefaultContainerIdentifier();
    @synchronized (containers) {
        MCIContainer *container = containers[resolved];
        if (!container) {
            container = MCIAllocRaw([MCIContainer class]);
            [container mci_setupWithIdentifier:resolved];
            containers[resolved] = container;
            MCILog(@"CloudKit: container %@ is backed by %@", resolved, MCISubdirectoryURL(@"CloudKit", NO).path);
        }
        return container;
    }
}
