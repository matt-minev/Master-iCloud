//
//  MCIKeyValueStore.h
//  MasteriCloud
//
//  Replacement for NSUbiquitousKeyValueStore: same API, persisted to
//  <Documents>/MasteriCloud/KeyValueStore/<store>.plist instead of iCloud.
//
//  Behaviour taken from the system implementation (SyncedDefaults.framework, which the real store talks to):
//   - Limits: 1024 keys, 1 MiB for one value, 1 MiB for all values (sizes are the binary-plist length of
//     each value), keys of at most 128 UTF-16 units / 189 UTF-8 bytes. An over-long key raises
//     NSInvalidArgumentException; a write that would break a quota is rejected and reported with
//     NSUbiquitousKeyValueStoreDidChangeExternallyNotification (QuotaViolationChange, the key).
//   - Another process changing the plist (a developer, an app extension sharing MASTERICLOUD_ROOT) is picked up
//     and reported as ServerChange with exactly the keys that differ. InitialSyncChange (iCloud download in
//     progress) and AccountChange (Apple account switched) have no local counterpart: there is no server and
//     the signed-in identity is fixed, so they are never posted.
//

#import <Foundation/Foundation.h>

/// Installs the NSUbiquitousKeyValueStore replacement (idempotent).
FOUNDATION_EXPORT void MCIInstallKeyValueStoreHooks(void);

/// Test support: forgets everything held in memory, as if the process had just been relaunched. Writes
/// that were still waiting for their debounce are lost, exactly like in a crash. The next access reloads
/// from disk.
FOUNDATION_EXPORT void MCIKeyValueStoreResetForTesting(void);
