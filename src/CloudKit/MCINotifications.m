//
//  MCINotifications.m
//  MasteriCloud
//
//  See MCINotifications.h.
//

#import "MCINotifications.h"
#import "MCICloudKitInternal.h"
#import "MCICloudStoreInternal.h"
#import "MCIPredicate.h"
#import "MCISharing.h"
#import <objc/message.h>
#import <fcntl.h>
#import <unistd.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static NSString *const kMCICommandNotification = @"MasteriCloudRemoteCommand";

#pragma mark - Notification log (what CKFetchNotificationChangesOperation reads)

@interface MCINotificationLog : NSObject
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *entries;
@property (nonatomic) int64_t serial;
@property (nonatomic) NSUInteger badge;
@end

@implementation MCINotificationLog
- (void)persist {
    NSDictionary *plist = @{ @"serial": @(self.serial), @"badge": @(self.badge), @"entries": self.entries };
    MCIWritePlist(plist, self.url);
}
@end

static MCINotificationLog *MCILogForStore(MCICloudStore *store) {
    static NSMutableDictionary<NSString *, MCINotificationLog *> *logs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logs = [NSMutableDictionary dictionary]; });
    @synchronized (logs) {
        MCINotificationLog *log = logs[store.containerIdentifier];
        if (!log) {
            log = [MCINotificationLog new];
            NSURL *directory = [MCISubdirectoryURL(@"CloudKit", YES) URLByAppendingPathComponent:MCIEscapedPathComponent(store.containerIdentifier) isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL];
            log.url = [directory URLByAppendingPathComponent:@"notifications.plist"];
            NSDictionary *saved = MCIReadPlist(log.url);
            log.serial = [saved[@"serial"] longLongValue];
            log.badge = [saved[@"badge"] unsignedIntegerValue];
            log.entries = [NSMutableArray array];
            for (NSDictionary *entry in saved[@"entries"]) [log.entries addObject:[entry mutableCopy]];
            logs[store.containerIdentifier] = log;
        }
        return log;
    }
}

static const NSUInteger kMCIKeptNotifications = 200;

static int64_t MCIAppendToLog(MCICloudStore *store, NSDictionary *userInfo) {
    MCINotificationLog *log = MCILogForStore(store);
    @synchronized (log) {
        log.serial += 1;
        [log.entries addObject:[@{ @"serial": @(log.serial), @"userInfo": userInfo, @"read": @NO } mutableCopy]];
        if (log.entries.count > kMCIKeptNotifications) [log.entries removeObjectsInRange:NSMakeRange(0, log.entries.count - kMCIKeptNotifications)];
        [log persist];
        return log.serial;
    }
}

NSArray<NSDictionary *> *MCINotificationsSince(MCICloudStore *store, int64_t serial, BOOL includeRead) {
    MCINotificationLog *log = MCILogForStore(store);
    @synchronized (log) {
        NSMutableArray *result = [NSMutableArray array];
        for (NSDictionary *entry in log.entries) {
            if ([entry[@"serial"] longLongValue] <= serial) continue;
            if (!includeRead && [entry[@"read"] boolValue]) continue;
            [result addObject:entry];
        }
        return result;
    }
}

int64_t MCILatestNotificationSerial(MCICloudStore *store) {
    MCINotificationLog *log = MCILogForStore(store);
    @synchronized (log) { return log.serial; }
}

void MCIMarkNotificationsRead(MCICloudStore *store, NSArray<NSString *> *notificationUUIDs) {
    MCINotificationLog *log = MCILogForStore(store);
    @synchronized (log) {
        for (NSMutableDictionary *entry in log.entries) {
            NSString *nid = entry[@"userInfo"][@"ck"][@"nid"];
            for (NSString *uuid in notificationUUIDs) if ([nid caseInsensitiveCompare:uuid] == NSOrderedSame) entry[@"read"] = @YES;
        }
        [log persist];
    }
}

void MCISetBadgeValue(MCICloudStore *store, NSUInteger value) {
    MCINotificationLog *log = MCILogForStore(store);
    @synchronized (log) { log.badge = value; [log persist]; }
    MCILogVerbose(@"CloudKit: badge value for %@ set to %lu", store.containerIdentifier, (unsigned long)value);
}

