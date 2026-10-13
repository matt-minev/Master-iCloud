//
//  MCISharedDatabaseStore.m
//  MasteriCloud
//
//  The shared database: what an iCloud user sees of other people's data once they accept a share. With a single
//  local user the "other person" is the same user, so accepting is a loopback: the shared database is a view onto
//  the private database, restricted to what the accepted shares cover, with
//
//    - the zones shown under the owner's user name (as in the real shared database), not "__defaultOwner__"
//    - a record-level share covering its root record and everything below it (the `parent` hierarchy),
//      a zone-wide share covering the whole zone
//    - the participant's permission enforced on writes (read-only, read-write), and no records outside the hierarchy
//    - leaving a share (deleting the zone, or the share record) removing the participant and the records from view
//    - the change feeds reporting what appeared, changed, disappeared, or was revoked
//

#import "MCICloudStoreInternal.h"
#import "MCISharing.h"
#import <objc/message.h>

#pragma mark - Translating between the private and the shared view

/// Replaces every user-owned zone ID found while decoding with its twin in the other view.
@interface MCIZoneOwnerTranslation : NSObject <NSKeyedUnarchiverDelegate>
- (instancetype)initToShared:(BOOL)toShared;
@end

@implementation MCIZoneOwnerTranslation {
    BOOL _toShared;
}
- (instancetype)initToShared:(BOOL)toShared {
    if ((self = [super init])) _toShared = toShared;
    return self;
}
- (id)unarchiver:(NSKeyedUnarchiver *)unarchiver didDecodeObject:(id)object {
    if (![object isKindOfClass:[CKRecordZoneID class]]) return object;
    return _toShared ? MCIZoneIDToShared(object) : MCIZoneIDToPrivate(object);
}
@end

CKRecordZoneID *MCIZoneIDToShared(CKRecordZoneID *zoneID) {
    if (MCIIsDefaultZone(zoneID) || ![zoneID.ownerName isEqualToString:CKCurrentUserDefaultName]) return zoneID;
    return [[CKRecordZoneID alloc] initWithZoneName:zoneID.zoneName ownerName:MCILocalUserName];
}

CKRecordZoneID *MCIZoneIDToPrivate(CKRecordZoneID *zoneID) {
    if (MCIIsDefaultZone(zoneID) || ![zoneID.ownerName isEqualToString:MCILocalUserName]) return zoneID;
    return [[CKRecordZoneID alloc] initWithZoneName:zoneID.zoneName ownerName:CKCurrentUserDefaultName];
}

CKRecordID *MCIRecordIDToShared(CKRecordID *recordID) {
    CKRecordZoneID *zoneID = MCIZoneIDToShared(recordID.zoneID);
    return zoneID == recordID.zoneID ? recordID : [[CKRecordID alloc] initWithRecordName:recordID.recordName zoneID:zoneID];
}

CKRecordID *MCIRecordIDToPrivate(CKRecordID *recordID) {
    CKRecordZoneID *zoneID = MCIZoneIDToPrivate(recordID.zoneID);
    return zoneID == recordID.zoneID ? recordID : [[CKRecordID alloc] initWithRecordName:recordID.recordName zoneID:zoneID];
}

/// A copy of `object` (a record, zone or ID) with all zone IDs translated, made through a keyed-archive round trip
/// so that every nested reference (parent, share, reference fields) is covered.
static id MCITranslateObject(id object, BOOL toShared) {
    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:YES error:&error];
    NSKeyedUnarchiver *unarchiver = data ? [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:&error] : nil;
    if (!unarchiver) {
        MCILog(@"CloudKit shared database: could not translate %@ (%@)", [object class], error);
        return nil;
    }
    unarchiver.requiresSecureCoding = YES;
    MCIZoneOwnerTranslation *translation __attribute__((objc_precise_lifetime)) = [[MCIZoneOwnerTranslation alloc] initToShared:toShared];
    unarchiver.delegate = translation;   // not retained by the unarchiver
    NSSet *classes = [NSSet setWithObjects:[CKRecord class], [CKRecordZone class], [CKRecordID class], [CKRecordZoneID class], nil];
    id result = [unarchiver decodeObjectOfClasses:classes forKey:NSKeyedArchiveRootObjectKey];
    [unarchiver finishDecoding];
    return result;
}

CKRecord *MCIRecordToShared(CKRecord *record) {
    CKRecord *translated = MCITranslateObject(record, YES);
    if (!translated) return nil;
    if ([record isKindOfClass:[CKShare class]]) {   // the root ID is not part of a share's archive
        CKRecordID *root = MCIGet(record, "rootRecordID");
        if (root) MCISetIvar(translated, "_rootRecordID", MCIRecordIDToShared(root));
    }
    MCIMarkRecordClean(translated);
    return translated;
}

