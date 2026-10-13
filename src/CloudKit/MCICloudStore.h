//
//  MCICloudStore.h
//  MasteriCloud
//
//  The local stand-in for the CloudKit "server". One MCICloudStore exists per container
//  identifier; it owns three databases (public / private / shared) persisted below
//  <Documents>/MasteriCloud/CloudKit/<container>/<scope>/ :
//
//      database.plist                      change counter, deleted-zone tombstones
//      subscriptions.plist                 archived CKSubscriptions
//      Zones/<zone>@<owner>/zone.plist     zone metadata, record serials, record tombstones
//      Zones/<zone>@<owner>/Records/*.ckrecord   one keyed archive per record
//      Zones/<zone>@<owner>/Assets/...     CKAsset payloads
//
//  Change tokens are plain monotonically increasing serials, so CKFetchRecordZoneChanges /
//  CKFetchDatabaseChanges behave like the real thing (deltas, deletions, moreComing).
//

#import <CloudKit/CloudKit.h>
#import "MCICommon.h"

NS_ASSUME_NONNULL_BEGIN

/// A CKError-domain NSError (so `error as? CKError` works in Swift).
FOUNDATION_EXPORT NSError *MCICKError(CKErrorCode code, NSString *message, NSDictionary * _Nullable extraUserInfo);
/// CKErrorPartialFailure wrapping per-item errors (keyed by CKRecordID / CKRecordZoneID / subscription ID).
FOUNDATION_EXPORT NSError *MCIPartialFailureError(NSDictionary *errorsByItemID);
/// The user record every emulated account reports.
FOUNDATION_EXPORT CKRecordID *MCILocalUserRecordID(void);
/// Re-applies the "freshly fetched from the server" state: no pending changedKeys.
FOUNDATION_EXPORT void MCIMarkRecordClean(CKRecord *record);
/// Removes every field not in `keys` (nil keys = keep all) and marks the record clean.
FOUNDATION_EXPORT void MCIFilterRecordToKeys(CKRecord *record, NSArray<NSString *> * _Nullable keys);

@interface MCIModifyResult : NSObject
/// Records exactly as the "server" now has them, in request order.
@property (nonatomic, readonly) NSMutableArray<CKRecord *> *saved;
@property (nonatomic, readonly) NSMutableDictionary<CKRecordID *, NSError *> *saveErrors;
@property (nonatomic, readonly) NSMutableArray<CKRecordID *> *deleted;
@property (nonatomic, readonly) NSMutableDictionary<CKRecordID *, NSError *> *deleteErrors;
@end

@interface MCIRecordChanges : NSObject
@property (nonatomic, readonly) NSMutableArray<CKRecord *> *changed;
/// @{ @"id": CKRecordID, @"type": CKRecordType }
@property (nonatomic, readonly) NSMutableArray<NSDictionary *> *deleted;
@property (nonatomic, strong) CKServerChangeToken *token;
@property (nonatomic) BOOL moreComing;
@end

@interface MCIDatabaseChanges : NSObject
@property (nonatomic, readonly) NSMutableArray<CKRecordZoneID *> *changedZones;
@property (nonatomic, readonly) NSMutableArray<CKRecordZoneID *> *deletedZones;
@property (nonatomic, strong) CKServerChangeToken *token;
@property (nonatomic) BOOL moreComing;
@end

@interface MCIDatabaseStore : NSObject
@property (nonatomic, readonly) CKDatabaseScope scope;

#pragma mark Zones
- (NSArray<CKRecordZone *> *)allZones;
- (nullable CKRecordZone *)zoneForID:(CKRecordZoneID *)zoneID;
- (nullable CKRecordZone *)saveZone:(CKRecordZone *)zone error:(NSError **)error;
- (BOOL)deleteZoneID:(CKRecordZoneID *)zoneID error:(NSError **)error;

#pragma mark Records
- (nullable CKRecord *)fetchRecordID:(CKRecordID *)recordID desiredKeys:(nullable NSArray<NSString *> *)keys error:(NSError **)error;
- (MCIModifyResult *)saveRecords:(NSArray<CKRecord *> *)toSave
                       deleteIDs:(NSArray<CKRecordID *> *)toDelete
                          policy:(CKRecordSavePolicy)policy
                          atomic:(BOOL)atomic;
/// Every match, filtered and sorted. `zoneID == nil` searches all zones.
- (nullable NSArray<CKRecord *> *)recordsMatchingQuery:(CKQuery *)query inZoneID:(nullable CKRecordZoneID *)zoneID error:(NSError **)error;

#pragma mark Change tracking
- (nullable MCIRecordChanges *)changesInZoneID:(CKRecordZoneID *)zoneID
                                         since:(nullable CKServerChangeToken *)token
                                         limit:(NSUInteger)limit
                                   desiredKeys:(nullable NSArray<NSString *> *)keys
                                         error:(NSError **)error;
- (nullable MCIDatabaseChanges *)databaseChangesSince:(nullable CKServerChangeToken *)token limit:(NSUInteger)limit error:(NSError **)error;

#pragma mark Subscriptions
- (NSArray<CKSubscription *> *)allSubscriptions;
- (nullable CKSubscription *)subscriptionForID:(NSString *)subscriptionID;
- (CKSubscription *)saveSubscription:(CKSubscription *)subscription;
- (BOOL)deleteSubscriptionID:(NSString *)subscriptionID;
@end

@interface MCICloudStore : NSObject
/// nil / empty identifier resolves to MCIDefaultContainerIdentifier().
+ (instancetype)storeForContainerIdentifier:(nullable NSString *)identifier;
@property (nonatomic, readonly) NSString *containerIdentifier;
- (MCIDatabaseStore *)databaseForScope:(CKDatabaseScope)scope;
/// Test support: drops the cached stores (see MCICloudKitResetForTesting).
+ (void)resetForTesting;
@end

NS_ASSUME_NONNULL_END