#pragma mark - Live notification listeners (one per CKSyncEngine / observer)

static NSHashTable *MCIListeners(void) {
    static NSHashTable *listeners;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ listeners = [NSHashTable weakObjectsHashTable]; });
    return listeners;
}

static void MCIInstallListenerTracking(void) {
    Class listenerClass = NSClassFromString(@"CKNotificationListener");
    SEL sel = sel_registerName("_registerForSubscriptionWithID:inDatabase:handler:completionHandler:");
    Method method = listenerClass ? class_getInstanceMethod(listenerClass, sel) : NULL;
    if (!method) { MCILogVerbose(@"CloudKit: no CKNotificationListener to track on this iOS version"); return; }
    IMP original = method_getImplementation(method);
    IMP tracking = imp_implementationWithBlock(^(id listener, id subscriptionID, id database, id handler, id completion) {
        @synchronized (MCIListeners()) { [MCIListeners() addObject:listener]; }
        ((void (*)(id, SEL, id, id, id, id))original)(listener, sel, subscriptionID, database, handler, completion);
    });
    method_setImplementation(method, tracking);
}

#pragma mark - Building the push a subscription produces

typedef NS_ENUM(NSInteger, MCIRecordEvent) { MCIRecordEventCreated = 1, MCIRecordEventUpdated = 2, MCIRecordEventDeleted = 3 };

static NSDictionary *MCIApsForInfo(CKNotificationInfo *info, MCINotificationLog *log) {
    NSMutableDictionary *aps = [NSMutableDictionary dictionary];
    NSMutableDictionary *alert = [NSMutableDictionary dictionary];
    void (^put)(NSString *, id) = ^(NSString *key, id value) { if (value) alert[key] = value; };
    put(@"body", info.alertBody);
    put(@"loc-key", info.alertLocalizationKey);
    put(@"loc-args", info.alertLocalizationArgs);
    put(@"title", info.title);
    put(@"title-loc-key", info.titleLocalizationKey);
    put(@"title-loc-args", info.titleLocalizationArgs);
    put(@"subtitle", info.subtitle);
    put(@"subtitle-loc-key", info.subtitleLocalizationKey);
    put(@"subtitle-loc-args", info.subtitleLocalizationArgs);
    put(@"action-loc-key", info.alertActionLocalizationKey);
    put(@"launch-image", info.alertLaunchImage);
    if (alert.count) aps[@"alert"] = alert;
    if (info.shouldBadge) {
        @synchronized (log) { log.badge += 1; aps[@"badge"] = @(log.badge); [log persist]; }
    }
    if (info.soundName) aps[@"sound"] = info.soundName;
    if (info.category) aps[@"category"] = info.category;
    if (info.shouldSendContentAvailable) aps[@"content-available"] = @1;
    if (info.shouldSendMutableContent) aps[@"mutable-content"] = @1;
    return aps;
}

/// The simple field values a push can carry for a subscription's desiredKeys.
static NSDictionary *MCIPushFields(CKRecord *record, NSArray<NSString *> *keys) {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSString *key in keys) {
        id value = record[key];
        if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSDate class]]) fields[key] = value;
    }
    return fields;
}

/// The server numbers databases 1 private, 2 public, 3 shared (not like CKDatabaseScope).
static NSNumber *MCIPushDatabaseCode(CKDatabaseScope scope) {
    return @(scope == CKDatabaseScopePrivate ? 1 : (scope == CKDatabaseScopePublic ? 2 : 3));
}

static NSMutableDictionary *MCIBaseCK(MCICloudStore *store) {
    return [@{ @"ckuserid": MCILocalUserName, @"nid": [NSUUID UUID].UUIDString.lowercaseString,
               @"cid": store.containerIdentifier, @"ce": @2 } mutableCopy];
}

