//
//  MCISharing.h
//  MasteriCloud
//
//  Builders for the objects CloudKit's sharing servers hand back (participants, identities, share metadata)
//  and the share URL scheme. The classes' initialisers are private, so they are reached through the runtime.
//

#import <CloudKit/CloudKit.h>

NS_ASSUME_NONNULL_BEGIN

/// CKShareParticipantRole / PermissionAcceptanceStatus raw values (the enums are iOS 15+ in the SDK).
typedef NS_ENUM(NSInteger, MCIParticipantRole) { MCIParticipantRoleOwner = 1, MCIParticipantRolePrivateUser = 3, MCIParticipantRolePublicUser = 4 };
typedef NS_ENUM(NSInteger, MCIParticipantPermission) { MCIParticipantPermissionNone = 1, MCIParticipantPermissionReadOnly = 2, MCIParticipantPermissionReadWrite = 3 };
typedef NS_ENUM(NSInteger, MCIParticipantStatus) { MCIParticipantStatusUnknown = 0, MCIParticipantStatusPending = 1, MCIParticipantStatusAccepted = 2, MCIParticipantStatusRemoved = 3 };

/// recordType of every CKShare record, and the fixed record name of a zone-wide share.
FOUNDATION_EXPORT NSString *const MCIShareRecordType;
FOUNDATION_EXPORT NSString *const MCIZoneShareRecordName;

/// The identity of the emulated signed-in user.
FOUNDATION_EXPORT CKUserIdentity *MCILocalUserIdentity(void);
/// What a lookup resolves to: the local user when it names them, otherwise someone without an iCloud account
/// (the server reports `hasiCloudAccount = false` rather than failing).
FOUNDATION_EXPORT CKUserIdentity *MCIUserIdentityForLookupInfo(CKUserIdentityLookupInfo *info);
FOUNDATION_EXPORT BOOL MCIIdentityIsLocalUser(CKUserIdentity *identity);

FOUNDATION_EXPORT CKShareParticipant *MCINewParticipant(CKUserIdentity *identity, MCIParticipantRole role,
                                                       MCIParticipantPermission permission, MCIParticipantStatus status);

/// https://www.icloud.com/share/<token>
FOUNDATION_EXPORT NSURL *MCINewShareURL(void);
FOUNDATION_EXPORT NSString * _Nullable MCITokenOfShareURL(NSURL *url);

/// A fresh CKShareMetadata for `share`; the caller fills in the rest with the setters below.
FOUNDATION_EXPORT CKShareMetadata * _Nullable MCINewShareMetadata(CKShare *share, NSString *containerIdentifier);

/// Typed access to the private setters/getters used on shares, participants and metadata.
FOUNDATION_EXPORT void MCISend(id target, const char *selector, id _Nullable argument);
FOUNDATION_EXPORT void MCISendInteger(id target, const char *selector, NSInteger argument);
FOUNDATION_EXPORT void MCISendBool(id target, const char *selector, BOOL argument);
FOUNDATION_EXPORT id _Nullable MCIGet(id target, const char *selector);
FOUNDATION_EXPORT NSInteger MCIGetInteger(id target, const char *selector);
/// CKShareParticipant.participantID (not in the iOS 16.5 SDK the device build uses).
FOUNDATION_EXPORT NSString * _Nullable MCIParticipantID(CKShareParticipant * _Nullable participant);

NS_ASSUME_NONNULL_END