CKRecord *MCIRecordToPrivate(CKRecord *record) {
    CKRecord *translated = MCITranslateObject(record, NO);
    if (!translated) return record;
    if ([record isKindOfClass:[CKShare class]]) {
        CKRecordID *root = MCIGet(record, "rootRecordID");
        if (root) MCISetIvar(translated, "_rootRecordID", MCIRecordIDToPrivate(root));
    }
    return translated;   // changed keys and change tag travel with it
}

static NSError *MCITranslateError(NSError *error, BOOL toShared) {
    if (![error.domain isEqualToString:CKErrorDomain] || error.code != CKErrorServerRecordChanged) return error;
    NSMutableDictionary *info = [error.userInfo mutableCopy];
    for (NSString *key in @[CKRecordChangedErrorServerRecordKey, CKRecordChangedErrorClientRecordKey, CKRecordChangedErrorAncestorRecordKey]) {
        CKRecord *record = info[key];
        if (record) info[key] = (toShared ? MCIRecordToShared(record) : MCIRecordToPrivate(record)) ?: record;
    }
    return [NSError errorWithDomain:error.domain code:error.code userInfo:info];
}

NSError *MCIErrorToShared(NSError *error) { return MCITranslateError(error, YES); }
NSError *MCIErrorToPrivate(NSError *error) { return MCITranslateError(error, NO); }

#pragma mark - What the accepted shares cover

@interface MCIVisibility : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *permissions;   // record name -> permission
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *types;          // record name -> record type
@property (nonatomic, strong) NSMutableSet<NSString *> *roots;                              // roots of record-level shares
@property (nonatomic, strong) NSMutableSet<NSString *> *shareNames;                         // the CKShare records themselves
@property (nonatomic) NSInteger zoneWidePermission;                                         // an accepted zone-wide share, if any
@end

@implementation MCIVisibility
- (instancetype)init {
    if ((self = [super init])) {
        _permissions = [NSMutableDictionary dictionary];
        _types = [NSMutableDictionary dictionary];
        _roots = [NSMutableSet set];
        _shareNames = [NSMutableSet set];
    }
    return self;
}
- (NSInteger)permissionForName:(NSString *)name { return self.permissions[name].integerValue; }
- (BOOL)isEmpty { return self.permissions.count == 0 && self.zoneWidePermission == 0; }
- (void)raise:(NSString *)name to:(NSInteger)permission type:(NSString *)type {
    if (permission > [self permissionForName:name]) self.permissions[name] = @(permission);
    if (type) self.types[name] = type;
}
@end

/// The private zone behind a zone ID the app passed to the shared database; nil for IDs that only make sense in the
/// private database (the shared database knows zones by their owner's name).
static CKRecordZoneID *MCISharedZoneToPrivate(CKRecordZoneID *zoneID) {
    if (!MCIIsDefaultZone(zoneID) && [zoneID.ownerName isEqualToString:CKCurrentUserDefaultName]) return nil;
    return MCIZoneIDToPrivate(zoneID);
}

static CKRecordZoneID *MCIZoneIDOfShareInfo(NSDictionary *info) {
    return [[CKRecordZoneID alloc] initWithZoneName:info[@"zone"] ownerName:info[@"owner"]];
}

#pragma mark - The store

@implementation MCISharedDatabaseStore {
    MCIDatabaseStore *_private;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_accepted;   // token -> {participantID, serial}
    NSMutableArray<NSMutableDictionary *> *_departures;                  // {zoneName, serial, whole | zoneSerial + names}
}

- (instancetype)initWithPrivateStore:(MCIDatabaseStore *)privateStore directory:(NSURL *)directory {
    if ((self = [super initWithScope:CKDatabaseScopeShared directory:directory])) {
        _private = privateStore;
        NSDictionary *saved = MCIReadPlist([self acceptedURL]);
        _accepted = [NSMutableDictionary dictionary];
        for (NSString *token in saved[@"accepted"]) _accepted[token] = [saved[@"accepted"][token] mutableCopy];
        _departures = [NSMutableArray array];
        for (NSDictionary *departure in saved[@"departures"]) [_departures addObject:[departure mutableCopy]];
        privateStore->_shareObserver = self;
    }
    return self;
}

- (NSURL *)acceptedURL { return [_directory URLByAppendingPathComponent:@"accepted.plist"]; }

- (void)persistAccepted {
    MCIWritePlist(@{ @"accepted": _accepted, @"departures": _departures }, [self acceptedURL]);
}

- (int64_t)bumpDatabaseSerial {
    _private->_counter += 1;
    [_private persistDatabase];
    return _private->_counter;
}

#pragma mark Accepted shares

- (NSArray<NSString *> *)liveTokens {
    NSMutableArray *tokens = [NSMutableArray array];
    for (NSString *token in _accepted) if ([_private shareInfoForToken:token]) [tokens addObject:token];
    return tokens;
}