static NSArray<NSDictionary *> *MCIPushesForRecordChange(MCICloudStore *store, CKDatabaseScope scope, MCIRecordEvent event, CKRecord *record) {
    MCIDatabaseStore *database = [store databaseForScope:scope];
    MCINotificationLog *log = MCILogForStore(store);
    CKRecordZoneID *zoneID = scope == CKDatabaseScopeShared ? MCIZoneIDToShared(record.recordID.zoneID) : record.recordID.zoneID;
    NSMutableArray *pushes = [NSMutableArray array];
    for (CKSubscription *subscription in [database allSubscriptions]) {
        CKNotificationInfo *info = subscription.notificationInfo;
        if (!info) continue;
        NSMutableDictionary *ck = MCIBaseCK(store);
        switch (subscription.subscriptionType) {
            case CKSubscriptionTypeQuery: {
                CKQuerySubscription *query = (CKQuerySubscription *)subscription;
                if (![query.recordType isEqualToString:record.recordType]) continue;
                if (query.zoneID && ![query.zoneID isEqual:zoneID]) continue;
                CKQuerySubscriptionOptions wanted = event == MCIRecordEventCreated ? CKQuerySubscriptionOptionsFiresOnRecordCreation
                    : (event == MCIRecordEventUpdated ? CKQuerySubscriptionOptionsFiresOnRecordUpdate : CKQuerySubscriptionOptionsFiresOnRecordDeletion);
                if (!(query.querySubscriptionOptions & wanted)) continue;
                NSPredicate *predicate = MCIPreparePredicate(query.predicate ?: [NSPredicate predicateWithValue:YES]);
                [predicate allowEvaluation];
                BOOL matches = NO;
                @try { matches = [predicate evaluateWithObject:[database attributesForRecord:record]]; } @catch (NSException *exception) { matches = NO; }
                if (!matches) continue;
                ck[@"qry"] = @{ @"fo": @(event), @"rid": record.recordID.recordName, @"zid": zoneID.zoneName, @"zoid": zoneID.ownerName,
                                @"dbs": MCIPushDatabaseCode(scope), @"sid": subscription.subscriptionID, @"af": MCIPushFields(record, info.desiredKeys ?: @[]) };
                if (query.querySubscriptionOptions & CKQuerySubscriptionOptionsFiresOnce) [database deleteSubscriptionID:subscription.subscriptionID];
                break;
            }
            case CKSubscriptionTypeRecordZone: {
                CKRecordZoneSubscription *zoneSubscription = (CKRecordZoneSubscription *)subscription;
                if (![zoneSubscription.zoneID isEqual:zoneID]) continue;
                if (zoneSubscription.recordType && ![zoneSubscription.recordType isEqualToString:record.recordType]) continue;
                ck[@"fet"] = @{ @"zid": zoneID.zoneName, @"zoid": zoneID.ownerName, @"dbs": MCIPushDatabaseCode(scope), @"sid": subscription.subscriptionID };
                break;
            }
            case CKSubscriptionTypeDatabase: {
                if (MCIIsDefaultZone(zoneID)) continue;   // the default zone is not part of database change notifications
                ck[@"met"] = @{ @"dbs": MCIPushDatabaseCode(scope), @"sid": subscription.subscriptionID };
                break;
            }
            default: continue;
        }
        [pushes addObject:@{ @"ck": ck, @"aps": MCIApsForInfo(info, log) }];
    }
    return pushes;
}

/// A zone appearing or disappearing: only database subscriptions hear about it.
static NSArray<NSDictionary *> *MCIPushesForZoneChange(MCICloudStore *store, CKDatabaseScope scope) {
    MCIDatabaseStore *database = [store databaseForScope:scope];
    MCINotificationLog *log = MCILogForStore(store);
    NSMutableArray *pushes = [NSMutableArray array];
    for (CKSubscription *subscription in [database allSubscriptions]) {
        if (subscription.subscriptionType != CKSubscriptionTypeDatabase || !subscription.notificationInfo) continue;
        NSMutableDictionary *ck = MCIBaseCK(store);
        ck[@"met"] = @{ @"dbs": MCIPushDatabaseCode(scope), @"sid": subscription.subscriptionID };
        [pushes addObject:@{ @"ck": ck, @"aps": MCIApsForInfo(subscription.notificationInfo, log) }];
    }
    return pushes;
}

#pragma mark - Delivery

static id MCISharedApplication(void) {
    Class cls = NSClassFromString(@"UIApplication");
    return cls ? ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("sharedApplication")) : nil;
}

