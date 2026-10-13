#import "MCICloudStoreInternal.h"
#import "MCIPredicate.h"
#import "MCISharing.h"
#import <objc/message.h>

#pragma mark - Errors and small helpers

NSError *MCICKError(CKErrorCode code, NSString *message, NSDictionary *extra) {
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:message forKey:NSLocalizedDescriptionKey];
    [info addEntriesFromDictionary:extra ?: @{}];
    return [NSError errorWithDomain:CKErrorDomain code:code userInfo:info];
}

NSError *MCIPartialFailureError(NSDictionary *errorsByItemID) {
    return MCICKError(CKErrorPartialFailure, @"Partial failure", @{ CKPartialErrorsByItemIDKey: errorsByItemID });
}

CKRecordID *MCILocalUserRecordID(void) {
    static CKRecordID *userID;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ userID = [[CKRecordID alloc] initWithRecordName:MCILocalUserName]; });
    return userID;
}

void MCIMarkRecordClean(CKRecord *record) {
    SEL reset = sel_registerName("resetChangedKeys");
    if ([record respondsToSelector:reset]) ((void (*)(id, SEL))objc_msgSend)(record, reset);
}

/// CKRecord.encryptedValues (iOS 15+), fetched through the runtime so the dylib keeps its iOS 14 deployment target.
static id MCIEncryptedStore(CKRecord *record) {
    SEL selector = sel_registerName("encryptedValues");
    return [record respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(record, selector) : nil;
}

static id MCIEncryptedValue(CKRecord *record, NSString *key) {
    return [MCIEncryptedStore(record) objectForKeyedSubscript:key];
}

static void MCISetEncryptedValue(CKRecord *record, NSString *key, id value) {
    [MCIEncryptedStore(record) setObject:value forKeyedSubscript:key];
}

/// Keys held in CKRecord.encryptedValues. That object is a facade over the same value store, so these keys
/// also appear in -allKeys / -changedKeys, but they have to be read and written through the facade.
static NSSet<NSString *> *MCIEncryptedKeys(CKRecord *record, SEL listSelector) {
    id store = MCIEncryptedStore(record);
    NSArray *keys = [store respondsToSelector:listSelector] ? ((id (*)(id, SEL))objc_msgSend)(store, listSelector) : nil;
    return keys ? [NSSet setWithArray:keys] : [NSSet set];
}

static void MCIRemoveKey(CKRecord *record, NSString *key, NSSet<NSString *> *encryptedKeys) {
    if ([encryptedKeys containsObject:key]) MCISetEncryptedValue(record, key, nil);
    else [record setObject:nil forKey:key];
}

void MCIFilterRecordToKeys(CKRecord *record, NSArray<NSString *> *keys) {
    if (keys) {
        NSSet *encrypted = MCIEncryptedKeys(record, @selector(allKeys));
        for (NSString *key in record.allKeys) {
            if (![keys containsObject:key]) MCIRemoveKey(record, key, encrypted);
        }
    }
    MCIMarkRecordClean(record);
}

/// Server-assigned CKRecord fields have no public setters; the ivars survive a keyed-archive round trip.
void MCISetIvar(id object, const char *name, id value) {
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    if (ivar) object_setIvar(object, ivar, value);
}

BOOL MCIIsDefaultZone(CKRecordZoneID *zoneID) {
    return [zoneID.zoneName isEqualToString:CKRecordZoneDefaultName];
}

static NSString *MCIZoneDirectoryName(CKRecordZoneID *zoneID) {
    return [NSString stringWithFormat:@"%@@%@", MCIEscapedPathComponent(zoneID.zoneName), MCIEscapedPathComponent(zoneID.ownerName)];
}

NSData *MCIWritePlist(id plist, NSURL *url) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (data) [data writeToURL:url options:NSDataWritingAtomic error:NULL];
    return data;
}

id MCIReadPlist(NSURL *url) {
    NSData *data = [NSData dataWithContentsOfURL:url];
    return data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:NULL error:NULL] : nil;
}

NSSet<Class> *MCIArchiveClasses(void) {
    static NSSet *classes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        classes = [NSSet setWithObjects:[NSDictionary class], [NSArray class], [NSString class], [NSNull class], [CKRecord class], nil];
    });
    return classes;
}

#pragma mark - Token encoding (a token is just "mci1:<serial>")

CKServerChangeToken *MCIMakeToken(int64_t serial) {
    NSData *data = [[NSString stringWithFormat:@"mci1:%lld", serial] dataUsingEncoding:NSUTF8StringEncoding];
    CKServerChangeToken *token = MCIAllocRaw([CKServerChangeToken class]);
    SEL initWithData = sel_registerName("initWithData:");
    if ([token respondsToSelector:initWithData]) {
        return ((id (*)(id, SEL, NSData *))objc_msgSend)(token, initWithData, data);
    }
    return nil;
}

/// -1 when the token is not one of ours.
int64_t MCITokenSerial(CKServerChangeToken *token) {
    SEL dataSel = sel_registerName("data");
    if (![token respondsToSelector:dataSel]) return -1;
    NSData *data = ((id (*)(id, SEL))objc_msgSend)(token, dataSel);
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (![string hasPrefix:@"mci1:"]) return -1;
    return [[string substringFromIndex:5] longLongValue];
}

#pragma mark - Query sorting

/// Orders two records' field dictionaries by one sort descriptor. A CKLocationSortDescriptor orders by distance
/// from its relative location (nearest first when ascending); everything else is plain key-path ordering.
static NSComparisonResult MCICompareHits(NSSortDescriptor *descriptor, NSDictionary *a, NSDictionary *b) {
    if (![descriptor isKindOfClass:[CKLocationSortDescriptor class]]) return [descriptor compareObject:a toObject:b];
    id relative = [(CKLocationSortDescriptor *)descriptor relativeLocation];
    double (^distance)(NSDictionary *) = ^double(NSDictionary *fields) {
        id location = fields[descriptor.key];
        if (!location) return INFINITY;
        return ((double (*)(id, SEL, id))objc_msgSend)(location, sel_registerName("distanceFromLocation:"), relative);
    };
    double da = distance(a), db = distance(b);
    NSComparisonResult result = da < db ? NSOrderedAscending : (da > db ? NSOrderedDescending : NSOrderedSame);
    return descriptor.ascending ? result : (NSComparisonResult)-result;
}

