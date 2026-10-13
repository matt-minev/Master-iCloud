//
//  MCICloudStoreInternal.h
//  MasteriCloud
//
//  The store's model and the helpers its files share (MCICloudStore.m, MCIStoreSharing.m,
//  MCISharedDatabaseStore.m). Instance variables are @package so the category and subclass can use them.
//

#import "MCICloudStore.h"

NS_ASSUME_NONNULL_BEGIN

@interface MCIEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *type;
@property (nonatomic, strong) NSData *blob;
@property (nonatomic) int64_t serial;
@end

@interface MCIZone : NSObject
@property (nonatomic, strong) CKRecordZoneID *zoneID;
@property (nonatomic) NSUInteger capabilities;
@property (nonatomic) int64_t counter;
@property (nonatomic) int64_t databaseSerial;
@property (nonatomic, strong) NSMutableDictionary<NSString *, MCIEntry *> *entries;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *tombstones;   // name, type, serial
@property (nonatomic, strong) NSURL *directory;
@end

FOUNDATION_EXPORT void MCISetIvar(id object, const char *name, id _Nullable value);
FOUNDATION_EXPORT BOOL MCIIsDefaultZone(CKRecordZoneID *zoneID);
FOUNDATION_EXPORT NSData * _Nullable MCIWritePlist(id plist, NSURL *url);
FOUNDATION_EXPORT id _Nullable MCIReadPlist(NSURL *url);
FOUNDATION_EXPORT NSSet<Class> *MCIArchiveClasses(void);
FOUNDATION_EXPORT CKServerChangeToken * _Nullable MCIMakeToken(int64_t serial);
/// -1 when the token is not one of ours.
FOUNDATION_EXPORT int64_t MCITokenSerial(CKServerChangeToken * _Nullable token);

/// The shared database shows the owner's private zones under the owner's user name instead of "__defaultOwner__".
/// These translate zone and record IDs (and whole records) between the two views.
FOUNDATION_EXPORT CKRecordZoneID *MCIZoneIDToShared(CKRecordZoneID *zoneID);
FOUNDATION_EXPORT CKRecordZoneID *MCIZoneIDToPrivate(CKRecordZoneID *zoneID);
FOUNDATION_EXPORT CKRecordID *MCIRecordIDToShared(CKRecordID *recordID);
FOUNDATION_EXPORT CKRecordID *MCIRecordIDToPrivate(CKRecordID *recordID);
FOUNDATION_EXPORT CKRecord * _Nullable MCIRecordToShared(CKRecord *record);
FOUNDATION_EXPORT CKRecord *MCIRecordToPrivate(CKRecord *record);
FOUNDATION_EXPORT NSError *MCIErrorToShared(NSError *error);
FOUNDATION_EXPORT NSError *MCIErrorToPrivate(NSError *error);

/// Told when a share is about to stop existing (deleted, its root deleted, its zone deleted), while its records
/// are still in place, so participants that accepted it can be told what disappeared.
@protocol MCIShareObserver <NSObject>
- (void)shareWillBeRevoked:(NSString *)token;
@end