- (NSArray<NSString *> *)liveTokensInZone:(CKRecordZoneID *)privateZoneID {
    NSMutableArray *tokens = [NSMutableArray array];
    for (NSString *token in [self liveTokens]) {
        if ([MCIZoneIDOfShareInfo([_private shareInfoForToken:token]) isEqual:privateZoneID]) [tokens addObject:token];
    }
    return tokens;
}

/// The private zones that at least one accepted share lives in.
- (NSArray<MCIZone *> *)sharedZones {
    NSMutableArray *zones = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *token in [self liveTokens]) {
        CKRecordZoneID *zoneID = MCIZoneIDOfShareInfo([_private shareInfoForToken:token]);
        if ([seen containsObject:zoneID]) continue;
        [seen addObject:zoneID];
        MCIZone *zone = [_private zoneObjectForID:zoneID create:NO];
        if (zone) [zones addObject:zone];
    }
    return zones;
}

- (CKShareParticipant *)participantWithID:(NSString *)participantID inShare:(CKShare *)share {
    for (CKShareParticipant *participant in share.participants) {
        if ([MCIParticipantID(participant) isEqualToString:participantID]) return participant;
    }
    return nil;
}

- (NSInteger)permissionOfToken:(NSString *)token share:(CKShare *)share {
    CKShareParticipant *participant = [self participantWithID:_accepted[token][@"participantID"] inShare:share];
    if (!participant || participant.acceptanceStatus == (CKShareParticipantAcceptanceStatus)MCIParticipantStatusRemoved) return MCIParticipantPermissionNone;
    return participant.permission;
}

/// What `tokens` (shares in private zone `zone`) let the participant see, and with which permission.
- (MCIVisibility *)visibilityForTokens:(NSArray<NSString *> *)tokens inZone:(MCIZone *)zone {
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *children = [NSMutableDictionary dictionary];
    for (MCIEntry *entry in zone.entries.allValues) {
        if ([entry.type isEqualToString:MCIShareRecordType]) continue;
        NSString *parent = [_private decodeBlob:entry.blob name:entry.name zone:zone withAssets:NO].parent.recordID.recordName;
        if (!parent) continue;
        if (!children[parent]) children[parent] = [NSMutableArray array];
        [children[parent] addObject:entry.name];
    }
    MCIVisibility *visibility = [MCIVisibility new];
    for (NSString *token in tokens) {
        NSDictionary *info = [_private shareInfoForToken:token];
        if (!info || ![MCIZoneIDOfShareInfo(info) isEqual:zone.zoneID]) continue;
        CKShare *share = [_private shareWithToken:token zone:NULL];
        NSInteger permission = share ? [self permissionOfToken:token share:share] : 0;
        if (permission < MCIParticipantPermissionReadOnly) continue;

        NSString *shareName = info[@"share"], *root = info[@"root"];
        [visibility.shareNames addObject:shareName];
        [visibility raise:shareName to:MCIParticipantPermissionReadOnly type:MCIShareRecordType];
        if (!root.length) {   // zone-wide
            visibility.zoneWidePermission = MAX(visibility.zoneWidePermission, permission);
            for (MCIEntry *entry in zone.entries.allValues) {
                if (![entry.type isEqualToString:MCIShareRecordType]) [visibility raise:entry.name to:permission type:entry.type];
            }
            continue;
        }
        [visibility.roots addObject:root];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSMutableSet *reached = [NSMutableSet set];
        while (queue.count) {
            NSString *name = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if ([reached containsObject:name]) continue;
            [reached addObject:name];
            MCIEntry *entry = zone.entries[name];
            if (entry) [visibility raise:name to:permission type:entry.type];
            [queue addObjectsFromArray:children[name] ?: @[]];
        }
    }
    return visibility;
}

- (MCIVisibility *)visibilityInZone:(MCIZone *)zone {
    return [self visibilityForTokens:[self liveTokensInZone:zone.zoneID] inZone:zone];
}

/// The shared view of a record that comes out of the private database.
- (CKRecord *)sharedViewOfRecord:(CKRecord *)record {
    CKRecord *translated = MCIRecordToShared(record);
    if ([translated isKindOfClass:[CKShare class]]) {
        NSString *token = [_private tokenForShareName:record.recordID.recordName zone:record.recordID.zoneID];
        [self applyViewer:_accepted[token][@"participantID"] toShare:(CKShare *)translated];
    }
    return translated;
}

/// Only the participant looking at the share is "the current user" in it.
- (void)applyViewer:(NSString *)participantID toShare:(CKShare *)share {
    for (CKShareParticipant *participant in share.participants) {
        MCISendBool(participant, "setIsCurrentUser:", participantID && [MCIParticipantID(participant) isEqualToString:participantID]);
    }
}

- (CKShare *)shareForToken:(NSString *)token viewer:(NSString *)participantID {
    CKShare *share = [_private shareWithToken:token zone:NULL];
    CKShare *translated = share ? (CKShare *)MCIRecordToShared(share) : nil;
    if (translated) [self applyViewer:participantID toShare:translated];
    return translated;
}