#pragma mark - Result containers

@implementation MCIModifyResult
- (instancetype)init {
    if ((self = [super init])) {
        _saved = [NSMutableArray array];
        _saveErrors = [NSMutableDictionary dictionary];
        _deleted = [NSMutableArray array];
        _deleteErrors = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

@implementation MCIRecordChanges
- (instancetype)init {
    if ((self = [super init])) {
        _changed = [NSMutableArray array];
        _deleted = [NSMutableArray array];
    }
    return self;
}
@end

@implementation MCIDatabaseChanges
- (instancetype)init {
    if ((self = [super init])) {
        _changedZones = [NSMutableArray array];
        _deletedZones = [NSMutableArray array];
    }
    return self;
}
@end

#pragma mark - In-memory model

@implementation MCIEntry
@end

@implementation MCIZone
@end

#pragma mark - MCIDatabaseStore

@implementation MCIDatabaseStore

- (instancetype)initWithScope:(CKDatabaseScope)scope directory:(NSURL *)directory {
    if ((self = [super init])) {
        _scope = scope;
        _directory = directory;
        _zones = [NSMutableDictionary dictionary];
        _deletedZones = [NSMutableArray array];
        _subscriptions = [NSMutableDictionary dictionary];
        [[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL];
        [self load];
    }
    return self;
}

#pragma mark Persistence

- (NSURL *)zonesDirectory { return [_directory URLByAppendingPathComponent:@"Zones" isDirectory:YES]; }

- (void)load {
    NSDictionary *database = MCIReadPlist([_directory URLByAppendingPathComponent:@"database.plist"]);
    _counter = [database[@"counter"] longLongValue];
    [_deletedZones addObjectsFromArray:database[@"deletedZones"] ?: @[]];

    NSDictionary *subs = MCIReadPlist([_directory URLByAppendingPathComponent:@"subscriptions.plist"]);
    [_subscriptions addEntriesFromDictionary:subs ?: @{}];

    NSArray *dirs = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:[self zonesDirectory] includingPropertiesForKeys:nil options:0 error:NULL];
    for (NSURL *dir in dirs) {
        NSDictionary *meta = MCIReadPlist([dir URLByAppendingPathComponent:@"zone.plist"]);
        if (!meta) continue;
        MCIZone *zone = [MCIZone new];
        zone.zoneID = [[CKRecordZoneID alloc] initWithZoneName:meta[@"zoneName"] ownerName:meta[@"ownerName"]];
        zone.capabilities = [meta[@"capabilities"] unsignedIntegerValue];
        zone.counter = [meta[@"counter"] longLongValue];
        zone.databaseSerial = [meta[@"databaseSerial"] longLongValue];
        zone.directory = dir;
        zone.tombstones = [NSMutableArray array];
        for (NSDictionary *tomb in meta[@"tombstones"]) [zone.tombstones addObject:[tomb mutableCopy]];
        zone.entries = [NSMutableDictionary dictionary];
        NSDictionary *serials = meta[@"serials"], *types = meta[@"types"];
        for (NSString *name in serials) {
            NSString *file = [MCIEscapedPathComponent(name) stringByAppendingString:@".ckrecord"];
            NSData *blob = [NSData dataWithContentsOfURL:[[dir URLByAppendingPathComponent:@"Records" isDirectory:YES] URLByAppendingPathComponent:file]];
            if (!blob) continue;
            MCIEntry *entry = [MCIEntry new];
            entry.name = name;
            entry.type = types[name] ?: @"";
            entry.blob = blob;
            entry.serial = [serials[name] longLongValue];
            zone.entries[name] = entry;
        }
        _zones[zone.zoneID] = zone;
    }
}

- (void)persistDatabase {
    MCIWritePlist(@{ @"counter": @(_counter), @"deletedZones": _deletedZones }, [_directory URLByAppendingPathComponent:@"database.plist"]);
}

- (void)persistSubscriptions {
    MCIWritePlist(_subscriptions, [_directory URLByAppendingPathComponent:@"subscriptions.plist"]);
}

- (void)persistZone:(MCIZone *)zone {
    NSMutableDictionary *serials = [NSMutableDictionary dictionary], *types = [NSMutableDictionary dictionary];
    for (NSString *name in zone.entries) {
        serials[name] = @(zone.entries[name].serial);
        types[name] = zone.entries[name].type;
    }
    MCIWritePlist(@{ @"zoneName": zone.zoneID.zoneName, @"ownerName": zone.zoneID.ownerName,
                     @"capabilities": @(zone.capabilities), @"counter": @(zone.counter), @"databaseSerial": @(zone.databaseSerial),
                     @"serials": serials, @"types": types, @"tombstones": zone.tombstones },
                  [zone.directory URLByAppendingPathComponent:@"zone.plist"]);
}

- (NSURL *)recordFileForName:(NSString *)name inZone:(MCIZone *)zone {
    return [[zone.directory URLByAppendingPathComponent:@"Records" isDirectory:YES]
            URLByAppendingPathComponent:[MCIEscapedPathComponent(name) stringByAppendingString:@".ckrecord"]];
}

#pragma mark Zones

- (MCIZone *)createZoneForID:(CKRecordZoneID *)zoneID capabilities:(NSUInteger)capabilities {
    MCIZone *zone = [MCIZone new];
    zone.zoneID = zoneID;
    zone.capabilities = capabilities;
    zone.entries = [NSMutableDictionary dictionary];
    zone.tombstones = [NSMutableArray array];
    zone.directory = [[self zonesDirectory] URLByAppendingPathComponent:MCIZoneDirectoryName(zoneID) isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:[zone.directory URLByAppendingPathComponent:@"Records" isDirectory:YES]
                             withIntermediateDirectories:YES attributes:nil error:NULL];
    _counter += 1;
    zone.databaseSerial = _counter;
    _zones[zoneID] = zone;
    // Re-creating a zone supersedes its deletion tombstone.
    NSMutableArray *kept = [NSMutableArray array];
    for (NSDictionary *tomb in _deletedZones) {
        if (![tomb[@"zoneName"] isEqualToString:zoneID.zoneName] || ![tomb[@"ownerName"] isEqualToString:zoneID.ownerName]) [kept addObject:tomb];
    }
    _deletedZones = kept;
    [self persistZone:zone];
    [self persistDatabase];
    return zone;
}

/// The default zone exists from the start in the private and public databases.
- (MCIZone *)zoneObjectForID:(CKRecordZoneID *)zoneID create:(BOOL)create {
    MCIZone *zone = _zones[zoneID];
    if (zone) return zone;
    BOOL ownedByUser = [zoneID.ownerName isEqualToString:CKCurrentUserDefaultName];
    if (create && MCIIsDefaultZone(zoneID) && ownedByUser && _scope != CKDatabaseScopeShared) {
        return [self createZoneForID:zoneID capabilities:0];
    }
    return nil;
}

- (CKRecordZone *)publicZoneFromState:(MCIZone *)state {
    CKRecordZone *zone = MCIIsDefaultZone(state.zoneID) ? [CKRecordZone defaultRecordZone] : [[CKRecordZone alloc] initWithZoneID:state.zoneID];
    SEL setCaps = sel_registerName("setCapabilities:");
    if (!MCIIsDefaultZone(state.zoneID) && [zone respondsToSelector:setCaps]) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(zone, setCaps, state.capabilities);
    }
    NSDictionary *shareInfo = [self shareInfoForRootName:@"" zone:state.zoneID];   // a zone-wide share has no root record
    if (shareInfo) {
        CKRecordID *shareID = [[CKRecordID alloc] initWithRecordName:shareInfo[@"share"] zoneID:state.zoneID];
        MCISend(zone, "setShare:", [[CKReference alloc] initWithRecordID:shareID action:CKReferenceActionNone]);
    }
    return zone;
}

- (NSArray<CKRecordZone *> *)allZones {
    @synchronized (self) {
        [self zoneObjectForID:[CKRecordZone defaultRecordZone].zoneID create:YES];
        NSMutableArray *zones = [NSMutableArray array];
        for (MCIZone *state in _zones.allValues) [zones addObject:[self publicZoneFromState:state]];
        return zones;
    }
}

- (CKRecordZone *)zoneForID:(CKRecordZoneID *)zoneID {
    @synchronized (self) {
        MCIZone *state = [self zoneObjectForID:zoneID create:YES];
        return state ? [self publicZoneFromState:state] : nil;
    }
}

- (CKRecordZone *)saveZone:(CKRecordZone *)zone error:(NSError **)error {
    @synchronized (self) {
        if (_scope == CKDatabaseScopePublic && !MCIIsDefaultZone(zone.zoneID)) {
            if (error) *error = MCICKError(CKErrorPermissionFailure, @"The public database only has the default zone", nil);
            return nil;
        }
        if (_scope == CKDatabaseScopeShared) {
            if (error) *error = MCICKError(CKErrorPermissionFailure, @"Zones cannot be created in the shared database", nil);
            return nil;
        }
        MCIZone *state = _zones[zone.zoneID] ?: [self createZoneForID:zone.zoneID capabilities:MCIIsDefaultZone(zone.zoneID) ? 0 : 7];
        return [self publicZoneFromState:state];
    }
}

- (BOOL)deleteZoneID:(CKRecordZoneID *)zoneID error:(NSError **)error {
    @synchronized (self) {
        MCIZone *state = _zones[zoneID];
        if (!state) {
            if (error) *error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
            return NO;
        }
        [self purgeSharesInZone:state];
        [[NSFileManager defaultManager] removeItemAtURL:state.directory error:NULL];
        [_zones removeObjectForKey:zoneID];
        _counter += 1;
        [_deletedZones addObject:[@{ @"zoneName": zoneID.zoneName, @"ownerName": zoneID.ownerName, @"serial": @(_counter) } mutableCopy]];
        [self persistDatabase];
        return YES;
    }
}

#pragma mark Record encoding

/// A record read back from disk, assets re-attached, ready to hand to the app.
- (CKRecord *)decodeEntry:(MCIEntry *)entry zone:(MCIZone *)zone {
    return [self decodeBlob:entry.blob name:entry.name zone:zone withAssets:YES];
}

- (CKRecord *)decodeBlob:(NSData *)blob name:(NSString *)name zone:(MCIZone *)zone withAssets:(BOOL)withAssets {
    NSError *error = nil;
    NSDictionary *archive = [NSKeyedUnarchiver unarchivedObjectOfClasses:MCIArchiveClasses() fromData:blob error:&error];
    CKRecord *record = archive[@"record"];
    if (![record isKindOfClass:[CKRecord class]]) {
        MCILog(@"CloudKit store: could not decode record %@ (%@)", name, error);
        return nil;
    }
    if ([record isKindOfClass:[CKShare class]]) [self restoreShareState:(CKShare *)record zone:zone];
    NSDictionary *assets = withAssets ? archive[@"assets"] : nil;
    for (NSString *key in assets) {
        id paths = assets[key];
        if ([paths isKindOfClass:[NSArray class]]) {
            NSMutableArray *list = [NSMutableArray array];
            for (id path in paths) {
                if ([path isKindOfClass:[NSString class]]) [list addObject:[[CKAsset alloc] initWithFileURL:[zone.directory URLByAppendingPathComponent:path]]];
            }
            [record setObject:list forKey:key];
        } else if ([paths isKindOfClass:[NSString class]]) {
            [record setObject:[[CKAsset alloc] initWithFileURL:[zone.directory URLByAppendingPathComponent:paths]] forKey:key];
        }
    }
    MCIMarkRecordClean(record);
    return record;
}

/// Copies an app-provided asset into the zone's Assets folder and returns its path relative to the zone.
- (NSString *)adoptAsset:(CKAsset *)asset forRecord:(NSString *)recordName key:(NSString *)key zone:(MCIZone *)zone {
    NSURL *source = asset.fileURL;
    if (!source) return nil;
    NSString *zonePath = zone.directory.path;
    if ([source.path hasPrefix:[zonePath stringByAppendingString:@"/Assets/"]]) {
        return [source.path substringFromIndex:zonePath.length + 1];   // already one of ours
    }
    NSString *relative = [NSString stringWithFormat:@"Assets/%@/%@.%@/%@", MCIEscapedPathComponent(recordName),
                          MCIEscapedPathComponent(key), [NSUUID UUID].UUIDString, source.lastPathComponent];
    NSURL *destination = [zone.directory URLByAppendingPathComponent:relative];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtURL:destination.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    NSError *error = nil;
    if (![fm copyItemAtURL:source toURL:destination error:&error]) {
        MCILog(@"CloudKit store: could not copy asset %@: %@", source.path, error);
        return nil;
    }
    return relative;
}

/// Archives `record` (assets pulled out into relative paths) and returns the blob to store.
- (NSData *)encodeRecord:(CKRecord *)record zone:(MCIZone *)zone {
    NSMutableDictionary *assets = [NSMutableDictionary dictionary];
    for (NSString *key in record.allKeys) {
        id value = record[key];
        if ([value isKindOfClass:[CKAsset class]]) {
            NSString *path = [self adoptAsset:value forRecord:record.recordID.recordName key:key zone:zone];
            if (path) assets[key] = path;
            [record setObject:nil forKey:key];
        } else if ([value isKindOfClass:[NSArray class]] && [value count] && [[value firstObject] isKindOfClass:[CKAsset class]]) {
            NSMutableArray *paths = [NSMutableArray array];
            for (CKAsset *asset in value) {
                NSString *path = [self adoptAsset:asset forRecord:record.recordID.recordName key:key zone:zone];
                if (path) [paths addObject:path];
            }
            assets[key] = paths;
            [record setObject:nil forKey:key];
        }
    }
    NSDictionary *archive = @{ @"record": record, @"assets": assets };
    return [NSKeyedArchiver archivedDataWithRootObject:archive requiringSecureCoding:YES error:NULL];
}

/// Deletes asset folders of `recordName` that the stored record no longer references.
- (void)pruneAssetsForRecord:(NSString *)recordName zone:(MCIZone *)zone keeping:(NSData *)blob {
    NSURL *folder = [[zone.directory URLByAppendingPathComponent:@"Assets" isDirectory:YES] URLByAppendingPathComponent:MCIEscapedPathComponent(recordName) isDirectory:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:folder.path]) return;
    NSDictionary *archive = blob ? [NSKeyedUnarchiver unarchivedObjectOfClasses:MCIArchiveClasses() fromData:blob error:NULL] : nil;
    NSMutableSet *live = [NSMutableSet set];
    for (id paths in [archive[@"assets"] allValues]) {
        for (NSString *path in ([paths isKindOfClass:[NSArray class]] ? paths : @[paths])) [live addObject:[zone.directory.path stringByAppendingPathComponent:path]];
    }
    for (NSURL *keyFolder in [fm contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil options:0 error:NULL]) {
        BOOL referenced = NO;
        for (NSString *path in live) if ([path hasPrefix:keyFolder.path]) { referenced = YES; break; }
        if (!referenced) [fm removeItemAtURL:keyFolder error:NULL];
    }
    if (!live.count) [fm removeItemAtURL:folder error:NULL];
}

