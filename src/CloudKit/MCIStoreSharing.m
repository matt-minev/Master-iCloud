//
//  MCIStoreSharing.m
//  MasteriCloud
//
//  CKShare as the server treats it. A share is an ordinary record (type cloudkit.share) in the owner's private
//  zone; saving one also: assigns the share URL, makes the signed-in user the owner participant, invites newly
//  added participants (pending), and points the root record's `share` reference at it (which, like on the
//  server, gives the root a new change tag). Deleting a share - or its root - undoes that.
//

#import "MCICloudStoreInternal.h"
#import "MCISharing.h"
#import <objc/message.h>

static const NSUInteger kMCIMaxParticipants = 100;

/// The array behind CKShare.participants (private: addParticipant: refuses public users, which the server adds itself).
static NSMutableArray<CKShareParticipant *> *MCIAllParticipantsArray(CKShare *share) {
    Ivar ivar = class_getInstanceVariable(object_getClass(share), "_mutableAllParticipants");
    return ivar ? object_getIvar(share, ivar) : nil;
}

@implementation MCIDatabaseStore (Sharing)

#pragma mark Index

- (NSURL *)shareIndexURL { return [_directory URLByAppendingPathComponent:@"shares.plist"]; }

- (NSMutableDictionary<NSString *, NSDictionary *> *)shareIndex {
    if (!_shareIndex) _shareIndex = [MCIReadPlist(self.shareIndexURL) mutableCopy] ?: [NSMutableDictionary dictionary];
    return _shareIndex;
}

- (void)persistShareIndex { MCIWritePlist(self.shareIndex, self.shareIndexURL); }

- (NSDictionary *)shareInfoForToken:(NSString *)token { return self.shareIndex[token]; }

- (NSDictionary *)shareInfoForShareName:(NSString *)shareName zone:(CKRecordZoneID *)zoneID {
    for (NSDictionary *info in self.shareIndex.allValues) {
        if ([info[@"share"] isEqualToString:shareName] && [info[@"zone"] isEqualToString:zoneID.zoneName] && [info[@"owner"] isEqualToString:zoneID.ownerName]) return info;
    }
    return nil;
}

- (NSDictionary *)shareInfoForRootName:(NSString *)rootName zone:(CKRecordZoneID *)zoneID {
    for (NSDictionary *info in self.shareIndex.allValues) {
        if ([info[@"root"] isEqualToString:rootName] && [info[@"zone"] isEqualToString:zoneID.zoneName] && [info[@"owner"] isEqualToString:zoneID.ownerName]) return info;
    }
    return nil;
}

- (NSString *)tokenForShareName:(NSString *)shareName zone:(CKRecordZoneID *)zoneID {
    for (NSString *token in self.shareIndex) {
        NSDictionary *info = self.shareIndex[token];
        if ([info[@"share"] isEqualToString:shareName] && [info[@"zone"] isEqualToString:zoneID.zoneName]) return token;
    }
    return nil;
}

#pragma mark Validation

- (NSError *)validateShareSave:(CKShare *)share batch:(NSArray<CKRecord *> *)batch zone:(MCIZone *)zone {
    if (self.scope != CKDatabaseScopePrivate) return MCICKError(CKErrorPermissionFailure, @"Records can only be shared from the private database", nil);
    if (MCIIsDefaultZone(zone.zoneID)) return MCICKError(CKErrorInvalidArguments, @"Records in the default zone cannot be shared; use a custom zone", nil);
    if (share.participants.count > kMCIMaxParticipants) return MCICKError(CKErrorLimitExceeded, @"A share can have at most 100 participants", nil);

    CKRecordID *rootID = MCIGet(share, "rootRecordID");
    if (!rootID) return nil;   // zone-wide share
    BOOL inBatch = NO;
    for (CKRecord *record in batch) if ([record.recordID isEqual:rootID]) inBatch = YES;
    MCIEntry *rootEntry = zone.entries[rootID.recordName];
    if (!rootEntry && !inBatch) return MCICKError(CKErrorUnknownItem, @"The root record of the share does not exist", nil);
    if (rootEntry) {
        CKRecord *root = [self decodeEntry:rootEntry zone:zone];
        if (root.share && ![root.share.recordID.recordName isEqualToString:share.recordID.recordName]) {
            return MCICKError(CKErrorAlreadyShared, @"The record is already part of another share", nil);
        }
    }
    return nil;
}

#pragma mark Saving

