//
//  MCICloudKitInternal.h
//  MasteriCloud
//
//  Internal glue between the container/database classes and the operation engine.
//

#import <CloudKit/CloudKit.h>
#import "MCICloudStore.h"

NS_ASSUME_NONNULL_BEGIN

/// Runtime stand-in for CKContainer. Created with MCIAllocRaw: the real initialisers insist on entitlements.
@interface MCIContainer : CKContainer
@property (nonatomic, readonly) MCICloudStore *store;
- (void)mci_setupWithIdentifier:(NSString *)identifier;
@end

/// Runtime stand-in for CKDatabase.
@interface MCIDatabase : CKDatabase
@property (nonatomic, readonly) MCIDatabaseStore *databaseStore;
- (void)mci_setupWithContainer:(MCIContainer *)container scope:(CKDatabaseScope)scope;
@end

/// Restores NSOperation semantics on CKOperation and routes -main to the local store (idempotent).
FOUNDATION_EXPORT void MCIInstallOperationEngine(void);
/// The MCIContainer / MCIDatabase a runtime implementation object answers for.
FOUNDATION_EXPORT id _Nullable MCIOwnerOfImplementation(id implementation);
/// The private -implementation accessor both stand-ins expose.
@protocol MCIHasImplementation
@property (nonatomic, readonly) id implementation;
@end

/// With MASTERICLOUD_TRACE=1: logs every call that falls through to the real CloudKit implementation of `cls`'s superclass.
FOUNDATION_EXPORT void MCIInstallTrace(Class cls);
/// Hands an operation to the serial queue that drives the engine.
FOUNDATION_EXPORT void MCIEnqueueOperation(NSOperation *operation);
/// The serial queue all emulated operations run on (CKDatabase.operationQueue).
FOUNDATION_EXPORT NSOperationQueue *MCISharedOperationQueue(void);
/// Per-owner instances of runtime subclasses of the private CKDatabaseImplementation / CKContainerImplementation
/// (see MCIImplementation.m). The owner is the MCIDatabase / MCIContainer the implementation answers for.
FOUNDATION_EXPORT id MCICreateDatabaseImplementation(id database);
FOUNDATION_EXPORT id MCICreateContainerImplementation(id container);
FOUNDATION_EXPORT id MCISharedConvenienceConfiguration(void);
/// The private CKContainerID for a container identifier.
FOUNDATION_EXPORT id _Nullable MCIContainerIDForIdentifier(NSString *identifier);
/// Answers with the CKAccountInfo of the emulated signed-in account (what CKSyncEngine asks for).
FOUNDATION_EXPORT void MCIAccountInfoWithCompletionHandler(void (^handler)(id _Nullable info, NSError * _Nullable error));
/// Container-level sharing and identity calls, each one operation (shared by MCIContainer and the container implementation).
FOUNDATION_EXPORT void MCIContainerFetchParticipant(CKContainer *container, CKUserIdentityLookupInfo *info, void (^handler)(CKShareParticipant * _Nullable, NSError * _Nullable));
FOUNDATION_EXPORT void MCIContainerFetchShareMetadata(CKContainer *container, NSURL *url, void (^handler)(CKShareMetadata * _Nullable, NSError * _Nullable));
FOUNDATION_EXPORT void MCIContainerAcceptShareMetadata(CKContainer *container, CKShareMetadata *metadata, void (^handler)(CKShare * _Nullable, NSError * _Nullable));
FOUNDATION_EXPORT void MCIContainerDiscoverIdentity(CKContainer *container, CKUserIdentityLookupInfo *info, void (^handler)(CKUserIdentity * _Nullable, NSError * _Nullable));
FOUNDATION_EXPORT void MCIContainerDiscoverAllIdentities(CKContainer *container, void (^handler)(NSArray<CKUserIdentity *> * _Nullable, NSError * _Nullable));
/// What a participant lookup returns (see MCIOperations.m).
FOUNDATION_EXPORT CKShareParticipant *MCIParticipantForLookup(CKUserIdentityLookupInfo *info);
/// Records which container a container-level (non database) operation was added to.
FOUNDATION_EXPORT void MCISetOperationContainer(CKOperation *operation, MCIContainer *container);

NS_ASSUME_NONNULL_END