#pragma mark Records

- (CKRecord *)fetchRecordID:(CKRecordID *)recordID desiredKeys:(NSArray<NSString *> *)keys error:(NSError **)error {
    @synchronized (self) {
        MCIZone *zone = [self zoneObjectForID:recordID.zoneID create:YES];
        if (!zone) {
            if (error) *error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
            return nil;
        }
        MCIEntry *entry = zone.entries[recordID.recordName];
        CKRecord *record = entry ? [self decodeEntry:entry zone:zone] : nil;
        if (!record) {
            if (error) *error = MCICKError(CKErrorUnknownItem, @"Record not found", nil);
            return nil;
        }
        MCIFilterRecordToKeys(record, keys);
        return record;
    }
}

#pragma mark Record history (for conflict ancestors)

/// How many previous versions of a record are kept so a conflict can name the version the client edited.
static const NSUInteger kMCIHistoryDepth = 8;

- (NSURL *)historyDirectoryForName:(NSString *)name zone:(MCIZone *)zone {
    return [[zone.directory URLByAppendingPathComponent:@"History" isDirectory:YES] URLByAppendingPathComponent:MCIEscapedPathComponent(name) isDirectory:YES];
}

- (NSURL *)historyFileForName:(NSString *)name etag:(NSString *)etag zone:(MCIZone *)zone {
    return [[self historyDirectoryForName:name zone:zone] URLByAppendingPathComponent:[MCIEscapedPathComponent(etag) stringByAppendingString:@".ckrecord"]];
}

