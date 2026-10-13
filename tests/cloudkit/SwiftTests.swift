// The modern Swift CloudKit API (async/await) is implemented inside CloudKit.framework itself.
// These tests prove it reaches the local store through CKDatabase.addOperation(_:).

import CloudKit
import Foundation

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    MCITestChecks += 1
    if condition {
        print("  PASS  \(message)")
    } else {
        MCITestFailures += 1
        print("  FAIL  \(message)   [SwiftTests.swift:\(line)]")
    }
    fflush(stdout)
}

private func section(_ name: String) {
    print("\n== \(name)")
    fflush(stdout)
}

private func ckError(_ error: Error) -> CKError.Code? {
    (error as? CKError)?.code
}

private func swiftContainerAndRecords() async {
    section("Swift async API: container, zones, records")
    let container = CKContainer.default()
    let db = container.privateCloudDatabase

    do {
        let status = try await container.accountStatus()
        check(status == .available, "accountStatus() async -> available")
        let user = try await container.userRecordID()
        check(!user.recordName.isEmpty, "userRecordID() async -> \(user.recordName)")
    } catch {
        check(false, "container async calls threw \(error)")
    }

    let zoneID = CKRecordZone.ID(zoneName: "SwiftZone", ownerName: CKCurrentUserDefaultName)
    do {
        let result = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        check(result.saveResults.count == 1, "modifyRecordZones(saving:deleting:) async")
        let zones = try await db.allRecordZones()
        check(zones.contains { $0.zoneID == zoneID }, "allRecordZones() async lists the new zone")
        let zone = try await db.recordZone(for: zoneID)
        check(zone.zoneID == zoneID, "recordZone(for:) async")
    } catch {
        check(false, "zone calls threw \(error)")
    }

    let id1 = CKRecord.ID(recordName: "swift-1", zoneID: zoneID)
    let id2 = CKRecord.ID(recordName: "swift-2", zoneID: zoneID)
    let r1 = CKRecord(recordType: "SwiftNote", recordID: id1)
    r1["title"] = "one"
    r1["rank"] = 1
    let r2 = CKRecord(recordType: "SwiftNote", recordID: id2)
    r2["title"] = "two"
    r2["rank"] = 2

    do {
        let saved = try await db.save(r1)
        check(saved.recordChangeTag != nil && saved["title"] as? String == "one", "save(_:) async returns the server record")
        let fetched = try await db.record(for: id1)
        check(fetched.recordChangeTag == saved.recordChangeTag, "record(for:) async")

        let batch = try await db.modifyRecords(saving: [r2], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
        let saveResult = batch.saveResults[id2]
        var savedTwo: CKRecord?
        if case .success(let record)? = saveResult { savedTwo = record }
        check(savedTwo != nil, "modifyRecords(saving:deleting:) async -> per-record Result.success")

        let many = try await db.records(for: [id1, id2, CKRecord.ID(recordName: "swift-missing", zoneID: zoneID)], desiredKeys: ["title"])
        var okCount = 0, missing = 0
        for (_, result) in many {
            switch result {
            case .success(let r): if r.allKeys() == ["title"] { okCount += 1 }
            case .failure(let e): if ckError(e) == .unknownItem { missing += 1 }
            }
        }
        check(okCount == 2 && missing == 1, "records(for:desiredKeys:) async -> 2 successes + 1 unknownItem")

        let query = CKQuery(recordType: "SwiftNote", predicate: NSPredicate(format: "rank >= %d", 1))
        query.sortDescriptors = [NSSortDescriptor(key: "rank", ascending: false)]
        let matches = try await db.records(matching: query, inZoneWith: zoneID, desiredKeys: nil, resultsLimit: 1)
        check(matches.matchResults.count == 1 && matches.queryCursor != nil, "records(matching:resultsLimit:) async returns a cursor")
        if let cursor = matches.queryCursor {
            let next = try await db.records(continuingMatchFrom: cursor)
            check(next.matchResults.count == 1 && next.queryCursor == nil, "records(continuingMatchFrom:) async finishes the query")
        }
        let legacy = try await db.perform(query, inZoneWith: zoneID)
        check(legacy.map { $0.recordID.recordName } == ["swift-2", "swift-1"], "perform(_:inZoneWith:) async (sorted)")

        // Conflict through the Swift API.
        let stale = fetched
        stale["title"] = "stale"
        _ = try await db.save({ () -> CKRecord in let u = try await db.record(for: id1); u["title"] = "updated"; return u }())
        do {
            _ = try await db.save(stale)
            check(false, "stale save should throw")
        } catch {
            check(ckError(error) == .serverRecordChanged, "stale save(_:) throws CKError.serverRecordChanged (got \(error))")
            if let ck = error as? CKError {
                check((ck.serverRecord?["title"] as? String) == "updated", "CKError.serverRecord is populated")
            }
        }

        do {
            _ = try await db.record(for: CKRecord.ID(recordName: "nope", zoneID: zoneID))
            check(false, "record(for:) of a missing record should throw")
        } catch {
            check(ckError(error) == .unknownItem, "record(for:) of a missing record throws CKError.unknownItem")
        }

        let deleted = try await db.deleteRecord(withID: id2)
        check(deleted == id2, "deleteRecord(withID:) async")
    } catch {
        check(false, "record calls threw \(error)")
    }

    // Change feeds with Swift's API.
    do {
        let changes = try await db.recordZoneChanges(inZoneWith: zoneID, since: nil)
        check(changes.modificationResultsByID.count == 1 && changes.deletions.count == 1, "recordZoneChanges(inZoneWith:since:) async (1 change, 1 deletion)")
        let later = try await db.recordZoneChanges(inZoneWith: zoneID, since: changes.changeToken)
        check(later.modificationResultsByID.isEmpty && later.deletions.isEmpty, "... and nothing newer")
        let dbChanges = try await db.databaseChanges(since: nil)
        check(dbChanges.modifications.contains { $0.zoneID == zoneID }, "databaseChanges(since:) async lists the zone")
    } catch {
        check(false, "change feed calls threw \(error)")
    }

    // Subscriptions.
    do {
        let sub = CKDatabaseSubscription(subscriptionID: "swift-sub")
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        sub.notificationInfo = info
        let saved = try await db.save(sub)
        check(saved.subscriptionID == "swift-sub", "save(_ subscription:) async")
        let all = try await db.allSubscriptions()
        check(all.contains { $0.subscriptionID == "swift-sub" }, "allSubscriptions() async")
        _ = try await db.deleteSubscription(withID: "swift-sub")
    } catch {
        check(false, "subscription calls threw \(error)")
    }
}

private func swiftSharing() async {
    section("Swift async API: sharing")
    let container = CKContainer.default()
    let priv = container.privateCloudDatabase
    let shared = container.sharedCloudDatabase
    do {
        let me = try await container.userRecordID()
        let zoneID = CKRecordZone.ID(zoneName: "SwiftShare", ownerName: CKCurrentUserDefaultName)
        _ = try await priv.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        let root = CKRecord(recordType: "Album", recordID: CKRecord.ID(recordName: "swift-root", zoneID: zoneID))
        root["title"] = "Swift album"
        let child = CKRecord(recordType: "Photo", recordID: CKRecord.ID(recordName: "swift-child", zoneID: zoneID))
        child["caption"] = "hello"
        child.parent = CKRecord.Reference(record: root, action: .none)
        _ = try await priv.modifyRecords(saving: [root, child], deleting: [])

        let participant = try await container.shareParticipant(forEmailAddress: "swift@example.com")
        check(participant.userIdentity.lookupInfo?.emailAddress == "swift@example.com", "shareParticipant(forEmailAddress:) async")
        participant.permission = .readWrite
        let storedRoot = try await priv.record(for: root.recordID)
        let share = CKShare(rootRecord: storedRoot)
        share.addParticipant(participant)
        let saved = try await priv.modifyRecords(saving: [storedRoot, share], deleting: [])
        guard let savedShare = try saved.saveResults[share.recordID]?.get() as? CKShare, let url = savedShare.url else {
            check(false, "the share saved with a URL")
            return
        }
        check(savedShare.owner.userIdentity.userRecordID == me, "modifyRecords saves a CKShare (owner is the signed-in user)")

        let metadata = try await container.shareMetadata(for: url)
        check(metadata.participantStatus == .pending && metadata.participantPermission == .readWrite, "shareMetadata(for:) async: pending, read-write")
        check(metadata.share.url == url && metadata.ownerIdentity.userRecordID == me, "...for this share, owned by the signed-in user")
        let batch = try await container.shareMetadatas(for: [url, URL(string: "https://www.icloud.com/share/missing")!])
        var found = 0, failed = 0
        for (_, outcome) in batch { if case .success = outcome { found += 1 } else { failed += 1 } }
        check(found == 1 && failed == 1, "shareMetadatas(for:) async: one found, one failed")
        let lookups = try await container.shareParticipants(forEmailAddresses: ["a@example.com", "b@example.com"])
        check(lookups.count == 2, "shareParticipants(forEmailAddresses:) async")
        let accepted = try await container.accept(metadata)
        check(accepted.currentUserParticipant?.acceptanceStatus == .accepted, "accept(_:) async")

        let sharedZoneID = CKRecordZone.ID(zoneName: "SwiftShare", ownerName: me.recordName)
        let zones = try await shared.allRecordZones()
        check(zones.map { $0.zoneID } == [sharedZoneID], "the shared database lists the accepted zone")
        let sharedChild = try await shared.record(for: CKRecord.ID(recordName: "swift-child", zoneID: sharedZoneID))
        check(sharedChild["caption"] as? String == "hello", "record(for:) async in the shared database")
        sharedChild["caption"] = "changed by participant"
        let resaved = try await shared.save(sharedChild)
        check(resaved["caption"] as? String == "changed by participant", "save(_:) async in the shared database")
        let ownersCopy = try await priv.record(for: child.recordID)
        check(ownersCopy["caption"] as? String == "changed by participant", "...which the owner sees")

        let changes = try await shared.recordZoneChanges(inZoneWith: sharedZoneID, since: nil)
        check(changes.modificationResultsByID.count >= 3, "recordZoneChanges async in the shared database (\(changes.modificationResultsByID.count))")
        let dbChanges = try await shared.databaseChanges(since: nil)
        check(dbChanges.modifications.contains { $0.zoneID == sharedZoneID }, "databaseChanges async reports the shared zone")

        let unknown = CKRecord(recordType: "Photo", recordID: CKRecord.ID(recordName: "swift-orphan", zoneID: sharedZoneID))
        do {
            _ = try await shared.save(unknown)
            check(false, "a record without a parent should be refused")
        } catch {
            check(ckError(error) == .permissionFailure, "a record outside the hierarchy throws CKError.permissionFailure (got \(error))")
        }

        _ = try await shared.deleteRecordZone(withID: sharedZoneID)
        let after = try await shared.allRecordZones()
        check(after.isEmpty, "deleteRecordZone(withID:) leaves the share")
        do {
            _ = try await container.shareMetadata(for: URL(string: "https://www.icloud.com/share/nope")!)
            check(false, "an unknown share URL should throw")
        } catch {
            check(true, "shareMetadata(for:) of an unknown share throws (\(ckError(error).map { String(describing: $0) } ?? "\(error)"))")
        }
    } catch {
        check(false, "sharing calls threw \(error)")
    }
}

@_cdecl("MCIRunSwiftTests")
public func MCIRunSwiftTests() {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        await swiftContainerAndRecords()
        await swiftSharing()
        done.signal()
    }
    if done.wait(timeout: .now() + 90) == .timedOut {
        check(false, "Swift tests finished in time")
    }
}