/// Points `rootName`'s `share` reference at `shareID` (nil clears it) and gives the root a new version.
- (void)setShareReference:(CKRecordID *)shareID onRoot:(NSString *)rootName zone:(MCIZone *)zone {
    MCIEntry *entry = zone.entries[rootName];
    if (!entry) return;
    CKRecord *root = [self decodeEntry:entry zone:zone];
    if (!root) return;
    NSData *replaced = entry.blob;
    NSString *replacedTag = root.recordChangeTag;
    MCISetIvar(root, "_share", shareID ? [[CKReference alloc] initWithRecordID:shareID action:CKReferenceActionNone] : nil);
    MCISetIvar(root, "_modificationDate", [NSDate date]);
    MCISetIvar(root, "_lastModifiedUserRecordID", MCILocalUserRecordID());
    MCISetIvar(root, "_etag", [[NSUUID UUID].UUIDString substringToIndex:8]);
    [self writeEntry:entry blob:[self encodeRecord:root zone:zone] zone:zone];
    [self saveHistoryBlob:replaced etag:replacedTag name:rootName zone:zone];
}

- (CKRecord *)applyShareSave:(CKShare *)incoming existing:(MCIEntry *)existing zone:(MCIZone *)zone {
    CKRecordID *rootID = MCIGet(incoming, "rootRecordID");
    NSMutableSet<NSString *> *addedIDs = [NSMutableSet set];
    for (CKShareParticipant *p in MCIGet(incoming, "addedParticipants") ?: @[]) {
        if (MCIParticipantID(p)) [addedIDs addObject:MCIParticipantID(p)];
    }

    // Work on a private copy: the app's object must not change underneath it. (The copy forgets the root
    // and the added-participant tracking, which is why they were read first.)
    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:incoming requiringSecureCoding:YES error:NULL];
    CKShare *share = [NSKeyedUnarchiver unarchivedObjectOfClasses:MCIArchiveClasses() fromData:archived error:NULL];
    if (![share isKindOfClass:[CKShare class]]) return nil;
    CKShare *previous = existing ? (CKShare *)[self decodeEntry:existing zone:zone] : nil;
    NSString *replacedTag = previous.recordChangeTag;
    NSData *replacedBlob = existing.blob;

    NSMutableDictionary<NSString *, CKShareParticipant *> *before = [NSMutableDictionary dictionary];
    for (CKShareParticipant *p in previous.participants) if (MCIParticipantID(p)) before[MCIParticipantID(p)] = p;
    NSString *ownerID = nil;
    for (CKShareParticipant *p in share.participants) {
        if (p.role == (CKShareParticipantRole)MCIParticipantRoleOwner) {
            ownerID = MCIParticipantID(p);
            MCISend(p, "setUserIdentity:", MCILocalUserIdentity());
            MCISendBool(p, "setIsCurrentUser:", YES);
            MCISendInteger(p, "setAcceptanceStatus:", MCIParticipantStatusAccepted);
            MCISendInteger(p, "setPermission:", MCIParticipantPermissionReadWrite);
            continue;
        }
        MCISendBool(p, "setIsCurrentUser:", NO);   // in the owner's view only the owner is the current user
        CKShareParticipant *old = MCIParticipantID(p) ? before[MCIParticipantID(p)] : nil;
        if (old) {   // what the server decided earlier (identity, acceptance) wins over a stale client copy
            MCISend(p, "setUserIdentity:", old.userIdentity);
            MCISendInteger(p, "setAcceptanceStatus:", old.acceptanceStatus);
            MCISend(p, "setAcceptanceDate:", MCIGet(old, "acceptanceDate"));
            MCISend(p, "setInvitationDate:", MCIGet(old, "invitationDate"));
            MCISend(p, "setInviterID:", MCIGet(old, "inviterID"));
        } else if (p.acceptanceStatus == (CKShareParticipantAcceptanceStatus)MCIParticipantStatusUnknown || [addedIDs containsObject:MCIParticipantID(p)]) {
            MCISendInteger(p, "setAcceptanceStatus:", MCIParticipantStatusPending);
            MCISend(p, "setInvitationDate:", [NSDate date]);
            MCISend(p, "setInviterID:", ownerID);
            if (p.role == 0) MCISendInteger(p, "setRole:", MCIParticipantRolePrivateUser);
        }
    }

    NSURL *url = previous.URL ?: MCINewShareURL();
    MCISetIvar(share, "_mutableURL", url);
    NSDate *now = [NSDate date];
    if (!existing) {
        MCISetIvar(share, "_creationDate", now);
        MCISetIvar(share, "_creatorUserRecordID", MCILocalUserRecordID());
    } else {
        MCISetIvar(share, "_creationDate", previous.creationDate);
        MCISetIvar(share, "_creatorUserRecordID", previous.creatorUserRecordID);
    }
    MCISetIvar(share, "_modificationDate", now);
    MCISetIvar(share, "_lastModifiedUserRecordID", MCILocalUserRecordID());
    MCISetIvar(share, "_etag", [[NSUUID UUID].UUIDString substringToIndex:8]);

    NSData *blob = [self encodeRecord:share zone:zone];
    MCIEntry *entry = existing ?: [MCIEntry new];
    entry.name = incoming.recordID.recordName;
    entry.type = MCIShareRecordType;
    for (NSMutableDictionary *tomb in [zone.tombstones copy]) if ([tomb[@"name"] isEqualToString:entry.name]) [zone.tombstones removeObject:tomb];
    [self writeEntry:entry blob:blob zone:zone];
    [self saveHistoryBlob:replacedBlob etag:replacedTag name:entry.name zone:zone];

    // Index and root record.
    NSString *token = MCITokenOfShareURL(url);
    NSMutableDictionary *indexed = [self.shareIndex[token] mutableCopy] ?: [NSMutableDictionary dictionary];   // keeps what the server added (a public user)
    [indexed addEntriesFromDictionary:@{ @"zone": zone.zoneID.zoneName, @"owner": zone.zoneID.ownerName, @"share": entry.name, @"root": rootID.recordName ?: @"" }];
    self.shareIndex[token] = indexed;
    [self persistShareIndex];
    if (rootID && !existing) [self setShareReference:incoming.recordID onRoot:rootID.recordName zone:zone];
    return [self decodeEntry:entry zone:zone];
}