/// Keeps `blob` (a version that is about to be replaced) under its change tag; drops the oldest beyond the depth.
- (void)saveHistoryBlob:(NSData *)blob etag:(NSString *)etag name:(NSString *)name zone:(MCIZone *)zone {
    if (!blob || !etag.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *directory = [self historyDirectoryForName:name zone:zone];
    [fm createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    [blob writeToURL:[self historyFileForName:name etag:etag zone:zone] options:NSDataWritingAtomic error:NULL];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:directory includingPropertiesForKeys:@[NSURLContentModificationDateKey] options:0 error:NULL];
    if (files.count <= kMCIHistoryDepth) return;
    files = [files sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *da = nil, *db = nil;
        [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:NULL];
        [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:NULL];
        return [db compare:da ?: [NSDate distantPast]];   // newest first
    }];
    for (NSUInteger i = kMCIHistoryDepth; i < files.count; i++) [fm removeItemAtURL:files[i] error:NULL];
}

/// The version of `name` the client's change tag identifies, if it is still in the history.
- (CKRecord *)ancestorOfName:(NSString *)name etag:(NSString *)etag zone:(MCIZone *)zone {
    if (!etag.length) return nil;
    NSData *blob = [NSData dataWithContentsOfURL:[self historyFileForName:name etag:etag zone:zone]];
    return blob ? [self decodeBlob:blob name:name zone:zone withAssets:NO] : nil;
}