#pragma mark Share metadata and accepting

/// Who accepting would make the user: a participant still waiting to accept, else the public user of a share
/// with public access, else (nothing else to be) the owner.
- (CKShareParticipant *)participantAcceptingShare:(CKShare *)share {
    for (CKShareParticipant *participant in share.participants) {
        if (participant.role == (CKShareParticipantRole)MCIParticipantRolePrivateUser &&
            participant.acceptanceStatus == (CKShareParticipantAcceptanceStatus)MCIParticipantStatusPending) return participant;
    }
    return nil;
}

- (CKShareMetadata *)metadataForShareURL:(NSURL *)url containerIdentifier:(NSString *)containerIdentifier
                         fetchRootRecord:(BOOL)fetchRootRecord desiredKeys:(NSArray<NSString *> *)desiredKeys error:(NSError **)error {
    NSString *token = MCITokenOfShareURL(url);
    @synchronized (_private) {
        NSDictionary *info = token ? [_private shareInfoForToken:token] : nil;
        MCIZone *privateZone = nil;
        CKShare *share = info ? [_private shareWithToken:token zone:&privateZone] : nil;
        if (!share) {
            if (error) *error = MCICKError(CKErrorUnknownItem, [NSString stringWithFormat:@"There is no share at %@", url], nil);
            return nil;
        }
        CKShareParticipant *owner = nil, *participant = nil;
        for (CKShareParticipant *candidate in share.participants) {
            if (candidate.role == (CKShareParticipantRole)MCIParticipantRoleOwner) owner = candidate;
        }
        NSString *acceptedID = _accepted[token][@"participantID"];
        participant = acceptedID ? [self participantWithID:acceptedID inShare:share] : [self participantAcceptingShare:share];

        NSInteger role, permission, status;
        if (participant) {
            role = participant.role; permission = participant.permission; status = participant.acceptanceStatus;
        } else if (share.publicPermission != CKShareParticipantPermissionNone) {
            role = MCIParticipantRolePublicUser; permission = share.publicPermission; status = MCIParticipantStatusPending;
        } else {
            role = MCIParticipantRoleOwner; permission = MCIParticipantPermissionReadWrite; status = MCIParticipantStatusAccepted;
            participant = owner;
        }

        CKShare *shareForViewer = [self shareForToken:token viewer:MCIParticipantID(participant)];
        CKShareMetadata *metadata = MCINewShareMetadata(shareForViewer, containerIdentifier);
        if (!metadata) {
            if (error) *error = MCICKError(CKErrorInternalError, @"Share metadata is not available on this iOS version", nil);
            return nil;
        }
        MCISend(metadata, "setOwnerIdentity:", owner.userIdentity);
        MCISendInteger(metadata, "setParticipantRole:", role);
        MCISendInteger(metadata, "setParticipantStatus:", status);
        MCISendInteger(metadata, "setParticipantPermission:", permission);
        CKShareParticipant *calling = participant ? [self participantWithID:MCIParticipantID(participant) inShare:shareForViewer] : nil;
        if (calling) MCISend(metadata, "setCallingParticipant:", calling);
        NSString *rootName = info[@"root"];
        if (rootName.length) {
            CKRecordID *rootID = [[CKRecordID alloc] initWithRecordName:rootName zoneID:privateZone.zoneID];
            MCISend(metadata, "setHierarchicalRootRecordID:", MCIRecordIDToShared(rootID));
            MCISend(metadata, "setRootRecordType:", privateZone.entries[rootName].type);
            if (fetchRootRecord) {
                CKRecord *root = [_private fetchRecordID:rootID desiredKeys:desiredKeys error:NULL];
                if (root) MCISend(metadata, "setRootRecord:", MCIRecordToShared(root));
            }
        }
        return metadata;
    }
}

- (CKShare *)acceptShareForMetadata:(CKShareMetadata *)metadata error:(NSError **)error {
    NSURL *url = metadata.share.URL ?: MCIGet(metadata, "invitationURL");
    NSString *token = url ? MCITokenOfShareURL(url) : nil;
    @synchronized (_private) {
        NSDictionary *info = token ? [_private shareInfoForToken:token] : nil;
        if (!info) {
            if (error) *error = MCICKError(CKErrorUnknownItem, @"The share no longer exists", nil);
            return nil;
        }
        if (!_accepted[token]) {
            CKShare *share = [_private shareWithToken:token zone:NULL];
            CKShareParticipant *participant = [self participantAcceptingShare:share];
            NSString *participantID = MCIParticipantID(participant);
            if (participant) {
                [_private setAcceptanceOfParticipant:participantID inShareToken:token];
            } else if (share.publicPermission != CKShareParticipantPermissionNone) {
                participantID = [_private addPublicParticipantToShareToken:token];
            } else {   // nobody was invited: the owner opens their own share
                for (CKShareParticipant *candidate in share.participants) {
                    if (candidate.role == (CKShareParticipantRole)MCIParticipantRoleOwner) participantID = MCIParticipantID(candidate);
                }
            }
            if (!participantID) {
                if (error) *error = MCICKError(CKErrorPermissionFailure, @"You are not a participant of this share", nil);
                return nil;
            }
            _accepted[token] = [@{ @"participantID": participantID, @"serial": @([self bumpDatabaseSerial]) } mutableCopy];
            NSString *zoneName = info[@"zone"];
            for (NSMutableDictionary *departure in [_departures copy]) {   // a re-accepted zone is back
                if ([departure[@"whole"] boolValue] && [departure[@"zoneName"] isEqualToString:zoneName]) [_departures removeObject:departure];
            }
            [self persistAccepted];
            MCILog(@"CloudKit: accepted share %@ (zone %@)", url.absoluteString, zoneName);
        }
        return [self shareForToken:token viewer:_accepted[token][@"participantID"]];
    }
}