#pragma mark Reading back

/// The archive does not keep the root record ID, nor a public participant; the index does.
- (void)restoreShareState:(CKShare *)share zone:(MCIZone *)zone {
    NSDictionary *info = [self shareInfoForShareName:share.recordID.recordName zone:zone.zoneID];
    NSString *root = info[@"root"];
    if (root.length) MCISetIvar(share, "_rootRecordID", [[CKRecordID alloc] initWithRecordName:root zoneID:zone.zoneID]);

    NSString *publicID = info[@"publicParticipantID"];
    BOOL present = NO;
    for (CKShareParticipant *participant in share.participants) if ([MCIParticipantID(participant) isEqualToString:publicID]) present = YES;
    if (publicID && !present) {
        CKShareParticipant *participant = MCINewParticipant(MCILocalUserIdentity(), MCIParticipantRolePublicUser,
                                                            (MCIParticipantPermission)share.publicPermission, MCIParticipantStatusAccepted);
        MCISend(participant, "setParticipantID:", publicID);
        MCISend(participant, "setAcceptanceDate:", info[@"publicAcceptedAt"]);
        MCISend(participant, "setInvitationDate:", info[@"publicAcceptedAt"]);
        MCISendBool(participant, "setIsCurrentUser:", NO);
        [MCIAllParticipantsArray(share) addObject:participant];   // addParticipant: only takes private users
    }
}

- (CKShare *)shareWithToken:(NSString *)token zone:(MCIZone **)outZone {
    NSDictionary *info = self.shareIndex[token];
    if (!info) return nil;
    CKRecordZoneID *zoneID = [[CKRecordZoneID alloc] initWithZoneName:info[@"zone"] ownerName:info[@"owner"]];
    MCIZone *zone = [self zoneObjectForID:zoneID create:NO];
    MCIEntry *entry = zone.entries[info[@"share"]];
    if (!entry) return nil;
    CKRecord *record = [self decodeEntry:entry zone:zone];
    if (![record isKindOfClass:[CKShare class]]) return nil;
    if (outZone) *outZone = zone;
    return (CKShare *)record;
}

#pragma mark Deleting

- (void)shareEntryDeleted:(MCIEntry *)entry zone:(MCIZone *)zone {
    NSString *token = [self tokenForShareName:entry.name zone:zone.zoneID];
    if (!token) return;
    NSString *root = self.shareIndex[token][@"root"];
    [self.shareIndex removeObjectForKey:token];
    [self persistShareIndex];
    if (root.length) [self setShareReference:nil onRoot:root zone:zone];   // the owner's record is no longer shared
}

/// Deleting a shared root deletes the share with it.
- (void)rootRecordDeleted:(NSString *)rootName zone:(MCIZone *)zone {
    NSDictionary *info = [self shareInfoForRootName:rootName zone:zone.zoneID];
    if (!info) return;
    MCIEntry *shareEntry = zone.entries[info[@"share"]];
    NSString *token = [self tokenForShareName:info[@"share"] zone:zone.zoneID];
    if (token) [self.shareIndex removeObjectForKey:token];
    [self persistShareIndex];
    if (shareEntry) [self removeEntry:shareEntry fromZone:zone];
}

#pragma mark Participants