- (NSError *)conflictErrorForServer:(CKRecord *)server client:(CKRecord *)client ancestor:(CKRecord *)ancestor {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (server) info[CKRecordChangedErrorServerRecordKey] = server;
    if (client) info[CKRecordChangedErrorClientRecordKey] = client;
    if (ancestor) info[CKRecordChangedErrorAncestorRecordKey] = ancestor;
    return MCICKError(CKErrorServerRecordChanged, @"Record to modify has a different change tag than the server record", info);
}

#pragma mark Server limits

/// CloudKit refuses a record whose fields (assets excluded) add up to more than 1 MB.
static const NSUInteger kMCIMaxRecordBytes = 1024 * 1024;

static NSUInteger MCIValueBytes(id value) {
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if ([value isKindOfClass:[NSData class]]) return [(NSData *)value length];
    if ([value isKindOfClass:[CKAsset class]]) return 0;
    if ([value isKindOfClass:[NSArray class]]) {
        NSUInteger total = 0;
        for (id element in value) total += MCIValueBytes(element);
        return total;
    }
    return 16;   // numbers, dates, locations, references: small and fixed
}

static NSUInteger MCIRecordPayloadBytes(CKRecord *record) {
    NSUInteger total = record.recordType.length + record.recordID.recordName.length;
    for (NSString *key in record.allKeys) {
        id value = record[key] ?: MCIEncryptedValue(record, key);
        total += key.length + MCIValueBytes(value);
    }
    return total;
}

/// Validates one save against current state. Returns nil when it may proceed.
- (NSError *)validateSave:(CKRecord *)incoming policy:(CKRecordSavePolicy)policy existing:(MCIEntry *)existing zone:(MCIZone *)zone {
    if (!zone) return MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
    if (![incoming isKindOfClass:[CKShare class]] && MCIRecordPayloadBytes(incoming) > kMCIMaxRecordBytes) {
        return MCICKError(CKErrorLimitExceeded, @"Record is larger than 1 MB (assets do not count; store big data as a CKAsset)", nil);
    }
    if (policy != CKRecordSaveIfServerRecordUnchanged) return nil;
    if (!existing) {
        // A record the client believes is on the server (it has a change tag) but is not => deleted elsewhere.
        return incoming.recordChangeTag ? MCICKError(CKErrorUnknownItem, @"Record was deleted on the server", nil) : nil;
    }
    CKRecord *server = [self decodeEntry:existing zone:zone];
    if (server && ![server.recordChangeTag isEqualToString:incoming.recordChangeTag ?: @""]) {
        CKRecord *ancestor = [self ancestorOfName:incoming.recordID.recordName etag:incoming.recordChangeTag zone:zone];
        return [self conflictErrorForServer:server client:incoming ancestor:ancestor];
    }
    return nil;
}

- (CKRecord *)applySave:(CKRecord *)incoming policy:(CKRecordSavePolicy)policy existing:(MCIEntry *)existing zone:(MCIZone *)zone {
    CKRecord *stored = existing ? [self decodeEntry:existing zone:zone] : nil;
    BOOL isNew = (stored == nil);
    NSData *replacedBlob = isNew ? nil : existing.blob;
    NSString *replacedTag = isNew ? nil : stored.recordChangeTag;
    if (isNew) stored = [[CKRecord alloc] initWithRecordType:incoming.recordType recordID:incoming.recordID];

    NSSet<NSString *> *incomingEncrypted = MCIEncryptedKeys(incoming, @selector(allKeys));
    NSSet<NSString *> *incomingEncryptedChanged = MCIEncryptedKeys(incoming, @selector(changedKeys));
    void (^setValue)(NSString *) = ^(NSString *key) {
        if ([incomingEncrypted containsObject:key]) MCISetEncryptedValue(stored, key, MCIEncryptedValue(incoming, key));
        else [stored setObject:incoming[key] forKey:key];
    };
    if (isNew || policy == CKRecordSaveAllKeys) {
        NSArray *incomingKeys = incoming.allKeys;
        NSSet *storedEncrypted = MCIEncryptedKeys(stored, @selector(allKeys));
        for (NSString *key in stored.allKeys) if (![incomingKeys containsObject:key]) MCIRemoveKey(stored, key, storedEncrypted);
        for (NSString *key in incomingKeys) setValue(key);
    } else {
        for (NSString *key in incoming.changedKeys) {
            if ([incomingEncryptedChanged containsObject:key] && ![incomingEncrypted containsObject:key]) {
                MCISetEncryptedValue(stored, key, nil);   // an encrypted value that was cleared
            } else {
                setValue(key);
            }
        }
    }
    if ([incoming respondsToSelector:@selector(parent)] && incoming.parent) stored.parent = incoming.parent;

    NSDate *now = [NSDate date];
    if (isNew) {
        MCISetIvar(stored, "_creationDate", now);
        MCISetIvar(stored, "_creatorUserRecordID", MCILocalUserRecordID());
    }
    MCISetIvar(stored, "_modificationDate", now);
    MCISetIvar(stored, "_lastModifiedUserRecordID", MCILocalUserRecordID());
    MCISetIvar(stored, "_etag", [[NSUUID UUID].UUIDString substringToIndex:8]);

    NSData *blob = [self encodeRecord:stored zone:zone];
    zone.counter += 1;
    MCIEntry *entry = existing ?: [MCIEntry new];
    entry.name = incoming.recordID.recordName;
    entry.type = incoming.recordType;
    entry.blob = blob;
    entry.serial = zone.counter;
    zone.entries[entry.name] = entry;
    // A re-created record no longer needs its deletion tombstone.
    for (NSMutableDictionary *tomb in [zone.tombstones copy]) if ([tomb[@"name"] isEqualToString:entry.name]) [zone.tombstones removeObject:tomb];

    [blob writeToURL:[self recordFileForName:entry.name inZone:zone] options:NSDataWritingAtomic error:NULL];
    [self saveHistoryBlob:replacedBlob etag:replacedTag name:entry.name zone:zone];
    [self pruneAssetsForRecord:entry.name zone:zone keeping:blob];
    return [self decodeEntry:entry zone:zone];
}

/// Replaces an entry's stored version (new serial, file on disk). The caller persists the zone.
- (void)writeEntry:(MCIEntry *)entry blob:(NSData *)blob zone:(MCIZone *)zone {
    zone.counter += 1;
    entry.blob = blob;
    entry.serial = zone.counter;
    zone.entries[entry.name] = entry;
    [blob writeToURL:[self recordFileForName:entry.name inZone:zone] options:NSDataWritingAtomic error:NULL];
}