#pragma mark Leaving and revocation

- (void)shareWillBeRevoked:(NSString *)token {
    @synchronized (_private) {
        if (!_accepted[token]) return;
        NSDictionary *info = [_private shareInfoForToken:token];
        CKRecordZoneID *privateZoneID = info ? MCIZoneIDOfShareInfo(info) : nil;
        MCIZone *zone = privateZoneID ? [_private zoneObjectForID:privateZoneID create:NO] : nil;
        NSMutableArray *names = [NSMutableArray array];
        if (zone) {
            MCIVisibility *visibility = [self visibilityForTokens:@[token] inZone:zone];
            for (NSString *name in visibility.permissions) [names addObject:@{ @"name": name, @"type": visibility.types[name] ?: @"" }];
        }
        [_accepted removeObjectForKey:token];
        NSMutableDictionary *departure = [@{ @"zoneName": info[@"zone"] ?: @"", @"serial": @([self bumpDatabaseSerial]) } mutableCopy];
        if (zone && [self liveTokensInZone:privateZoneID].count) {   // other shares keep the zone visible; only these records go
            zone.counter += 1;
            [_private persistZone:zone];
            departure[@"zoneSerial"] = @(zone.counter);
            departure[@"names"] = names;
        } else {
            departure[@"whole"] = @YES;
        }
        [_departures addObject:departure];
        [self persistAccepted];
    }
}

/// The participant leaves: the share stops being visible and (unless they are the owner) is no longer theirs.
- (void)leaveToken:(NSString *)token {
    NSString *participantID = _accepted[token][@"participantID"];
    [self shareWillBeRevoked:token];
    if (participantID) [_private removeParticipant:participantID fromShareToken:token];
}

#pragma mark Zones

- (CKRecordZone *)sharedViewOfZoneState:(MCIZone *)zone {
    CKRecordZone *original = [_private publicZoneFromState:zone];
    CKRecordZone *translated = MCITranslateObject(original, YES);
    CKReference *share = MCIGet(original, "share");
    if (translated && share) {
        MCISend(translated, "setShare:", [[CKReference alloc] initWithRecordID:MCIRecordIDToShared(share.recordID) action:CKReferenceActionNone]);
    }
    return translated;
}

- (NSArray<CKRecordZone *> *)allZones {
    @synchronized (_private) {
        NSMutableArray *zones = [NSMutableArray array];
        for (MCIZone *zone in [self sharedZones]) {
            CKRecordZone *translated = [self sharedViewOfZoneState:zone];
            if (translated) [zones addObject:translated];
        }
        return zones;
    }
}

- (CKRecordZone *)zoneForID:(CKRecordZoneID *)zoneID {
    @synchronized (_private) {
        CKRecordZoneID *privateID = MCISharedZoneToPrivate(zoneID);
        MCIZone *zone = privateID ? [_private zoneObjectForID:privateID create:NO] : nil;
        if (!zone || ![self liveTokensInZone:zone.zoneID].count) return nil;
        return [self sharedViewOfZoneState:zone];
    }
}

- (CKRecordZone *)saveZone:(CKRecordZone *)zone error:(NSError **)error {
    if (error) *error = MCICKError(CKErrorPermissionFailure, @"Zones cannot be created in the shared database", nil);
    return nil;
}

- (BOOL)deleteZoneID:(CKRecordZoneID *)zoneID error:(NSError **)error {
    @synchronized (_private) {
        CKRecordZoneID *privateID = MCISharedZoneToPrivate(zoneID);
        NSArray *tokens = privateID ? [self liveTokensInZone:privateID] : @[];
        if (!tokens.count) {
            if (error) *error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
            return NO;
        }
        for (NSString *token in tokens) [self leaveToken:token];   // deleting a shared zone leaves its shares
        return YES;
    }
}

#pragma mark Records