@interface MCIDatabaseStore () {
@package
    NSURL *_directory;
    NSMutableDictionary<CKRecordZoneID *, MCIZone *> *_zones;
    NSMutableArray<NSMutableDictionary *> *_deletedZones;   // zoneName, ownerName, serial
    NSMutableDictionary<NSString *, NSData *> *_subscriptions;
    int64_t _counter;
    NSMutableDictionary<NSString *, NSDictionary *> *_shareIndex;   // private database: share URL token -> {zone, owner, share, root}
    __weak id<MCIShareObserver> _shareObserver;                       // private database: the shared database view
}
- (instancetype)initWithScope:(CKDatabaseScope)scope directory:(NSURL *)directory;
- (nullable MCIZone *)zoneObjectForID:(CKRecordZoneID *)zoneID create:(BOOL)create;
- (nullable CKRecord *)decodeEntry:(MCIEntry *)entry zone:(MCIZone *)zone;
- (NSData *)encodeRecord:(CKRecord *)record zone:(MCIZone *)zone;
- (void)persistZone:(MCIZone *)zone;
- (void)persistDatabase;
- (NSURL *)recordFileForName:(NSString *)name inZone:(MCIZone *)zone;
- (void)removeEntry:(MCIEntry *)entry fromZone:(MCIZone *)zone;
- (void)writeEntry:(MCIEntry *)entry blob:(NSData *)blob zone:(MCIZone *)zone;
- (void)saveHistoryBlob:(nullable NSData *)blob etag:(nullable NSString *)etag name:(NSString *)name zone:(MCIZone *)zone;
- (nullable CKRecord *)decodeBlob:(NSData *)blob name:(NSString *)name zone:(MCIZone *)zone withAssets:(BOOL)withAssets;
- (CKRecordZone *)publicZoneFromState:(MCIZone *)state;
- (NSMutableDictionary *)attributesForRecord:(CKRecord *)record;
@end

/// Everything that makes a CKShare behave like the server's: stored as an ordinary record, plus a URL, an owner
/// participant, the root record's `share` reference and a lookup index (MCIStoreSharing.m).
@interface MCIDatabaseStore (Sharing)
- (nullable NSDictionary *)shareInfoForToken:(NSString *)token;
- (nullable NSDictionary *)shareInfoForShareName:(NSString *)shareName zone:(CKRecordZoneID *)zoneID;
- (nullable NSDictionary *)shareInfoForRootName:(NSString *)rootName zone:(CKRecordZoneID *)zoneID;
- (nullable NSError *)validateShareSave:(CKShare *)share batch:(NSArray<CKRecord *> *)batch zone:(MCIZone *)zone;
- (nullable CKRecord *)applyShareSave:(CKShare *)incoming existing:(nullable MCIEntry *)existing zone:(MCIZone *)zone;
- (void)shareEntryDeleted:(MCIEntry *)entry zone:(MCIZone *)zone;
- (void)rootRecordDeleted:(NSString *)rootName zone:(MCIZone *)zone;
- (void)restoreShareState:(CKShare *)share zone:(MCIZone *)zone;
- (nullable CKShare *)shareWithToken:(NSString *)token zone:(MCIZone * _Nullable * _Nullable)zone;
- (void)setAcceptanceOfParticipant:(NSString *)participantID inShareToken:(NSString *)token;
/// The participant joins as the public user of a share with public access; returns their ID.
- (nullable NSString *)addPublicParticipantToShareToken:(NSString *)token;
- (void)removeParticipant:(NSString *)participantID fromShareToken:(NSString *)token;
- (nullable NSString *)tokenForShareName:(NSString *)shareName zone:(CKRecordZoneID *)zoneID;
- (void)willRemoveEntry:(MCIEntry *)entry zone:(MCIZone *)zone;
/// Drops every share in a zone that is being deleted.
- (void)purgeSharesInZone:(MCIZone *)zone;
@end

/// The shared database: a view onto the shares the signed-in user accepted, backed by the private database
/// (the owner and the participant are the same local user, so accepting a share is a loopback).
@interface MCISharedDatabaseStore : MCIDatabaseStore <MCIShareObserver>
- (instancetype)initWithPrivateStore:(MCIDatabaseStore *)privateStore directory:(NSURL *)directory;
/// The metadata a CKFetchShareMetadataOperation returns for `url`.
- (nullable CKShareMetadata *)metadataForShareURL:(NSURL *)url containerIdentifier:(NSString *)containerIdentifier
                                   fetchRootRecord:(BOOL)fetchRootRecord desiredKeys:(nullable NSArray<NSString *> *)desiredKeys
                                             error:(NSError **)error;
/// Accepts the share behind `metadata` and returns it as the shared database shows it.
- (nullable CKShare *)acceptShareForMetadata:(CKShareMetadata *)metadata error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