- (void)removeEntry:(MCIEntry *)entry fromZone:(MCIZone *)zone {
    [self willRemoveEntry:entry zone:zone];
    // The tombstone remembers the record's parent, so the shared database can tell whether the deletion concerns it.
    NSString *parentName = [self decodeBlob:entry.blob name:entry.name zone:zone withAssets:NO].parent.recordID.recordName;
    [zone.entries removeObjectForKey:entry.name];
    [[NSFileManager defaultManager] removeItemAtURL:[self recordFileForName:entry.name inZone:zone] error:NULL];
    [[NSFileManager defaultManager] removeItemAtURL:[self historyDirectoryForName:entry.name zone:zone] error:NULL];
    [self pruneAssetsForRecord:entry.name zone:zone keeping:nil];
    zone.counter += 1;
    NSMutableDictionary *tombstone = [@{ @"name": entry.name, @"type": entry.type, @"serial": @(zone.counter) } mutableCopy];
    if (parentName.length) tombstone[@"parent"] = parentName;
    [zone.tombstones addObject:tombstone];
}

/// Records that point at `recordName` with a delete-self reference die with it (transitively).
- (void)collectCascadeVictimsOf:(NSString *)recordName zone:(MCIZone *)zone into:(NSMutableArray<MCIEntry *> *)victims {
    for (MCIEntry *entry in zone.entries.allValues) {
        if ([victims containsObject:entry]) continue;
        CKRecord *record = [self decodeEntry:entry zone:zone];
        BOOL dependent = NO;
        for (NSString *key in record.allKeys) {
            id value = record[key];
            if (!value) continue;   // encrypted values are not readable through the plain subscript (and cannot hold references)
            NSArray *refs = [value isKindOfClass:[NSArray class]] ? value : @[value];
            for (id ref in refs) {
                if ([ref isKindOfClass:[CKReference class]] && [(CKReference *)ref referenceAction] == CKReferenceActionDeleteSelf &&
                    [[(CKReference *)ref recordID].recordName isEqualToString:recordName]) dependent = YES;
            }
        }
        if (dependent) {
            [victims addObject:entry];
            [self collectCascadeVictimsOf:entry.name zone:zone into:victims];
        }
    }
}

- (MCIModifyResult *)saveRecords:(NSArray<CKRecord *> *)toSave deleteIDs:(NSArray<CKRecordID *> *)toDelete
                          policy:(CKRecordSavePolicy)policy atomic:(BOOL)atomic {
    MCIModifyResult *result = [MCIModifyResult new];
    @synchronized (self) {
        NSMutableDictionary<CKRecordID *, NSError *> *failures = [NSMutableDictionary dictionary];
        NSMutableSet<MCIZone *> *touched = [NSMutableSet set];

        // Phase 1: validate everything without side effects.
        for (CKRecord *record in toSave) {
            MCIZone *zone = [self zoneObjectForID:record.recordID.zoneID create:YES];
            if (_scope == CKDatabaseScopeShared) {
                failures[record.recordID] = MCICKError(CKErrorPermissionFailure, @"The shared database is read-only here", nil);
                continue;
            }
            NSError *error = [self validateSave:record policy:policy existing:zone.entries[record.recordID.recordName] zone:zone];
            if (!error && [record isKindOfClass:[CKShare class]]) error = [self validateShareSave:(CKShare *)record batch:toSave zone:zone];
            if (error) failures[record.recordID] = error;
        }
        BOOL abortAll = atomic && failures.count > 0;
        if (abortAll) {
            for (CKRecord *record in toSave) {
                if (!failures[record.recordID]) failures[record.recordID] = MCICKError(CKErrorBatchRequestFailed, @"Atomic failure", nil);
            }
        }

        // Phase 2: apply. Shares go last: their root record (possibly saved in the same batch) must exist.
        if (!abortAll) {
            NSMutableArray<CKShare *> *shares = [NSMutableArray array];
            for (CKRecord *record in toSave) {
                if (failures[record.recordID]) continue;
                if ([record isKindOfClass:[CKShare class]]) { [shares addObject:(CKShare *)record]; continue; }
                MCIZone *zone = [self zoneObjectForID:record.recordID.zoneID create:YES];
                CKRecord *saved = [self applySave:record policy:policy existing:zone.entries[record.recordID.recordName] zone:zone];
                [touched addObject:zone];
                if (saved) [result.saved addObject:saved];
                else failures[record.recordID] = MCICKError(CKErrorInternalError, @"Could not persist record", nil);
            }
            for (CKShare *share in shares) {
                MCIZone *zone = [self zoneObjectForID:share.recordID.zoneID create:YES];
                CKRecordID *rootID = MCIGet(share, "rootRecordID");
                CKRecord *saved = [self applyShareSave:share existing:zone.entries[share.recordID.recordName] zone:zone];
                [touched addObject:zone];
                if (!saved) { failures[share.recordID] = MCICKError(CKErrorInternalError, @"Could not persist share", nil); continue; }
                [result.saved addObject:saved];
                // The root now carries the share reference (and a new change tag): hand back that version.
                for (NSUInteger i = 0; rootID && i < result.saved.count; i++) {
                    if ([result.saved[i].recordID isEqual:rootID]) {
                        CKRecord *root = [self decodeEntry:zone.entries[rootID.recordName] zone:zone];
                        if (root) result.saved[i] = root;
                    }
                }
            }
        }
        [result.saveErrors addEntriesFromDictionary:failures];

        for (CKRecordID *recordID in toDelete) {
            if (abortAll) {
                result.deleteErrors[recordID] = MCICKError(CKErrorBatchRequestFailed, @"Atomic failure", nil);
                continue;
            }
            MCIZone *zone = [self zoneObjectForID:recordID.zoneID create:YES];
            if (!zone) {
                result.deleteErrors[recordID] = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
                continue;
            }
            MCIEntry *entry = zone.entries[recordID.recordName];
            if (entry) {
                NSMutableArray<MCIEntry *> *victims = [NSMutableArray arrayWithObject:entry];
                [self collectCascadeVictimsOf:entry.name zone:zone into:victims];
                for (MCIEntry *victim in victims) {
                    BOOL isShare = [victim.type isEqualToString:MCIShareRecordType];
                    [self removeEntry:victim fromZone:zone];
                    if (isShare) [self shareEntryDeleted:victim zone:zone];
                    else [self rootRecordDeleted:victim.name zone:zone];
                }
                [touched addObject:zone];
            }
            [result.deleted addObject:recordID];   // deleting something already gone succeeds, like the server
        }

        if (touched.count) {
            _counter += 1;
            for (MCIZone *zone in touched) {
                zone.databaseSerial = _counter;
                [self persistZone:zone];
            }
            [self persistDatabase];
        }
    }
    return result;
}

