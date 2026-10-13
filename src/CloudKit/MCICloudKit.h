//
//  MCICloudKit.h
//  MasteriCloud
//
//  Public entry points of the CloudKit replacement.
//

#import <CloudKit/CloudKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Patches CKOperation so every operation executes against the local store (idempotent).
FOUNDATION_EXPORT void MCIInstallCloudKitHooks(void);

/// The emulated container for `identifier` (nil = the app's default container). Never throws, never
/// needs an iCloud entitlement. Used by the +[CKContainer defaultContainer / containerWithIdentifier:] hooks.
FOUNDATION_EXPORT CKContainer *MCIContainerForIdentifier(NSString * _Nullable identifier);

/// Test support: forgets every in-memory container/store so the next access reloads from disk,
/// exactly what a fresh launch of the app would do.
FOUNDATION_EXPORT void MCICloudKitResetForTesting(void);

NS_ASSUME_NONNULL_END
