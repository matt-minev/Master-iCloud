//
//  MCIImplementation.m
//  MasteriCloud
//
//  CKDatabase / CKContainer are thin facades over the private CKDatabaseImplementation /
//  CKContainerImplementation. Objective-C callers use the public methods (overridden in MCICloudKit.m),
//  but the framework's own Swift code - the async/await API: modifyRecords(saving:), records(matching:),
//  recordZoneChanges, accountStatus, ... - calls the *implementation* with "wrappingDatabase:" /
//  "wrappingContainer:" selectors. We therefore hand out our own implementation objects: runtime
//  subclasses of the private classes whose methods forward to our database / container.
//
//  The methods are written as an ordinary Objective-C class and grafted onto the runtime subclass, so
//  nothing here links against a private symbol.
//

#import "MCICloudKitInternal.h"
#import <objc/message.h>

#pragma clang diagnostic ignored "-Wundeclared-selector"
#pragma clang diagnostic ignored "-Wincomplete-implementation"

static id MCIOwnerOf(id implementation);

static dispatch_queue_t MCIImplCallbackQueue(void) {
    return dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
}

static NSError *MCIImplSharingError(void) {
    return MCICKError(CKErrorPermissionFailure, @"Sharing is not available: MasteriCloud only emulates a single local iCloud user", nil);
}

/// The CKAccountInfo of a signed-in iCloud account in good standing. CKSyncEngine asks for it before it will
/// sync; the real answer comes from the iCloud daemon over XPC, which an unentitled app cannot reach.
/// An info only counts as current when its validation counter matches the class's, hence the lookup.
/// Enum values (found by printing the object's own description): status 1 = Available, partition 1 = Prod,
/// device-to-device encryption 3 = account|device, walrus 2 = Disabled, access authorization 1 = Yes.
static id MCIMakeAccountInfo(void) {
    Class infoClass = objc_getClass("CKAccountInfo");
    SEL validCounter = sel_registerName("validAccountInfoValidationCounterValue");
    SEL initSel = sel_registerName("initWithValidationCounter:accountStatus:accountPartition:hasValidCredentials:"
                                   "bypassPCSEncryption:deviceToDeviceEncryptionAvailability:walrusStatus:"
                                   "needsToVerifyTerms:accountAccessAuthorization:identifier:");
    if (!infoClass || ![infoClass respondsToSelector:validCounter] || ![infoClass instancesRespondToSelector:initSel]) return nil;
    NSUInteger counter = ((NSUInteger (*)(id, SEL))objc_msgSend)(infoClass, validCounter);
    return ((id (*)(id, SEL, NSUInteger, NSInteger, NSInteger, BOOL, BOOL, NSInteger, NSInteger, BOOL, NSInteger, id))objc_msgSend)(
        [infoClass alloc], initSel, counter, 1, 1, YES, NO, 3, 2, NO, 1, MCILocalUserName);
}

void MCIAccountInfoWithCompletionHandler(void (^handler)(id, NSError *)) {
    id info = MCIMakeAccountInfo();
    dispatch_async(MCIImplCallbackQueue(), ^{
        handler(info, info ? nil : MCICKError(CKErrorNotAuthenticated, @"Could not build the local account info", nil));
    });
}

#pragma mark - Database implementation methods

@interface MCIDatabaseImplementationMethods : NSObject
@end

@implementation MCIDatabaseImplementationMethods

// Structural accessors (the real getters read ivars that our raw instance never sets).
- (id)containerImplementation {
    id<MCIHasImplementation> container = (id<MCIHasImplementation>)[MCIOwnerOf(self) container];
    return container.implementation;
}
- (NSOperationQueue *)operationQueue { return MCISharedOperationQueue(); }
- (dispatch_queue_t)underlyingDispatchQueue { return MCIImplCallbackQueue(); }

// Operations: everything funnels into the database's own addOperation:.
- (void)addOperation:(CKDatabaseOperation *)op wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config {
    [db addOperation:op];
}

- (void)_addOperation:(CKDatabaseOperation *)op wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config isConvenience:(BOOL)convenience {
    [db addOperation:op];
}

- (void)_scheduleConvenienceOperation:(CKDatabaseOperation *)op wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config {
    [db addOperation:op];
}

// Convenience calls: the same single-operation helpers the public API uses.
- (void)fetchRecordWithID:(CKRecordID *)recordID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKRecord *, NSError *))handler {
    [db fetchRecordWithID:recordID completionHandler:handler];
}

- (void)saveRecord:(CKRecord *)record wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKRecord *, NSError *))handler {
    [db saveRecord:record completionHandler:handler];
}