#pragma mark Queries

- (NSMutableDictionary *)attributesForRecord:(CKRecord *)record {
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    attrs[@"recordID"] = record.recordID;
    attrs[@"recordName"] = record.recordID.recordName;
    attrs[@"recordType"] = record.recordType;
    if (record.creationDate) attrs[@"creationDate"] = record.creationDate;
    if (record.modificationDate) attrs[@"modificationDate"] = record.modificationDate;
    if (record.creatorUserRecordID) attrs[@"creatorUserRecordID"] = record.creatorUserRecordID;
    if (record.lastModifiedUserRecordID) attrs[@"lastModifiedUserRecordID"] = record.lastModifiedUserRecordID;
    for (NSString *key in record.allKeys) {
        id value = record[key];
        if (value) attrs[key] = value;   // encrypted fields are not queryable, like on the server
    }
    return attrs;
}

- (NSArray<CKRecord *> *)recordsMatchingQuery:(CKQuery *)query inZoneID:(CKRecordZoneID *)zoneID error:(NSError **)error {
    @synchronized (self) {
        NSMutableArray<MCIZone *> *zones = [NSMutableArray array];
        if (zoneID) {
            MCIZone *zone = [self zoneObjectForID:zoneID create:YES];
            if (!zone) {
                if (error) *error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
                return nil;
            }
            [zones addObject:zone];
        } else if (_scope == CKDatabaseScopePublic) {
            MCIZone *zone = [self zoneObjectForID:[CKRecordZone defaultRecordZone].zoneID create:YES];
            if (zone) [zones addObject:zone];
        } else {
            [self zoneObjectForID:[CKRecordZone defaultRecordZone].zoneID create:YES];
            [zones addObjectsFromArray:_zones.allValues];
        }

        // CKQuery keeps its predicate in a secure-coded form that refuses to evaluate until it is re-enabled (it is
        // the app's own predicate, so this opens nothing up), and uses server-side features NSPredicate lacks.
        NSPredicate *predicate = MCIPreparePredicate(query.predicate ?: [NSPredicate predicateWithValue:YES]);
        [predicate allowEvaluation];
        NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
        for (MCIZone *zone in zones) {
            NSArray<MCIEntry *> *entries = [zone.entries.allValues sortedArrayUsingComparator:^NSComparisonResult(MCIEntry *a, MCIEntry *b) {
                return a.serial < b.serial ? NSOrderedAscending : (a.serial > b.serial ? NSOrderedDescending : NSOrderedSame);
            }];
            for (MCIEntry *entry in entries) {
                if (![entry.type isEqualToString:query.recordType]) continue;
                CKRecord *record = [self decodeEntry:entry zone:zone];
                if (!record) continue;
                NSMutableDictionary *attrs = [self attributesForRecord:record];
                BOOL matches = NO;
                @try {
                    matches = [predicate evaluateWithObject:attrs];
                } @catch (NSException *exception) {
                    if (error) *error = MCICKError(CKErrorInvalidArguments, [NSString stringWithFormat:@"Unsupported query predicate: %@", exception.reason], nil);
                    return nil;
                }
                if (matches) {
                    attrs[@"__record"] = record;
                    [hits addObject:attrs];
                }
            }
        }
        if (query.sortDescriptors.count) {
            NSArray<NSSortDescriptor *> *descriptors = query.sortDescriptors;
            @try {
                hits = [[hits sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    for (NSSortDescriptor *descriptor in descriptors) {
                        NSComparisonResult result = MCICompareHits(descriptor, a, b);
                        if (result != NSOrderedSame) return result;
                    }
                    return NSOrderedSame;
                }] mutableCopy];
            } @catch (NSException *exception) {
                MCILog(@"CloudKit store: could not apply sort descriptors: %@", exception.reason);
            }
        }
        NSMutableArray *records = [NSMutableArray arrayWithCapacity:hits.count];
        for (NSDictionary *hit in hits) [records addObject:hit[@"__record"]];
        return records;
    }
}

#pragma mark Change tracking

- (MCIRecordChanges *)changesInZoneID:(CKRecordZoneID *)zoneID since:(CKServerChangeToken *)token limit:(NSUInteger)limit
                          desiredKeys:(NSArray<NSString *> *)keys error:(NSError **)error {
    @synchronized (self) {
        MCIZone *zone = [self zoneObjectForID:zoneID create:YES];
        if (!zone) {
            if (error) *error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
            return nil;
        }
        int64_t since = 0;
        if (token) {
            since = MCITokenSerial(token);
            if (since < 0 || since > zone.counter) {
                if (error) *error = MCICKError(CKErrorChangeTokenExpired, @"The change token is not valid for this zone", nil);
                return nil;
            }
        }
        // Gather everything newer than the token as (serial, kind, payload), oldest first.
        NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
        for (MCIEntry *entry in zone.entries.allValues) if (entry.serial > since) [events addObject:@{ @"serial": @(entry.serial), @"entry": entry }];
        for (NSDictionary *tomb in zone.tombstones) if ([tomb[@"serial"] longLongValue] > since) [events addObject:@{ @"serial": tomb[@"serial"], @"tomb": tomb }];
        [events sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"serial"] compare:b[@"serial"]]; }];

        MCIRecordChanges *changes = [MCIRecordChanges new];
        int64_t lastSerial = since;
        NSUInteger taken = 0;
        for (NSDictionary *event in events) {
            if (limit > 0 && taken >= limit) { changes.moreComing = YES; break; }
            if (event[@"entry"]) {
                CKRecord *record = [self decodeEntry:event[@"entry"] zone:zone];
                if (record) { MCIFilterRecordToKeys(record, keys); [changes.changed addObject:record]; }
            } else {
                NSDictionary *tomb = event[@"tomb"];
                CKRecordID *recordID = [[CKRecordID alloc] initWithRecordName:tomb[@"name"] zoneID:zoneID];
                [changes.deleted addObject:@{ @"id": recordID, @"type": tomb[@"type"] }];
            }
            lastSerial = [event[@"serial"] longLongValue];
            taken++;
        }
        changes.token = MCIMakeToken(changes.moreComing ? lastSerial : zone.counter);
        return changes;
    }
}

