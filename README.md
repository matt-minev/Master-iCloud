<div align="center">

# Master iCloud

**A local iCloud for sideloaded apps.**

![iOS 14+](https://img.shields.io/badge/iOS-14%2B-blue)
![arm64](https://img.shields.io/badge/arch-arm64-lightgrey)
![No Substrate](https://img.shields.io/badge/hooking-ObjC%20runtime%20only-success)
![MIT](https://img.shields.io/badge/license-MIT-green)

</div>

A dylib that reimplements iCloud on the device. The app keeps working and keeps its data, stored in
`Documents/MasteriCloud/`.

| Call | Sideloaded, stock | With Master iCloud |
|---|---|---|
| `CKContainer.default()` | Throws `CKException`, app dies | Working container |
| Save / query a `CKRecord` | Impossible | Stored in `Documents`, queryable |
| `NSPersistentCloudKitContainer`, SwiftData | Not mirrored | Mirrored into the local store |
| `NSUbiquitousKeyValueStore` | Values not persisted | Persisted across launches |
| `URLForUbiquityContainerIdentifier:` | `nil` | Local container folder |

## Contents

- [Features](#features)
- [Quick start](#quick-start)
- [Simulating other devices](#simulating-other-devices)
- [How it works](#how-it-works)
- [Limitations](#limitations)
- [Configuration](#configuration)
- [Data layout](#data-layout)
- [Tests](#tests)
- [Project layout](#project-layout)

## Features

| Area | API | Status |
|---|---|---|
| CloudKit | `CKContainer`, `CKDatabase`, every `CKOperation` | Yes |
| CloudKit, Swift | `async/await`: `modifyRecords`, `records(matching:)`, `recordZoneChanges`, ... | Yes |
| Sync | `CKSyncEngine` | Yes, including changes from other devices |
| Core Data | `NSPersistentCloudKitContainer` | Yes: export, import, schema setup |
| SwiftData | `ModelConfiguration(cloudKitDatabase:)` | Yes |
| Sharing | `CKShare`, participants, share metadata, shared database | Yes (loopback, see below) |
| Push | Subscriptions, `didReceiveRemoteNotification` | From simulated devices |
| Key-value | `NSUbiquitousKeyValueStore` | Yes |
| iCloud Drive | `NSFileManager` ubiquity API, `NSURL` ubiquity values, `NSMetadataQuery` | Yes |

<details>
<summary><b>CloudKit coverage</b></summary>

- **Records**: all field types, `CKAsset` files, `CKReference` with `deleteSelf` cascades, `encryptedValues`
- **System fields**: `recordChangeTag`, creation and modification dates, creator
- **Save policies**: `ifServerRecordUnchanged`, `changedKeys`, `allKeys`
- **Conflicts**: real `serverRecordChanged` errors with server, client and ancestor records
- **Batches**: atomic saves roll back; more than 400 items per operation is `limitExceeded`
- **Limits**: a record over 1 MB (assets excluded) is `limitExceeded`
- **Queries**: `NSPredicate`, sort descriptors, `desiredKeys`, `resultsLimit` with cursors, `distanceToLocation`,
  tokenized `self contains`, case-insensitive string matching
- **Change feeds**: per-zone and per-database tokens, deletions included
- **Expired tokens**: a token the store didn't issue is reported expired, so "reset and refetch" runs
- **Subscriptions**: query, zone and database subscriptions fire for changes from simulated devices
- **Sharing**: `CKShare` on a record or a whole zone, participants and permissions, public links, share metadata,
  accepting a share, the shared database with read-only and read-write participants, leaving a share, the owner
  revoking it
- **Operations**: run in submission order; dependencies, `completionBlock`, `waitUntilFinished` and
  `cancel` behave as on the real framework
- **Callbacks**: a callback that blocks on a later operation doesn't deadlock the queue

</details>

<details>
<summary><b>Key-value and iCloud Drive coverage</b></summary>

- **Key-value store**: the real limits (1024 keys, 1 MiB per value, 1 MiB in total, keys up to 128 characters), an
  over-long key raises, a write over quota is rejected and reported as `QuotaViolationChange`, and an edit by
  another process arrives as `ServerChange`
- **Containers**: `URLForUbiquityContainerIdentifier:`, `ubiquityIdentityToken`, `NSUbiquitousItem...` resource values
- **Downloads**: `evict`, `startDownloading` and the `NotDownloaded` / `Downloading` / `Current` states, kept across launches
- **iOS 26**: `pauseSync`, `resumeSync`, `fetchLatestRemoteVersion`, `uploadLocalVersion`
- **`NSMetadataQuery`**: scopes, predicates, live updates, `searchItems`, delegate replacement objects, value
  lists, grouping, batching interval
- **Coordination**: `NSFileCoordinator` and `NSFilePresenter` work on container items, including the eviction callback

</details>

## Quick start

Requires [Theos](https://theos.dev) with the iPhoneOS 16.5 SDK in `$THEOS/sdks`.

```sh
git clone https://github.com/matt-minev/Master-iCloud.git
cd Master-iCloud
make dylib        # -> MasteriCloud.dylib
```

1. Inject `MasteriCloud.dylib` into the app (Sideloadly, `insert_dylib`, your own tooling)
2. Launch the app

> [!WARNING]
> Only inject into builds that **don't** have the iCloud entitlement. Master iCloud replaces iCloud
> unconditionally, so in an entitled build it would shadow the real one.

## Simulating other devices

An app only hears about changes made elsewhere through push notifications, and there is no elsewhere here.
A simulated device fills in: it applies a change to the local store, then sends the app the notifications
that iCloud would have sent for its subscriptions. They arrive the way a real push does:

- `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
- `CKSyncEngine`, `NSPersistentCloudKitContainer` and SwiftData, which refresh on their own
- the notification center, for alerts, sounds and badges (if the app has asked to post them)

Three ways to trigger it, all taking the same command.

A JSON file (one command, or an array) dropped in the app's container:

```sh
cat > "$APP_DOCUMENTS/MasteriCloud/Inbox/001.json" <<'JSON'
{ "op": "save", "zone": "Notes", "type": "Note", "name": "n1", "fields": { "title": "Edited elsewhere" } }
JSON
```

A notification, or the exported function:

```swift
NotificationCenter.default.post(name: Notification.Name("MasteriCloudRemoteCommand"), object: nil,
                                userInfo: ["op": "delete", "zone": "Notes", "name": "n1"])

let simulate = unsafeBitCast(dlsym(RTLD_DEFAULT, "MasteriCloudSimulateRemoteChange"),
                             to: (@convention(c) (NSDictionary) -> NSDictionary).self)
simulate(["op": "createZone", "zone": "Archive"])
```

| `op` | Does | Other keys |
|---|---|---|
| `save` | Creates or updates a record | `zone`, `type`, `name`, `fields`, `parent`, `database`, `container` |
| `delete` | Deletes a record | `zone`, `name` |
| `createZone`, `deleteZone` | Zone changes | `zone` |
| `notify` | Sends a subscription's notification without a change | `subscription` |
| `push` | Delivers a raw payload | `payload` (`ck` and `aps` dictionaries) |

`database` is `private` (default), `public` or `shared`. Field values are JSON; for the types JSON lacks use
`{"$date": "2026-01-01T00:00:00Z"}`, `{"$ref": "record name"}`, `{"$data": "<base64>"}`,
`{"$location": {"latitude": 1, "longitude": 2}}` and `{"$asset": {"text": "contents"}}`.
Processed files move to `Inbox/Done/` next to a `.result.json`. The device's own writes never notify it, as with iCloud.

## How it works

```mermaid
flowchart LR
    App -->|CloudKit, key-value, iCloud Drive calls| Hooks[Hooked classes]
    Hooks --> Core[Master iCloud]
    Core --> Store[("Documents/MasteriCloud")]
```

Hooks are Objective-C runtime method replacement only. Core Data and SwiftData need none: their own CloudKit
mirroring runs unchanged on top of the local CloudKit store.

| Target | Replaced with | Why |
|---|---|---|
| `+[CKContainer defaultContainer]`, `+containerWithIdentifier:` | `MCIContainer` / `MCIDatabase` runtime subclasses | The real initialisers throw `CKException` without the entitlement |
| `CKOperation` `-start` `-main` and lifecycle | Executor on the local store, plain `NSOperation` semantics | Operations normally go to `cloudd` over XPC |
| `-[CKContainer implementation]`, `-[CKDatabase implementation]` | Grafted `CKContainerImplementation` / `CKDatabaseImplementation` subclasses | Apple's Swift code (`async` API, `CKSyncEngine`) calls these |
| Account info, container ID, push environment, network endpoint | Answered directly | The real answers come from `cloudd` over XPC, which an unentitled app can't reach (one of them blocks forever) |
| `-[CKNotificationListener _registerForSubscriptionWithID:...]` | Wrapped, only to remember the listener | Simulated pushes reach `CKSyncEngine` and Core Data through it |
| The shared database | `MCISharedDatabaseStore`, a view onto the private store | Accepting a share is a loopback: the owner and the participant are the same local user |
| `NSUbiquitousKeyValueStore` | `MCIKeyValueStore` | Plist-backed, real store semantics |
| `NSFileManager` ubiquity API, `NSURL` ubiquity resource keys | Local container folders | |
| `NSMetadataQuery` (ubiquitous scopes only) | Directory scanner with live updates | |

<details>
<summary><b>Hooking constraints</b></summary>

- Logos **internal generator** (`LOGOS_DEFAULT_GENERATOR := internal`): `%hook` expands to `class_replaceMethod`
- No Substrate, no inline patching, no offset hooks, no `MSHookFunction`
- C functions, if one is ever needed, go through fishhook (nothing needs it today)
- Links only `Foundation`, `CoreFoundation` and a **weak** `CloudKit`, plus system basics

Check it yourself:

```sh
nm -u MasteriCloud.dylib | grep -i -E "MSHook|substrate|rebind_symbols|mprotect|vm_protect"   # no output
```

</details>

## Limitations

Everything the OS offers to an app is covered except these. Nothing here stops an app from running.

| Not implemented | Why |
|---|---|
| Sync between devices | By design: nothing leaves the device. Other devices are [simulated](#simulating-other-devices) |
| The sheet of `UICloudSharingController` | Not needed. The system draws it in another process, which closes it for an app without iCloud entitlements. The sharing API underneath (`CKShare`, invitations, accepting) works in code |
| Access requests (`CKShare.allowsAccessRequests`, iOS 26) | Not needed: it takes a second person asking |
| `NSFileVersion` conflict versions | There is no second device to create one. `addVersionOfItem` doesn't exist on iOS; the empty states are answered correctly |
| Key-value `InitialSyncChange`, `AccountChange` | They report a download in progress and an Apple account switch; there is no server and the account is fixed |
| `URLResourceValues.ubiquitousItemSupportedSyncControls` (Swift) | Apple's typed getter is always `nil`, locally or not. Read the raw value through `NSURL` |
| Rate limiting, quotas, network failures | Not simulated |

## Configuration

All optional. Set the environment variable, or add the same name as a key in the app's `Info.plist`.

| Environment variable | `Info.plist` key | Effect |
|---|---|---|
| `MASTERICLOUD_DISABLE=1` | `MasteriCloudDisabled` | Loads, does nothing |
| `MASTERICLOUD_VERBOSE=1` | `MasteriCloudVerbose` | Logs every call it handles |
| `MASTERICLOUD_QUIET=1` | `MasteriCloudQuiet` | No log output |
| `MASTERICLOUD_TRACE=1` | | Logs calls that fall through to real CloudKit code on a stand-in |
| `MASTERICLOUD_ROOT=/path` | | Store somewhere other than `Documents/MasteriCloud` |

`MASTERICLOUD_TRACE` is the debugging tool for a new iOS version: its output is the list of private calls
still to be answered.

## Data layout

```
Documents/MasteriCloud/
├── CloudKit/<container>/{private,public,shared}/
│   ├── database.plist
│   ├── subscriptions.plist
│   ├── shares.plist                            private: share URL token -> zone, share, root record
│   ├── accepted.plist                          shared: shares this user accepted
│   └── Zones/<zone>@<owner>/
│       ├── zone.plist
│       ├── Records/<record name>.ckrecord      one keyed archive per record
│       └── Assets/<record>/<field>.<id>/...    CKAsset files
├── CloudKit/<container>/notifications.plist    pushes delivered so far
├── Inbox/                                      drop JSON commands here (processed ones move to Done/)
├── KeyValueStore/default.plist
├── UbiquityState/state.plist                   evicted and paused iCloud Drive items
└── Ubiquity/<container>/Documents/...          the app's "iCloud Drive" folder
```

- Delete `Documents/MasteriCloud/` to reset everything
- Default container is `iCloud.<bundle id>`, so re-signing under another bundle id starts fresh

## Tests

Real apps in the iOS Simulator. The test apps have **no iCloud entitlement**, like a sideloaded app, and the
dylib is injected.

```sh
export MCI_SIM_DEVICE=<simulator udid> THEOS=~/theos
tests/run-all.sh             # build, run every suite, run every control
tests/run-all.sh cloudkit    # only suites whose name contains "cloudkit"
```

| Suite | Checks | Without the dylib |
|---|---|---|
| CloudKit (Objective-C + Swift) | 694 | Fails |
| `CKSyncEngine` | 20 | Fails |
| SwiftData | 9 | Fails |
| Key-value store | 116 | Fails |
| Key-value store, three real launches | 16 | Fails |
| iCloud Drive + `NSMetadataQuery` | 457 | Fails |
| iCloud Drive sync state, three real launches | 15 | Fails |

- A suite only counts if it passes **with** the dylib and fails **without** it
- Run one suite at a time per simulator: a backgrounded app is suspended, and that looks like a hang

## Project layout

```
Makefile        make dylib
Tweak.xm        installs the modules at load
src/Common      paths, logging, runtime helpers
src/CloudKit    store, shared-database view, operation engine, notifications, container/database stand-ins
src/KeyValue    NSUbiquitousKeyValueStore
src/Ubiquity    ubiquity containers, NSURL values, NSMetadataQuery
tests           simulator harness and test apps
```

## License

[MIT](LICENSE). iCloud and CloudKit are trademarks of Apple Inc.; this project isn't affiliated with Apple.