static void MCIDeliverToApplicationDelegate(NSDictionary *userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        id application = MCISharedApplication();
        id delegate = application ? ((id (*)(id, SEL))objc_msgSend)(application, sel_registerName("delegate")) : nil;
        SEL withCompletion = sel_registerName("application:didReceiveRemoteNotification:fetchCompletionHandler:");
        SEL plain = sel_registerName("application:didReceiveRemoteNotification:");
        if ([delegate respondsToSelector:withCompletion]) {
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, withCompletion, application, userInfo, ^(NSUInteger result) {
                MCILogVerbose(@"CloudKit: app handled the notification (fetch result %lu)", (unsigned long)result);
            });
        } else if ([delegate respondsToSelector:plain]) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, plain, application, userInfo);
        }
    });
}

/// An alert, sound or badge push shows as a local notification (if the app has been allowed to post them), which
/// reaches the same UNUserNotificationCenterDelegate callbacks.
static void MCIPostUserNotification(NSDictionary *userInfo) {
    NSDictionary *aps = userInfo[@"aps"];
    id alert = aps[@"alert"];
    if (!alert && !aps[@"sound"] && !aps[@"badge"]) return;
    Class centerClass = NSClassFromString(@"UNUserNotificationCenter"), contentClass = NSClassFromString(@"UNMutableNotificationContent");
    if (!centerClass || !contentClass) return;
    id center = ((id (*)(id, SEL))objc_msgSend)(centerClass, sel_registerName("currentNotificationCenter"));
    void (^onSettings)(id) = ^(id settings) {
        NSInteger status = ((NSInteger (*)(id, SEL))objc_msgSend)(settings, sel_registerName("authorizationStatus"));
        if (status < 2) return;   // not determined or denied
        id content = ((id (*)(id, SEL))objc_msgSend)([contentClass alloc], sel_registerName("init"));
        NSDictionary *fields = [alert isKindOfClass:[NSDictionary class]] ? alert : (alert ? @{ @"body": alert } : @{});
        NSString *title = fields[@"title"] ?: fields[@"title-loc-key"], *body = fields[@"body"] ?: fields[@"loc-key"];
        if (title) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setTitle:"), title);
        if (fields[@"subtitle"]) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setSubtitle:"), fields[@"subtitle"]);
        if (body) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setBody:"), body);
        if (aps[@"badge"]) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setBadge:"), aps[@"badge"]);
        if (aps[@"category"]) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setCategoryIdentifier:"), aps[@"category"]);
        ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setUserInfo:"), userInfo);
        Class soundClass = NSClassFromString(@"UNNotificationSound");
        if (aps[@"sound"] && soundClass) {
            id sound = [aps[@"sound"] isEqual:@"default"] ? ((id (*)(id, SEL))objc_msgSend)(soundClass, sel_registerName("defaultSound"))
                                                          : ((id (*)(id, SEL, id))objc_msgSend)(soundClass, sel_registerName("soundNamed:"), aps[@"sound"]);
            ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setSound:"), sound);
        }
        id trigger = ((id (*)(id, SEL, double, BOOL))objc_msgSend)(NSClassFromString(@"UNTimeIntervalNotificationTrigger"), sel_registerName("triggerWithTimeInterval:repeats:"), 1.0, NO);
        id request = ((id (*)(id, SEL, id, id, id))objc_msgSend)(NSClassFromString(@"UNNotificationRequest"), sel_registerName("requestWithIdentifier:content:trigger:"),
                                                                 userInfo[@"ck"][@"nid"] ?: [NSUUID UUID].UUIDString, content, trigger);
        ((void (*)(id, SEL, id, id))objc_msgSend)(center, sel_registerName("addNotificationRequest:withCompletionHandler:"), request, ^(NSError *error) {
            if (error) MCILogVerbose(@"CloudKit: could not post the notification: %@", error);
        });
    };
    ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("getNotificationSettingsWithCompletionHandler:"), onSettings);
}

void MCIDeliverNotification(MCICloudStore *store, NSDictionary *userInfo) {
    MCIAppendToLog(store, userInfo);
    NSArray *listeners;
    @synchronized (MCIListeners()) { listeners = MCIListeners().allObjects; }
    SEL handle = sel_registerName("handlePushNotificationWithPayload:completionHandler:");
    for (id listener in listeners) {
        if ([listener respondsToSelector:handle]) ((void (*)(id, SEL, id, id))objc_msgSend)(listener, handle, userInfo, ^{});
    }
    MCILogVerbose(@"CloudKit: delivered notification %@ to %lu listeners", userInfo[@"ck"][@"nid"], (unsigned long)listeners.count);
    MCIDeliverToApplicationDelegate(userInfo);
    MCIPostUserNotification(userInfo);
}

