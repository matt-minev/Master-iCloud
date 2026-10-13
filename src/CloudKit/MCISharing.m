#import "MCISharing.h"
#import "MCICloudStore.h"
#import <objc/message.h>

NSString *const MCIShareRecordType = @"cloudkit.share";
NSString *const MCIZoneShareRecordName = @"cloudkit.zoneshare";

#pragma mark - Private accessors

void MCISend(id target, const char *selector, id argument) {
    SEL sel = sel_registerName(selector);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL, id))objc_msgSend)(target, sel, argument);
}

void MCISendInteger(id target, const char *selector, NSInteger argument) {
    SEL sel = sel_registerName(selector);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(target, sel, argument);
}

void MCISendBool(id target, const char *selector, BOOL argument) {
    SEL sel = sel_registerName(selector);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL, BOOL))objc_msgSend)(target, sel, argument);
}

id MCIGet(id target, const char *selector) {
    SEL sel = sel_registerName(selector);
    return [target respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

NSInteger MCIGetInteger(id target, const char *selector) {
    SEL sel = sel_registerName(selector);
    return [target respondsToSelector:sel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(target, sel) : 0;
}

NSString *MCIParticipantID(CKShareParticipant *participant) { return MCIGet(participant, "participantID"); }

static id MCIInitInternal(const char *className) {
    Class cls = objc_getClass(className);
    SEL initInternal = sel_registerName("initInternal");
    if (!cls || ![cls instancesRespondToSelector:initInternal]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)([cls alloc], initInternal);
}

#pragma mark - Identities

CKUserIdentity *MCILocalUserIdentity(void) {
    static CKUserIdentity *identity;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        identity = MCIInitInternal("CKUserIdentity");
        MCISend(identity, "setUserRecordID:", MCILocalUserRecordID());
        MCISendBool(identity, "setHasiCloudAccount:", YES);
        NSPersonNameComponents *name = [NSPersonNameComponents new];
        name.givenName = @"Master";
        name.familyName = @"iCloud";
        MCISend(identity, "setNameComponents:", name);
    });
    return identity;
}

BOOL MCIIdentityIsLocalUser(CKUserIdentity *identity) {
    return [identity.userRecordID.recordName isEqualToString:MCILocalUserName];
}

CKUserIdentity *MCIUserIdentityForLookupInfo(CKUserIdentityLookupInfo *info) {
    if ([info.userRecordID.recordName isEqualToString:MCILocalUserName]) return MCILocalUserIdentity();
    CKUserIdentity *identity = MCIInitInternal("CKUserIdentity");
    MCISend(identity, "setLookupInfo:", info);
    MCISendBool(identity, "setHasiCloudAccount:", NO);
    if (info.userRecordID) MCISend(identity, "setUserRecordID:", info.userRecordID);
    return identity;
}

#pragma mark - Participants

CKShareParticipant *MCINewParticipant(CKUserIdentity *identity, MCIParticipantRole role, MCIParticipantPermission permission, MCIParticipantStatus status) {
    CKShareParticipant *participant = MCIInitInternal("CKShareParticipant");
    MCISend(participant, "setUserIdentity:", identity);
    MCISendInteger(participant, "setRole:", role);
    MCISendInteger(participant, "setPermission:", permission);
    MCISendInteger(participant, "setAcceptanceStatus:", status);
    MCISend(participant, "setParticipantID:", [NSUUID UUID].UUIDString);
    MCISendBool(participant, "setIsCurrentUser:", MCIIdentityIsLocalUser(identity));
    return participant;
}

#pragma mark - URLs and metadata

NSURL *MCINewShareURL(void) {
    NSString *token = [[[NSUUID UUID].UUIDString stringByAppendingString:[NSUUID UUID].UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""];
    return [NSURL URLWithString:[@"https://www.icloud.com/share/" stringByAppendingString:token.lowercaseString]];
}

NSString *MCITokenOfShareURL(NSURL *url) {
    if (![url.host hasSuffix:@"icloud.com"] || ![url.path hasPrefix:@"/share/"]) return nil;
    NSString *token = url.lastPathComponent;
    return token.length ? token : nil;
}

CKShareMetadata *MCINewShareMetadata(CKShare *share, NSString *containerIdentifier) {
    Class cls = objc_getClass("CKShareMetadata");
    Class idClass = objc_getClass("CKContainerID");
    SEL initSel = sel_registerName("initWithShare:containerID:");
    SEL idInit = sel_registerName("initWithContainerIdentifier:environment:");
    if (!cls || !idClass || ![cls instancesRespondToSelector:initSel] || ![idClass instancesRespondToSelector:idInit]) return nil;
    id containerID = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)([idClass alloc], idInit, containerIdentifier, 2);
    return ((id (*)(id, SEL, id, id))objc_msgSend)([cls alloc], initSel, share, containerID);
}