/// The zone, and what is visible in it, for a zone the participant knows. nil + error otherwise.
- (MCIZone *)visibleZone:(CKRecordZoneID *)privateZoneID visibility:(MCIVisibility **)visibilityOut error:(NSError **)error {
    MCIZone *zone = privateZoneID ? [_private zoneObjectForID:privateZoneID create:NO] : nil;
    MCIVisibility *visibility = zone ? [self visibilityInZone:zone] : nil;
    if (!zone || visibility.isEmpty) {
        if (error) *error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
        return nil;
    }
    if (visibilityOut) *visibilityOut = visibility;
    return zone;
}

- (CKRecord *)fetchRecordID:(CKRecordID *)recordID desiredKeys:(NSArray<NSString *> *)keys error:(NSError **)error {
    @synchronized (_private) {
        CKRecordZoneID *privateZoneID = MCISharedZoneToPrivate(recordID.zoneID);
        CKRecordID *privateID = privateZoneID ? MCIRecordIDToPrivate(recordID) : nil;
        MCIVisibility *visibility = nil;
        if (![self visibleZone:privateZoneID visibility:&visibility error:error]) return nil;
        if (![visibility permissionForName:privateID.recordName]) {
            if (error) *error = MCICKError(CKErrorUnknownItem, @"Record not found", nil);
            return nil;
        }
        CKRecord *record = [_private fetchRecordID:privateID desiredKeys:keys error:error];
        return record ? [self sharedViewOfRecord:record] : nil;
    }
}

/// nil when the participant may do `write` to the record; otherwise why not.
- (NSError *)errorForWritingRecord:(CKRecord *)record existing:(BOOL)existing visibility:(MCIVisibility *)visibility {
    NSString *name = record.recordID.recordName;
    if ([record isKindOfClass:[CKShare class]]) {
        return MCICKError(CKErrorPermissionFailure, @"Only the owner can change a share", nil);
    }
    if (existing) {
        NSInteger permission = [visibility permissionForName:name];
        if (!permission) return MCICKError(CKErrorUnknownItem, @"Record not found", nil);
        if (permission < MCIParticipantPermissionReadWrite) return MCICKError(CKErrorPermissionFailure, @"The share is read-only for you", nil);
        return nil;
    }
    if (visibility.zoneWidePermission >= MCIParticipantPermissionReadWrite) return nil;
    NSString *parent = record.parent.recordID.recordName;
    if (parent && [visibility permissionForName:parent] >= MCIParticipantPermissionReadWrite) return nil;
    return MCICKError(CKErrorPermissionFailure, @"New records in a shared zone need a parent record inside the share and read-write permission", nil);
}