#pragma mark - Reading a command's record description

static NSDate *MCIParseDate(id value) {
    if ([value isKindOfClass:[NSNumber class]]) return [NSDate dateWithTimeIntervalSince1970:[value doubleValue]];
    if (![value isKindOfClass:[NSString class]]) return nil;
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    NSDate *date = [formatter dateFromString:value];
    if (date) return date;
    formatter.formatOptions |= NSISO8601DateFormatWithFractionalSeconds;
    return [formatter dateFromString:value];
}

static id MCIFieldValue(id json, CKRecordZoneID *zoneID, NSString **problem);

static id MCITaggedValue(NSDictionary *object, CKRecordZoneID *zoneID, NSString **problem) {
    if (object[@"$date"]) return MCIParseDate(object[@"$date"]);
    if (object[@"$data"]) return [[NSData alloc] initWithBase64EncodedString:object[@"$data"] options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (object[@"$ref"]) {
        id target = object[@"$ref"];
        NSString *name = [target isKindOfClass:[NSDictionary class]] ? target[@"name"] : target;
        CKReferenceAction action = [object[@"action"] isEqual:@"deleteSelf"] ? CKReferenceActionDeleteSelf : CKReferenceActionNone;
        return [[CKReference alloc] initWithRecordID:[[CKRecordID alloc] initWithRecordName:name zoneID:zoneID] action:action];
    }
    if (object[@"$location"]) {
        Class locationClass = NSClassFromString(@"CLLocation");
        NSDictionary *spec = object[@"$location"];
        if (!locationClass) { *problem = @"$location needs CoreLocation, which this app has not loaded"; return nil; }
        return ((id (*)(id, SEL, double, double))objc_msgSend)([locationClass alloc], sel_registerName("initWithLatitude:longitude:"),
                                                               [spec[@"latitude"] doubleValue], [spec[@"longitude"] doubleValue]);
    }
    if (object[@"$asset"]) {
        NSDictionary *spec = object[@"$asset"];
        NSURL *url = nil;
        if ([spec[@"file"] length]) {
            url = [NSURL fileURLWithPath:spec[@"file"]];
        } else {
            NSString *name = spec[@"name"] ?: @"asset.txt";
            url = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@", [NSUUID UUID].UUIDString, name]];
            [[spec[@"text"] ?: @"" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:url atomically:YES];
        }
        return [[CKAsset alloc] initWithFileURL:url];
    }
    *problem = [NSString stringWithFormat:@"unknown field object %@", object];
    return nil;
}

static id MCIFieldValue(id json, CKRecordZoneID *zoneID, NSString **problem) {
    if ([json isKindOfClass:[NSDictionary class]]) return MCITaggedValue(json, zoneID, problem);
    if ([json isKindOfClass:[NSArray class]]) {
        NSMutableArray *values = [NSMutableArray array];
        for (id element in json) {
            id value = MCIFieldValue(element, zoneID, problem);
            if (value) [values addObject:value];
        }
        return values;
    }
    return json == [NSNull null] ? nil : json;
}

#pragma mark - Commands

static CKDatabaseScope MCIScopeNamed(NSString *name) {
    if ([name isEqual:@"public"]) return CKDatabaseScopePublic;
    if ([name isEqual:@"shared"]) return CKDatabaseScopeShared;
    return CKDatabaseScopePrivate;
}

static NSDictionary *MCIFailure(NSString *message) {
    MCILog(@"CloudKit: remote command failed: %@", message);
    return @{ @"ok": @NO, @"error": message };
}

static CKRecordZoneID *MCIZoneForCommand(NSDictionary *command, CKDatabaseScope scope) {
    NSString *zoneName = command[@"zone"] ?: CKRecordZoneDefaultName;
    if (scope == CKDatabaseScopePublic) zoneName = CKRecordZoneDefaultName;
    return [[CKRecordZoneID alloc] initWithZoneName:zoneName ownerName:CKCurrentUserDefaultName];
}

/// Writes go to the owner's private store; the shared database is a view onto it.
static MCIDatabaseStore *MCIWriteStore(MCICloudStore *store, CKDatabaseScope scope) {
    return [store databaseForScope:scope == CKDatabaseScopeShared ? CKDatabaseScopePrivate : scope];
}

static NSDictionary *MCIRunRecordCommand(NSDictionary *command, MCICloudStore *store, CKDatabaseScope scope, BOOL deleting) {
    MCIDatabaseStore *writer = MCIWriteStore(store, scope);
    CKRecordZoneID *zoneID = MCIZoneForCommand(command, scope);
    if (!MCIIsDefaultZone(zoneID) && ![writer zoneForID:zoneID]) {
        if (deleting) return MCIFailure([NSString stringWithFormat:@"zone %@ does not exist", zoneID.zoneName]);
        NSError *error = nil;
        if (![writer saveZone:[[CKRecordZone alloc] initWithZoneID:zoneID] error:&error]) return MCIFailure(error.localizedDescription);
        for (NSDictionary *push in MCIPushesForZoneChange(store, scope)) MCIDeliverNotification(store, push);   // the zone is new to this device
    }
    NSArray *specs = command[@"records"] ?: (command[@"record"] ? @[command[@"record"]] : @[command]);
    NSUInteger delivered = 0;
    for (NSDictionary *spec in specs) {
        NSString *name = spec[@"name"];
        if (!name.length) return MCIFailure(@"a record needs a \"name\"");
        CKRecordID *recordID = [[CKRecordID alloc] initWithRecordName:name zoneID:zoneID];
        CKRecord *existing = [writer fetchRecordID:recordID desiredKeys:nil error:NULL];
        NSArray<NSDictionary *> *pushes;
        if (deleting) {
            if (!existing) continue;   // nothing to delete
            MCIModifyResult *result = [writer saveRecords:@[] deleteIDs:@[recordID] policy:CKRecordSaveAllKeys atomic:NO];
            if (result.deleteErrors.count) return MCIFailure([result.deleteErrors.allValues.firstObject localizedDescription]);
            pushes = MCIPushesForRecordChange(store, scope, MCIRecordEventDeleted, existing);
        } else {
            NSString *type = spec[@"type"] ?: existing.recordType;
            if (!type.length) return MCIFailure([NSString stringWithFormat:@"record %@ needs a \"type\"", name]);
            CKRecord *record = existing ?: [[CKRecord alloc] initWithRecordType:type recordID:recordID];
            NSDictionary *fields = spec[@"fields"] ?: @{};
            for (NSString *key in fields) {
                NSString *problem = nil;
                id value = MCIFieldValue(fields[key], zoneID, &problem);
                if (problem) return MCIFailure([NSString stringWithFormat:@"field %@: %@", key, problem]);
                [record setObject:(id<CKRecordValue>)value forKey:key];
            }
            if (spec[@"parent"]) record.parent = [[CKReference alloc] initWithRecordID:[[CKRecordID alloc] initWithRecordName:spec[@"parent"] zoneID:zoneID] action:CKReferenceActionNone];
            MCIModifyResult *result = [writer saveRecords:@[record] deleteIDs:@[] policy:CKRecordSaveChangedKeys atomic:NO];
            if (result.saveErrors.count) return MCIFailure([result.saveErrors.allValues.firstObject localizedDescription]);
            pushes = MCIPushesForRecordChange(store, scope, existing ? MCIRecordEventUpdated : MCIRecordEventCreated, result.saved.firstObject);
        }
        for (NSDictionary *push in pushes) { MCIDeliverNotification(store, push); delivered++; }
    }
    return @{ @"ok": @YES, @"notifications": @(delivered) };
}

static NSDictionary *MCIRunZoneCommand(NSDictionary *command, MCICloudStore *store, CKDatabaseScope scope, BOOL deleting) {
    MCIDatabaseStore *writer = MCIWriteStore(store, scope);
    CKRecordZoneID *zoneID = MCIZoneForCommand(command, scope);
    NSError *error = nil;
    if (deleting) {
        if (![writer deleteZoneID:zoneID error:&error]) return MCIFailure(error.localizedDescription);
    } else if (![writer saveZone:[[CKRecordZone alloc] initWithZoneID:zoneID] error:&error]) {
        return MCIFailure(error.localizedDescription);
    }
    NSArray *pushes = MCIPushesForZoneChange(store, scope);
    for (NSDictionary *push in pushes) MCIDeliverNotification(store, push);
    return @{ @"ok": @YES, @"notifications": @(pushes.count) };
}

/// A subscription's notification without any change behind it (to try an app's handling of one).
static NSDictionary *MCIRunNotifyCommand(NSDictionary *command, MCICloudStore *store, CKDatabaseScope scope) {
    CKSubscription *subscription = [[store databaseForScope:scope] subscriptionForID:command[@"subscription"] ?: @""];
    if (!subscription) return MCIFailure([NSString stringWithFormat:@"no subscription %@ in the %@ database", command[@"subscription"], command[@"database"] ?: @"private"]);
    if (subscription.subscriptionType == CKSubscriptionTypeDatabase) {
        NSArray *pushes = MCIPushesForZoneChange(store, scope);
        for (NSDictionary *push in pushes) if ([push[@"ck"][@"met"][@"sid"] isEqual:subscription.subscriptionID]) MCIDeliverNotification(store, push);
        return @{ @"ok": @YES, @"notifications": @1 };
    }
    CKRecordZoneID *zoneID = MCIGet(subscription, "zoneID") ?: MCIZoneForCommand(command, scope);
    CKRecord *record = [[CKRecord alloc] initWithRecordType:MCIGet(subscription, "recordType") ?: command[@"type"] ?: @"Record"
                                                   recordID:[[CKRecordID alloc] initWithRecordName:command[@"name"] ?: [NSUUID UUID].UUIDString zoneID:zoneID]];
    for (NSString *key in command[@"fields"] ?: @{}) {
        NSString *problem = nil;
        id value = MCIFieldValue(command[@"fields"][key], zoneID, &problem);
        if (value) [record setObject:(id<CKRecordValue>)value forKey:key];
    }
    NSUInteger delivered = 0;
    for (NSDictionary *push in MCIPushesForRecordChange(store, scope, MCIRecordEventUpdated, record)) {
        NSDictionary *ck = push[@"ck"];
        if ([(ck[@"qry"] ?: ck[@"fet"])[@"sid"] isEqual:subscription.subscriptionID]) { MCIDeliverNotification(store, push); delivered++; }
    }
    return @{ @"ok": @YES, @"notifications": @(delivered) };
}

static NSDictionary *MCIRunRawPush(NSDictionary *command, MCICloudStore *store) {
    NSMutableDictionary *userInfo = [command[@"payload"] mutableCopy];
    if (![userInfo[@"ck"] isKindOfClass:[NSDictionary class]]) return MCIFailure(@"a push needs a \"payload\" with a \"ck\" dictionary");
    NSMutableDictionary *ck = [userInfo[@"ck"] mutableCopy];
    for (NSString *key in MCIBaseCK(store)) if (!ck[key]) ck[key] = MCIBaseCK(store)[key];
    userInfo[@"ck"] = ck;
    MCIDeliverNotification(store, userInfo);
    return @{ @"ok": @YES, @"notifications": @1 };
}

NSDictionary *MCIRunRemoteCommand(NSDictionary *command) {
    @try {
        if ([command[@"commands"] isKindOfClass:[NSArray class]]) {
            NSMutableArray *results = [NSMutableArray array];
            BOOL ok = YES;
            for (NSDictionary *each in command[@"commands"]) {
                NSDictionary *result = MCIRunRemoteCommand(each);
                ok = ok && [result[@"ok"] boolValue];
                [results addObject:result];
            }
            return @{ @"ok": @(ok), @"results": results };
        }
        NSString *op = command[@"op"];
        MCICloudStore *store = [MCICloudStore storeForContainerIdentifier:command[@"container"]];
        CKDatabaseScope scope = MCIScopeNamed(command[@"database"]);
        MCILog(@"CloudKit: simulating %@ from another device in the %@ database", op, command[@"database"] ?: @"private");
        if ([op isEqual:@"save"]) return MCIRunRecordCommand(command, store, scope, NO);
        if ([op isEqual:@"delete"]) return MCIRunRecordCommand(command, store, scope, YES);
        if ([op isEqual:@"createZone"]) return MCIRunZoneCommand(command, store, scope, NO);
        if ([op isEqual:@"deleteZone"]) return MCIRunZoneCommand(command, store, scope, YES);
        if ([op isEqual:@"notify"]) return MCIRunNotifyCommand(command, store, scope);
        if ([op isEqual:@"push"]) return MCIRunRawPush(command, store);
        return MCIFailure([NSString stringWithFormat:@"unknown op \"%@\" (save, delete, createZone, deleteZone, notify, push)", op]);
    } @catch (NSException *exception) {
        return MCIFailure([NSString stringWithFormat:@"%@: %@", exception.name, exception.reason]);
    }
}

NSDictionary *MasteriCloudSimulateRemoteChange(NSDictionary *command) { return MCIRunRemoteCommand(command); }

#pragma mark - Inbox and in-process trigger

static dispatch_queue_t MCIRemoteQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.mastericloud.remote", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static void MCIProcessInbox(void) {
    NSURL *inbox = MCISubdirectoryURL(@"Inbox", YES), *done = [inbox URLByAppendingPathComponent:@"Done" isDirectory:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:inbox includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL];
    files = [files sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) { return [a.lastPathComponent compare:b.lastPathComponent]; }];
    for (NSURL *file in files) {
        if (![file.pathExtension.lowercaseString isEqual:@"json"]) continue;
        NSData *data = [NSData dataWithContentsOfURL:file];
        id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (!parsed) {   // probably still being written; the directory event fires again when it is complete
            NSDate *modified = nil;
            [file getResourceValue:&modified forKey:NSURLContentModificationDateKey error:NULL];
            if (modified && -[modified timeIntervalSinceNow] < 5) continue;
        }
        id result;
        if ([parsed isKindOfClass:[NSDictionary class]]) result = MCIRunRemoteCommand(parsed);
        else if ([parsed isKindOfClass:[NSArray class]]) result = MCIRunRemoteCommand(@{ @"commands": parsed });
        else result = MCIFailure(@"the file is not a JSON object or array");
        [fm createDirectoryAtURL:done withIntermediateDirectories:YES attributes:nil error:NULL];
        NSData *report = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:NULL];
        [report writeToURL:[done URLByAppendingPathComponent:[file.lastPathComponent stringByAppendingString:@".result.json"]] atomically:YES];
        [fm removeItemAtURL:[done URLByAppendingPathComponent:file.lastPathComponent] error:NULL];
        [fm moveItemAtURL:file toURL:[done URLByAppendingPathComponent:file.lastPathComponent] error:NULL];
    }
}