- (void)deleteRecordWithID:(CKRecordID *)recordID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKRecordID *, NSError *))handler {
    [db deleteRecordWithID:recordID completionHandler:handler];
}

- (void)performQuery:(CKQuery *)query inZoneWithID:(CKRecordZoneID *)zoneID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(NSArray *, NSError *))handler {
    [db performQuery:query inZoneWithID:zoneID completionHandler:handler];
}

- (void)fetchAllRecordZonesWithWrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(NSArray *, NSError *))handler {
    [db fetchAllRecordZonesWithCompletionHandler:handler];
}

- (void)fetchRecordZoneWithID:(CKRecordZoneID *)zoneID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKRecordZone *, NSError *))handler {
    [db fetchRecordZoneWithID:zoneID completionHandler:handler];
}

- (void)saveRecordZone:(CKRecordZone *)zone wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKRecordZone *, NSError *))handler {
    [db saveRecordZone:zone completionHandler:handler];
}

- (void)deleteRecordZoneWithID:(CKRecordZoneID *)zoneID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKRecordZoneID *, NSError *))handler {
    [db deleteRecordZoneWithID:zoneID completionHandler:handler];
}

- (void)fetchAllSubscriptionsWithWrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(NSArray *, NSError *))handler {
    [db fetchAllSubscriptionsWithCompletionHandler:handler];
}

- (void)fetchSubscriptionWithID:(NSString *)subscriptionID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKSubscription *, NSError *))handler {
    [db fetchSubscriptionWithID:subscriptionID completionHandler:handler];
}

- (void)saveSubscription:(CKSubscription *)subscription wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(CKSubscription *, NSError *))handler {
    [db saveSubscription:subscription completionHandler:handler];
}

- (void)deleteSubscriptionWithID:(NSString *)subscriptionID wrappingDatabase:(CKDatabase *)db convenienceConfiguration:(id)config completionHandler:(void (^)(NSString *, NSError *))handler {
    [db deleteSubscriptionWithID:subscriptionID completionHandler:handler];
}

// iOS 17 device-capability probe: everything is supported locally.
- (void)checkSupportedDeviceCapabilitiesInZone:(id)zone desiredCapabilities:(id)capabilities options:(id)options wrappingDatabase:(CKDatabase *)db
                      convenienceConfiguration:(id)config completionHandler:(void (^)(NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(nil); });
}

// Cache management has no meaning without a cache.
- (void)clearCachesWithOptions:(id)options completionHandler:(void (^)(NSError *))handler {
    if (handler) dispatch_async(MCIImplCallbackQueue(), ^{ handler(nil); });
}
- (void)clearCacheEntriesForRecord:(id)record completionHandler:(void (^)(NSError *))handler {
    if (handler) dispatch_async(MCIImplCallbackQueue(), ^{ handler(nil); });
}
- (void)clearCacheEntriesForZone:(id)zone completionHandler:(void (^)(NSError *))handler {
    if (handler) dispatch_async(MCIImplCallbackQueue(), ^{ handler(nil); });
}
- (void)clearRecordCache {}
- (void)clearAssetCache {}

@end

#pragma mark - Container implementation methods

@interface MCIContainerImplementationMethods : NSObject
@end

@implementation MCIContainerImplementationMethods

- (dispatch_queue_t)underlyingDispatchQueue { return MCIImplCallbackQueue(); }
- (NSOperationQueue *)throttlingOperationQueue { return MCISharedOperationQueue(); }
- (void)accountInfoWithCompletionHandler:(void (^)(id, NSError *))handler { MCIAccountInfoWithCompletionHandler(handler); }
- (void)pushEnvironmentWithCompletionHandler:(void (^)(NSString *, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(@"development", nil); });
}

// CKSyncEngine's scheduler asks for this to tag its background task. The real answer is a synchronous round-trip
// to the iCloud daemon that never returns here; +[CKScheduler suggestedTaskRequestForActivity:] treats nil as
// "no endpoint" (it logs and carries on), so nil is the right answer rather than a stalled scheduler thread.
- (id)networkTransferEndpointWithError:(NSError **)error { return nil; }
- (NSString *)containerIdentifier { return [MCIOwnerOf(self) containerIdentifier]; }
- (id)containerID { return MCIContainerIDForIdentifier([MCIOwnerOf(self) containerIdentifier]); }

- (void)addOperation:(CKOperation *)op wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config {
    [container addOperation:op];
}

- (void)_scheduleConvenienceOperation:(CKOperation *)op wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config {
    [container addOperation:op];
}