- (MCIModifyResult *)saveRecords:(NSArray<CKRecord *> *)toSave deleteIDs:(NSArray<CKRecordID *> *)toDelete
                          policy:(CKRecordSavePolicy)policy atomic:(BOOL)atomic {
    MCIModifyResult *result = [MCIModifyResult new];
    @synchronized (_private) {
        NSMutableDictionary<CKRecordID *, NSError *> *saveErrors = [NSMutableDictionary dictionary];   // keyed by the app's IDs
        NSMutableDictionary<CKRecordID *, NSError *> *deleteErrors = [NSMutableDictionary dictionary];
        NSMutableArray<CKRecord *> *allowedSaves = [NSMutableArray array];
        NSMutableArray<CKRecordID *> *allowedDeletes = [NSMutableArray array];
        NSMutableDictionary<CKRecordID *, CKRecordID *> *sharedIDs = [NSMutableDictionary dictionary];   // private ID -> app's ID
        NSMutableDictionary<NSString *, MCIVisibility *> *visibilities = [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *leaves = [NSMutableArray array];
        NSMutableArray<CKRecordID *> *leftIDs = [NSMutableArray array];

        MCIVisibility *(^visibilityOf)(CKRecordZoneID *) = ^MCIVisibility *(CKRecordZoneID *zoneID) {
            NSString *key = [NSString stringWithFormat:@"%@@%@", zoneID.zoneName, zoneID.ownerName];
            if (!visibilities[key]) {
                MCIVisibility *visibility = nil;
                [self visibleZone:zoneID visibility:&visibility error:NULL];
                visibilities[key] = visibility ?: [MCIVisibility new];
            }
            return visibilities[key];
        };

        for (CKRecord *record in toSave) {
            if (!MCISharedZoneToPrivate(record.recordID.zoneID)) { saveErrors[record.recordID] = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil); continue; }
            CKRecord *privateRecord = MCIRecordToPrivate(record);
            CKRecordZoneID *zoneID = privateRecord.recordID.zoneID;
            MCIZone *zone = [_private zoneObjectForID:zoneID create:NO];
            MCIVisibility *visibility = visibilityOf(zoneID);
            NSError *error = nil;
            if (!zone || visibility.isEmpty) error = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil);
            else error = [self errorForWritingRecord:privateRecord existing:zone.entries[privateRecord.recordID.recordName] != nil visibility:visibility];
            if (error) { saveErrors[record.recordID] = error; continue; }
            sharedIDs[privateRecord.recordID] = record.recordID;
            [allowedSaves addObject:privateRecord];
        }

        for (CKRecordID *recordID in toDelete) {
            if (!MCISharedZoneToPrivate(recordID.zoneID)) { deleteErrors[recordID] = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil); continue; }
            CKRecordID *privateID = MCIRecordIDToPrivate(recordID);
            MCIZone *zone = [_private zoneObjectForID:privateID.zoneID create:NO];
            MCIVisibility *visibility = visibilityOf(privateID.zoneID);
            if (!zone || visibility.isEmpty) { deleteErrors[recordID] = MCICKError(CKErrorZoneNotFound, @"Zone not found", nil); continue; }
            MCIEntry *entry = zone.entries[privateID.recordName];
            NSInteger permission = [visibility permissionForName:privateID.recordName];
            if (!entry || !permission) { [result.deleted addObject:recordID]; continue; }   // nothing there for this participant
            if ([visibility.shareNames containsObject:privateID.recordName]) {   // deleting the share record leaves the share
                NSString *token = [_private tokenForShareName:privateID.recordName zone:privateID.zoneID];
                if (token) { [leaves addObject:token]; [leftIDs addObject:recordID]; }
                continue;
            }
            if ([visibility.roots containsObject:privateID.recordName]) {
                deleteErrors[recordID] = MCICKError(CKErrorPermissionFailure, @"Participants cannot delete the root record of a share", nil);
                continue;
            }
            if (permission < MCIParticipantPermissionReadWrite) {
                deleteErrors[recordID] = MCICKError(CKErrorPermissionFailure, @"The share is read-only for you", nil);
                continue;
            }
            sharedIDs[privateID] = recordID;
            [allowedDeletes addObject:privateID];
        }

        BOOL abortAll = atomic && (saveErrors.count || deleteErrors.count);
        if (abortAll) {
            for (CKRecord *record in toSave) if (!saveErrors[record.recordID]) saveErrors[record.recordID] = MCICKError(CKErrorBatchRequestFailed, @"Atomic failure", nil);
            for (CKRecordID *recordID in toDelete) if (!deleteErrors[recordID]) deleteErrors[recordID] = MCICKError(CKErrorBatchRequestFailed, @"Atomic failure", nil);
        } else {
            for (NSString *token in leaves) [self leaveToken:token];
            [result.deleted addObjectsFromArray:leftIDs];
            MCIModifyResult *inner = [_private saveRecords:allowedSaves deleteIDs:allowedDeletes policy:policy atomic:atomic];
            for (CKRecord *record in inner.saved) {
                CKRecord *shared = [self sharedViewOfRecord:record];
                if (shared) [result.saved addObject:shared];
            }
            for (CKRecordID *privateID in inner.saveErrors) saveErrors[sharedIDs[privateID] ?: MCIRecordIDToShared(privateID)] = MCIErrorToShared(inner.saveErrors[privateID]);
            for (CKRecordID *privateID in inner.deleted) [result.deleted addObject:sharedIDs[privateID] ?: MCIRecordIDToShared(privateID)];
            for (CKRecordID *privateID in inner.deleteErrors) deleteErrors[sharedIDs[privateID] ?: MCIRecordIDToShared(privateID)] = inner.deleteErrors[privateID];
        }
        [result.saveErrors addEntriesFromDictionary:saveErrors];
        [result.deleteErrors addEntriesFromDictionary:deleteErrors];
    }
    return result;
}

#pragma mark Queries

- (NSArray<CKRecord *> *)recordsMatchingQuery:(CKQuery *)query inZoneID:(CKRecordZoneID *)zoneID error:(NSError **)error {
    @synchronized (_private) {
        CKRecordZoneID *privateZoneID = zoneID ? MCISharedZoneToPrivate(zoneID) : nil;
        if (zoneID && ![self visibleZone:privateZoneID visibility:NULL error:error]) return nil;
        NSArray<CKRecord *> *hits = [_private recordsMatchingQuery:query inZoneID:privateZoneID error:error];
        if (!hits) return nil;
        NSMutableDictionary<NSString *, MCIVisibility *> *visibilities = [NSMutableDictionary dictionary];
        NSMutableArray *records = [NSMutableArray array];
        for (CKRecord *hit in hits) {
            CKRecordZoneID *hitZone = hit.recordID.zoneID;
            NSString *key = [NSString stringWithFormat:@"%@@%@", hitZone.zoneName, hitZone.ownerName];
            if (!visibilities[key]) {
                MCIVisibility *visibility = nil;
                [self visibleZone:hitZone visibility:&visibility error:NULL];
                visibilities[key] = visibility ?: [MCIVisibility new];
            }
            if (![visibilities[key] permissionForName:hit.recordID.recordName]) continue;
            CKRecord *shared = [self sharedViewOfRecord:hit];
            if (shared) [records addObject:shared];
        }
        return records;
    }
}