static const void *kMCIInboxSourceKey = &kMCIInboxSourceKey;

static void MCIStartInboxWatcher(void) {
    NSURL *inbox = MCISubdirectoryURL(@"Inbox", YES);
    int descriptor = open(inbox.path.fileSystemRepresentation, O_EVTONLY);
    if (descriptor < 0) return;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)descriptor, DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND, MCIRemoteQueue());
    dispatch_source_set_event_handler(source, ^{ MCIProcessInbox(); });
    dispatch_source_set_cancel_handler(source, ^{ close(descriptor); });
    dispatch_resume(source);
    objc_setAssociatedObject([NSProcessInfo processInfo], &kMCIInboxSourceKey, source, OBJC_ASSOCIATION_RETAIN);   // lives as long as the process
    // Files dropped while the app was not running, once the app has had a moment to set up its subscriptions.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), MCIRemoteQueue(), ^{ MCIProcessInbox(); });
}

void MCIInstallNotifications(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MCIInstallListenerTracking();
        [[NSNotificationCenter defaultCenter] addObserverForName:kMCICommandNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            NSDictionary *command = note.userInfo.count ? note.userInfo : ([note.object isKindOfClass:[NSDictionary class]] ? note.object : nil);
            if (!command) return;
            dispatch_async(MCIRemoteQueue(), ^{ MCIRunRemoteCommand(command); });
        }];
        MCIStartInboxWatcher();
    });
}