- (void)_addPreparedConvenienceOperation:(CKOperation *)op {
    MCIEnqueueOperation(op);
}

- (void)accountStatusWithCompletionHandler:(void (^)(CKAccountStatus, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(CKAccountStatusAvailable, nil); });
}

- (void)fetchUserRecordIDWithCompletionHandler:(void (^)(CKRecordID *, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(MCILocalUserRecordID(), nil); });
}

- (void)statusForApplicationPermission:(NSUInteger)permission completionHandler:(void (^)(NSInteger, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(CKApplicationPermissionStatusGranted, nil); });
}

- (void)requestApplicationPermission:(NSUInteger)permission completionHandler:(void (^)(NSInteger, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(CKApplicationPermissionStatusGranted, nil); });
}

- (void)discoverAllIdentitiesWithWrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(NSArray *, NSError *))handler {
    MCIContainerDiscoverAllIdentities(container, handler);
}

- (void)discoverUserIdentityWithEmailAddress:(NSString *)email wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerDiscoverIdentity(container, [[CKUserIdentityLookupInfo alloc] initWithEmailAddress:email], handler);
}

- (void)discoverUserIdentityWithPhoneNumber:(NSString *)phone wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerDiscoverIdentity(container, [[CKUserIdentityLookupInfo alloc] initWithPhoneNumber:phone], handler);
}

- (void)discoverUserIdentityWithUserRecordID:(CKRecordID *)userRecordID wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerDiscoverIdentity(container, [[CKUserIdentityLookupInfo alloc] initWithUserRecordID:userRecordID], handler);
}

- (void)fetchShareParticipantWithEmailAddress:(NSString *)email wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerFetchParticipant(container, [[CKUserIdentityLookupInfo alloc] initWithEmailAddress:email], handler);
}

- (void)fetchShareParticipantWithPhoneNumber:(NSString *)phone wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerFetchParticipant(container, [[CKUserIdentityLookupInfo alloc] initWithPhoneNumber:phone], handler);
}

- (void)fetchShareParticipantWithUserRecordID:(CKRecordID *)userRecordID wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerFetchParticipant(container, [[CKUserIdentityLookupInfo alloc] initWithUserRecordID:userRecordID], handler);
}

- (void)fetchShareParticipantWithLookupInfo:(id)lookupInfo wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerFetchParticipant(container, lookupInfo, handler);
}

- (void)fetchShareMetadataWithURL:(NSURL *)url wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerFetchShareMetadata(container, url, handler);
}

- (void)acceptShareMetadata:(id)metadata wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    MCIContainerAcceptShareMetadata(container, metadata, handler);
}

- (void)requestAccessToShareURLs:(id)urls wrappingContainer:(CKContainer *)container convenienceConfiguration:(id)config completionHandler:(void (^)(id, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(nil, MCIImplSharingError()); });
}

- (void)fetchAllLongLivedOperationIDsWithCompletionHandler:(void (^)(NSArray *, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(@[], nil); });
}

- (void)fetchLongLivedOperationWithID:(NSString *)operationID wrappingContainer:(CKContainer *)container completionHandler:(void (^)(id, NSError *))handler {
    dispatch_async(MCIImplCallbackQueue(), ^{ handler(nil, nil); });
}

@end

#pragma mark - Tracing

// MASTERICLOUD_TRACE=1 logs every message that reaches one of our stand-ins and is NOT implemented by us,
// i.e. runs the real CloudKit code on a half-initialised object. That is the list of gaps to fill when the
// framework's own code (CKSyncEngine, the Swift API) starts calling something new in a later iOS version.

static NSMutableSet<NSString *> *MCITracedClasses(void) {
    static NSMutableSet *classes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ classes = [NSMutableSet set]; });
    return classes;
}

static void MCITraceForward(id self, SEL _cmd, NSInvocation *invocation) {
    SEL selector = invocation.selector;
    Class traced = Nil;
    for (Class cls = object_getClass(self); cls; cls = class_getSuperclass(cls)) {
        if ([MCITracedClasses() containsObject:NSStringFromClass(cls)]) { traced = cls; break; }
    }
    NSLog(@"[MasteriCloud:trace] -[%s %s]", class_getName(object_getClass(self)), sel_getName(selector));
    IMP original = traced ? class_getMethodImplementation(class_getSuperclass(traced), selector) : NULL;
    if (original) [invocation invokeUsingIMP:original];
}