#pragma mark Change tracking

/// The deleted records the participant should hear about: those under an accepted share, found through the
/// parent each tombstone remembers.
- (NSSet<NSString *> *)visibleDeletionsInZone:(MCIZone *)zone visibility:(MCIVisibility *)visibility {
    NSMutableSet *deleted = [NSMutableSet set];
    BOOL grew = YES;
    while (grew) {
        grew = NO;
        for (NSDictionary *tombstone in zone.tombstones) {
            NSString *name = tombstone[@"name"], *parent = tombstone[@"parent"];
            if ([deleted containsObject:name]) continue;
            BOOL seen = visibility.zoneWidePermission > 0 || [visibility.shareNames containsObject:name] || [visibility.roots containsObject:name] ||
                        (parent && ([visibility permissionForName:parent] > 0 || [deleted containsObject:parent]));
            if (seen) { [deleted addObject:name]; grew = YES; }
        }
    }
    return deleted;
}

- (MCIRecordChanges *)changesInZoneID:(CKRecordZoneID *)zoneID since:(CKServerChangeToken *)token limit:(NSUInteger)limit
                          desiredKeys:(NSArray<NSString *> *)keys error:(NSError **)error {
    @synchronized (_private) {
        CKRecordZoneID *privateZoneID = MCISharedZoneToPrivate(zoneID);
        MCIVisibility *visibility = nil;
        MCIZone *zone = [self visibleZone:privateZoneID visibility:&visibility error:error];
        if (!zone) return nil;
        MCIRecordChanges *inner = [_private changesInZoneID:privateZoneID since:token limit:limit desiredKeys:keys error:error];
        if (!inner) return nil;

        MCIRecordChanges *changes = [MCIRecordChanges new];
        changes.token = inner.token;
        changes.moreComing = inner.moreComing;
        for (CKRecord *record in inner.changed) {
            if (![visibility permissionForName:record.recordID.recordName]) continue;
            CKRecord *shared = [self sharedViewOfRecord:record];
            if (shared) [changes.changed addObject:shared];
        }
        NSSet *visibleDeletions = [self visibleDeletionsInZone:zone visibility:visibility];
        for (NSDictionary *deletion in inner.deleted) {
            CKRecordID *recordID = deletion[@"id"];
            if ([visibleDeletions containsObject:recordID.recordName]) {
                [changes.deleted addObject:@{ @"id": MCIRecordIDToShared(recordID), @"type": deletion[@"type"] }];
            }
        }
        // Records that left the shared view because a share was revoked or left.
        int64_t since = token ? MCITokenSerial(token) : 0, until = MCITokenSerial(inner.token);
        for (NSDictionary *departure in _departures) {
            if (![departure[@"zoneName"] isEqualToString:privateZoneID.zoneName]) continue;
            int64_t serial = [departure[@"zoneSerial"] longLongValue];
            if (!serial || serial <= since || serial > until) continue;
            for (NSDictionary *gone in departure[@"names"]) {
                CKRecordID *recordID = [[CKRecordID alloc] initWithRecordName:gone[@"name"] zoneID:zoneID];
                if (!zone.entries[gone[@"name"]] || ![visibility permissionForName:gone[@"name"]]) {
                    [changes.deleted addObject:@{ @"id": recordID, @"type": gone[@"type"] }];
                }
            }
        }
        return changes;
    }
}

- (MCIDatabaseChanges *)databaseChangesSince:(CKServerChangeToken *)token limit:(NSUInteger)limit error:(NSError **)error {
    @synchronized (_private) {
        int64_t since = 0;
        if (token) {
            since = MCITokenSerial(token);
            if (since < 0 || since > _private->_counter) {
                if (error) *error = MCICKError(CKErrorChangeTokenExpired, @"The change token is not valid for this database", nil);
                return nil;
            }
        }
        NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
        for (MCIZone *zone in [self sharedZones]) {
            int64_t serial = zone.databaseSerial;
            for (NSString *accepted in [self liveTokensInZone:zone.zoneID]) serial = MAX(serial, [_accepted[accepted][@"serial"] longLongValue]);
            if (serial > since) [events addObject:@{ @"serial": @(serial), @"changed": MCIZoneIDToShared(zone.zoneID) }];
        }
        for (NSDictionary *departure in _departures) {
            if (![departure[@"whole"] boolValue] || [departure[@"serial"] longLongValue] <= since) continue;
            CKRecordZoneID *zoneID = [[CKRecordZoneID alloc] initWithZoneName:departure[@"zoneName"] ownerName:MCILocalUserName];
            [events addObject:@{ @"serial": departure[@"serial"], @"deleted": zoneID }];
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
        changes.token = MCIMakeToken(changes.moreComing ? lastSerial : _private->_counter);
        return changes;
    }
}

@end
