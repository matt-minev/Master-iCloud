//
//  MCIUbiquityInternal.h
//  MasteriCloud
//
//  Private glue shared by the files of the Ubiquity module.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Container layout

/// <MasteriCloud root>/Ubiquity - parent of every emulated container directory (created together with the first container).
FOUNDATION_EXPORT NSURL *MCIUbiquityRootURL(void);
/// Path of `path` relative to MCIUbiquityRootURL(): "" for the root itself, nil when it lies outside.
/// Tolerates the /private/var <-> /var aliasing and "." / ".." components.
FOUNDATION_EXPORT NSString * _Nullable MCIUbiquityRelativePath(NSString *path);
/// YES for a file URL that is a container directory or lies inside one (the item need not exist).
FOUNDATION_EXPORT BOOL MCIUbiquityURLIsInsideContainer(NSURL * _Nullable url);
/// What the system reports as the container's name (the app's display name).
FOUNDATION_EXPORT NSString *MCIUbiquityContainerDisplayName(void);
/// The object returned by -[NSFileManager ubiquityIdentityToken].
FOUNDATION_EXPORT id MCIUbiquityCurrentIdentityToken(void);

#pragma mark - Errors

/// "No such file" error in the shape the file manager reports for missing items.
FOUNDATION_EXPORT NSError *MCIUbiquityMissingItemError(NSURL * _Nullable url);
/// Error for URLs that are not inside any container, modelled on what the real iCloud daemon returns.
/// `cocoaCode` is NSFileReadUnknownError or NSFileWriteUnknownError depending on the direction.
FOUNDATION_EXPORT NSError *MCIUbiquityOutsideContainerError(NSURL * _Nullable url, NSInteger cocoaCode);

#pragma mark - Change tracking

/// Asks the live-query watcher to look at the container tree right now instead of at its next poll.
FOUNDATION_EXPORT void MCIUbiquityNotifyChanged(void);

#pragma mark - Hook installers (one per area; called by MCIInstallUbiquityHooks)

FOUNDATION_EXPORT void MCIInstallUbiquityFileManagerHooks(void);
FOUNDATION_EXPORT void MCIInstallUbiquityURLHooks(void);
FOUNDATION_EXPORT void MCIInstallUbiquityFileVersionHooks(void);
FOUNDATION_EXPORT void MCIInstallUbiquityQueryHooks(void);

NS_ASSUME_NONNULL_END