void MCIInstallTrace(Class cls) {
    if (!cls || !getenv("MASTERICLOUD_TRACE")) return;
    @synchronized (MCITracedClasses()) {
        if ([MCITracedClasses() containsObject:NSStringFromClass(cls)]) return;
        [MCITracedClasses() addObject:NSStringFromClass(cls)];
    }
    NSSet *neverTrace = [NSSet setWithObjects:@"forwardInvocation:", @"methodSignatureForSelector:", @"forwardingTargetForSelector:",
                         @"dealloc", @".cxx_destruct", @"description", @"init", nil];
    for (Class sup = class_getSuperclass(cls); sup && sup != [NSObject class]; sup = class_getSuperclass(sup)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(sup, &count);
        for (unsigned i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            if ([neverTrace containsObject:NSStringFromSelector(sel)]) continue;
            unsigned ownCount = 0;
            BOOL overridden = NO;
            Method *own = class_copyMethodList(cls, &ownCount);
            for (unsigned j = 0; j < ownCount && !overridden; j++) overridden = method_getName(own[j]) == sel;
            free(own);
            if (!overridden) class_addMethod(cls, sel, _objc_msgForward, method_getTypeEncoding(methods[i]));
        }
        free(methods);
    }
    class_addMethod(cls, @selector(forwardInvocation:), (IMP)MCITraceForward, "v@:@");
    MCILog(@"tracing messages that fall through on %s", class_getName(cls));
}

#pragma mark - Grafting

static const void *kMCIOwnerKey = &kMCIOwnerKey;

/// The container or database an implementation object belongs to (the real ones are per container / database).
static id MCIOwnerOf(id implementation) {
    return objc_getAssociatedObject(implementation, kMCIOwnerKey);
}

/// Creates `name` as a subclass of the private class `superName` and copies every method of `methods` onto it.
static Class MCIGraftedSubclass(const char *superName, const char *name, Class methods) {
    Class super_ = objc_getClass(superName);
    if (!super_) return Nil;
    Class sub = MCIEnsureSubclass(super_, name);
    unsigned count = 0;
    Method *list = class_copyMethodList(methods, &count);
    for (unsigned i = 0; i < count; i++) {
        class_replaceMethod(sub, method_getName(list[i]), method_getImplementation(list[i]), method_getTypeEncoding(list[i]));
    }
    free(list);
    return sub;
}

id MCIOwnerOfImplementation(id implementation) {
    return MCIOwnerOf(implementation);
}

/// Not retained: the owner holds its implementation, not the other way round.
static id MCIImplementationFor(Class cls, id owner) {
    if (!cls) return nil;
    id implementation = MCIAllocRaw(cls);
    objc_setAssociatedObject(implementation, kMCIOwnerKey, owner, OBJC_ASSOCIATION_ASSIGN);
    return implementation;
}

id MCICreateDatabaseImplementation(id database) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = MCIGraftedSubclass("CKDatabaseImplementation", "MCIDatabaseImplementation", [MCIDatabaseImplementationMethods class]);
        MCIInstallTrace(cls);
    });
    return MCIImplementationFor(cls, database);
}

id MCICreateContainerImplementation(id container) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = MCIGraftedSubclass("CKContainerImplementation", "MCIContainerImplementation", [MCIContainerImplementationMethods class]);
        MCIInstallTrace(cls);
    });
    return MCIImplementationFor(cls, container);
}

/// The CKContainerID (identifier + environment) the framework passes around instead of a bare string.
/// Environment 1 is production, 2 is sandbox; a sideloaded development build is the latter.
id MCIContainerIDForIdentifier(NSString *identifier) {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    Class idClass = objc_getClass("CKContainerID");
    SEL initSel = sel_registerName("initWithContainerIdentifier:environment:");
    if (!idClass || ![idClass instancesRespondToSelector:initSel]) return nil;
    @synchronized (cache) {
        id containerID = cache[identifier];
        if (!containerID) {
            containerID = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)([idClass alloc], initSel, identifier, 2);
            cache[identifier] = containerID;
        }
        return containerID;
    }
}

/// The default CKConvenienceConfiguration Swift's convenience APIs read from the container.
id MCISharedConvenienceConfiguration(void) {
    static id configuration;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class configClass = objc_getClass("CKConvenienceConfiguration");
        Class operationConfig = objc_getClass("CKOperationConfiguration");
        SEL initSel = sel_registerName("initWithConfiguration:group:");
        if (!configClass || !operationConfig || ![configClass instancesRespondToSelector:initSel]) return;
        id operationConfiguration = [[operationConfig alloc] init];
        configuration = ((id (*)(id, SEL, id, id))objc_msgSend)([configClass alloc], initSel, operationConfiguration, nil);
    });
    return configuration;
}