/// Marks one participant of the stored share as having accepted (the server records this when they accept) and
/// resolves their identity to the account that accepted.
- (void)setAcceptanceOfParticipant:(NSString *)participantID inShareToken:(NSString *)token {
    [self rewriteShareToken:token change:^(CKShare *share) {
        for (CKShareParticipant *p in share.participants) {
            if (![MCIParticipantID(p) isEqualToString:participantID]) continue;
            MCISendInteger(p, "setAcceptanceStatus:", MCIParticipantStatusAccepted);
            MCISend(p, "setAcceptanceDate:", [NSDate date]);
            if (!MCIIdentityIsLocalUser(p.userIdentity)) {
                MCISend(p.userIdentity, "setUserRecordID:", MCILocalUserRecordID());
                MCISendBool(p.userIdentity, "setHasiCloudAccount:", YES);
            }
        }
    }];
}

#pragma mark Participants leaving and joining

- (void)rewriteShareToken:(NSString *)token change:(void (^)(CKShare *share))change {
    MCIZone *zone = nil;
    CKShare *share = [self shareWithToken:token zone:&zone];
    if (!share) return;
    NSString *replacedTag = share.recordChangeTag;
    MCIEntry *entry = zone.entries[share.recordID.recordName];
    NSData *replaced = entry.blob;
    change(share);
    MCISetIvar(share, "_modificationDate", [NSDate date]);
    MCISetIvar(share, "_etag", [[NSUUID UUID].UUIDString substringToIndex:8]);
    [self writeEntry:entry blob:[self encodeRecord:share zone:zone] zone:zone];
    [self saveHistoryBlob:replaced etag:replacedTag name:entry.name zone:zone];
    _counter += 1;
    zone.databaseSerial = _counter;
    [self persistZone:zone];
    [self persistDatabase];
}

- (NSString *)addPublicParticipantToShareToken:(NSString *)token {
    NSDictionary *info = self.shareIndex[token];
    if (!info) return nil;
    NSString *participantID = info[@"publicParticipantID"] ?: [NSUUID UUID].UUIDString;
    NSMutableDictionary *updated = [info mutableCopy];
    updated[@"publicParticipantID"] = participantID;
    updated[@"publicAcceptedAt"] = info[@"publicAcceptedAt"] ?: [NSDate date];
    self.shareIndex[token] = updated;
    [self persistShareIndex];
    [self rewriteShareToken:token change:^(CKShare *share) {}];   // a new version of the share, now listing the public user
    return participantID;
}

- (void)removeParticipant:(NSString *)participantID fromShareToken:(NSString *)token {
    NSDictionary *info = self.shareIndex[token];
    if ([info[@"publicParticipantID"] isEqualToString:participantID]) {
        NSMutableDictionary *updated = [info mutableCopy];
        [updated removeObjectForKey:@"publicParticipantID"];
        [updated removeObjectForKey:@"publicAcceptedAt"];
        self.shareIndex[token] = updated;
        [self persistShareIndex];
    }
    [self rewriteShareToken:token change:^(CKShare *share) {
        for (CKShareParticipant *participant in [share.participants copy]) {
            if ([MCIParticipantID(participant) isEqualToString:participantID] && participant.role != (CKShareParticipantRole)MCIParticipantRoleOwner) {
                if (participant.role == (CKShareParticipantRole)MCIParticipantRolePublicUser) [MCIAllParticipantsArray(share) removeObject:participant];
                else [share removeParticipant:participant];
            }
        }
    }];
}

#pragma mark Telling the shared database

/// Called before an entry disappears: when it is a share, or the root of one, the shared database learns its
/// share is going away while the records it exposed are still there to be listed.
- (void)willRemoveEntry:(MCIEntry *)entry zone:(MCIZone *)zone {
    id<MCIShareObserver> observer = _shareObserver;
    if (!observer) return;
    NSString *token = nil;
    if ([entry.type isEqualToString:MCIShareRecordType]) {
        token = [self tokenForShareName:entry.name zone:zone.zoneID];
    } else {
        NSDictionary *info = [self shareInfoForRootName:entry.name zone:zone.zoneID];
        if (info) token = [self tokenForShareName:info[@"share"] zone:zone.zoneID];
    }
    if (token) [observer shareWillBeRevoked:token];
}

- (void)purgeSharesInZone:(MCIZone *)zone {
    for (NSString *token in [self.shareIndex.allKeys copy]) {
        NSDictionary *info = self.shareIndex[token];
        if (![info[@"zone"] isEqualToString:zone.zoneID.zoneName] || ![info[@"owner"] isEqualToString:zone.zoneID.ownerName]) continue;
        [_shareObserver shareWillBeRevoked:token];
        [self.shareIndex removeObjectForKey:token];
    }
    [self persistShareIndex];
}

@end