- (MCIDatabaseChanges *)databaseChangesSince:(CKServerChangeToken *)token limit:(NSUInteger)limit error:(NSError **)error {
    @synchronized (self) {
        int64_t since = 0;
        if (token) {
            since = MCITokenSerial(token);
            if (since < 0 || since > _counter) {
                if (error) *error = MCICKError(CKErrorChangeTokenExpired, @"The change token is not valid for this database", nil);
                return nil;
            }
        }
        NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
        for (MCIZone *zone in _zones.allValues) {
            if (MCIIsDefaultZone(zone.zoneID)) continue;   // the default zone is never reported in database changes
            if (zone.databaseSerial > since) [events addObject:@{ @"serial": @(zone.databaseSerial), @"changed": zone.zoneID }];
        }
        for (NSDictionary *tomb in _deletedZones) {
            if ([tomb[@"serial"] longLongValue] > since) {
                CKRecordZoneID *zoneID = [[CKRecordZoneID alloc] initWithZoneName:tomb[@"zoneName"] ownerName:tomb[@"ownerName"]];
                [events addObject:@{ @"serial": tomb[@"serial"], @"deleted": zoneID }];
            }
        }
        [events sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"serial"] compare:b[@"serial"]]; }];

        MCIDatabaseChanges *changes = [MCIDatabaseChanges new];
        int64_t lastSerial = since;
        NSUInteger taken = 0;
        for (NSDictionary *event in events) {
            if (limit > 0 && taken >= limit) { changes.moreComing = YES; break; }
            if (event[@"changed"]) [changes.changedZones addObject:event[@"changed"]];
            else [changes.deletedZones addObject:event[@"deleted"]];
            lastSerial = [event[@"serial"] longLongValue];
            taken++;
        }
        changes.token = MCIMakeToken(changes.moreComing ? lastSerial : _counter);
        return changes;
    }
}

#pragma mark Subscriptions

- (CKSubscription *)decodeSubscription:(NSData *)data {
    return [NSKeyedUnarchiver unarchivedObjectOfClass:[CKSubscription class] fromData:data error:NULL];
}

- (NSArray<CKSubscription *> *)allSubscriptions {
    @synchronized (self) {
        NSMutableArray *subs = [NSMutableArray array];
        for (NSData *data in _subscriptions.allValues) {
            CKSubscription *sub = [self decodeSubscription:data];
            if (sub) [subs addObject:sub];
        }
        return subs;
    }
}

- (CKSubscription *)subscriptionForID:(NSString *)subscriptionID {
    @synchronized (self) {
        NSData *data = _subscriptions[subscriptionID];
        return data ? [self decodeSubscription:data] : nil;
    }
}

- (CKSubscription *)saveSubscription:(CKSubscription *)subscription {
    @synchronized (self) {
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:subscription requiringSecureCoding:YES error:NULL];
        if (data) {
            _subscriptions[subscription.subscriptionID] = data;
            [self persistSubscriptions];
        }
        return subscription;
    }
}

- (BOOL)deleteSubscriptionID:(NSString *)subscriptionID {
    @synchronized (self) {
        if (!_subscriptions[subscriptionID]) return NO;
        [_subscriptions removeObjectForKey:subscriptionID];
        [self persistSubscriptions];
        return YES;
    }
}

@end

#pragma mark - MCICloudStore

@implementation MCICloudStore {
    NSMutableDictionary<NSNumber *, MCIDatabaseStore *> *_databases;
}

static NSMutableDictionary<NSString *, MCICloudStore *> *MCIStores(void) {
    static NSMutableDictionary *stores;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ stores = [NSMutableDictionary dictionary]; });
    return stores;
}

+ (void)resetForTesting {
    @synchronized (MCIStores()) { [MCIStores() removeAllObjects]; }
}

+ (instancetype)storeForContainerIdentifier:(NSString *)identifier {
    NSMutableDictionary<NSString *, MCICloudStore *> *stores = MCIStores();
    NSString *resolved = identifier.length ? identifier : MCIDefaultContainerIdentifier();
    @synchronized (stores) {
        MCICloudStore *store = stores[resolved];
        if (!store) {
            store = [[MCICloudStore alloc] initWithContainerIdentifier:resolved];
            stores[resolved] = store;
        }
        return store;
    }
}

- (instancetype)initWithContainerIdentifier:(NSString *)identifier {
    if ((self = [super init])) {
        _containerIdentifier = [identifier copy];
        _databases = [NSMutableDictionary dictionary];
    }
    return self;
}

- (MCIDatabaseStore *)databaseForScope:(CKDatabaseScope)scope {
    @synchronized (self) {
        MCIDatabaseStore *database = _databases[@(scope)];
        if (!database) {
            NSString *name = scope == CKDatabaseScopePublic ? @"public" : (scope == CKDatabaseScopeShared ? @"shared" : @"private");
            NSURL *directory = [[[MCISubdirectoryURL(@"CloudKit", YES) URLByAppendingPathComponent:MCIEscapedPathComponent(_containerIdentifier) isDirectory:YES]
                                 URLByAppendingPathComponent:name isDirectory:YES] absoluteURL];
            if (scope == CKDatabaseScopeShared) {
                database = [[MCISharedDatabaseStore alloc] initWithPrivateStore:[self databaseForScope:CKDatabaseScopePrivate] directory:directory];
            } else {
                database = [[MCIDatabaseStore alloc] initWithScope:scope directory:directory];
            }
            _databases[@(scope)] = database;
        }
        return database;
    }
}

@end
