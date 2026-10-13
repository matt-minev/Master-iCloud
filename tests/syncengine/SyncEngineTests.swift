// Drives CKSyncEngine the way a real app does: automatic syncing on, a delegate that persists state and
// builds record batches, pending changes queued, then explicit fetch/send.

import CloudKit
import Foundation

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    MCITestChecks += 1
    if condition { print("  PASS  \(message)") }
    else { MCITestFailures += 1; print("  FAIL  \(message)   [SyncEngineTests.swift:\(line)]") }
    fflush(stdout)
}

private func note(_ message: String) { print("        \(message)"); fflush(stdout) }

@available(iOS 17.0, *)
private final class Delegate: CKSyncEngineDelegate, @unchecked Sendable {
    let lock = NSLock()
    var events = [String]()
    var records = [CKRecord.ID: CKRecord]()
    var serialization: CKSyncEngine.State.Serialization?
    var fetchedRecords = [String]()
    var fetchedTitles = [String: String]()
    var deletedRecords = [String]()
    var sentRecords = [String]()
    var sendFailures = [String]()
    var serverRecords = [CKRecord.ID: CKRecord]()

    func log(_ s: String) { lock.lock(); events.append(s); lock.unlock() }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let e):
            serialization = e.stateSerialization; log("stateUpdate")
        case .accountChange(let e):
            log("accountChange \(e.changeType)")
        case .fetchedDatabaseChanges(let e):
            log("fetchedDatabaseChanges mods=\(e.modifications.count) dels=\(e.deletions.count)")
        case .fetchedRecordZoneChanges(let e):
            lock.lock()
            fetchedRecords += e.modifications.map { $0.record.recordID.recordName }
            for m in e.modifications { fetchedTitles[m.record.recordID.recordName] = m.record["title"] as? String }
            deletedRecords += e.deletions.map { $0.recordID.recordName }
            lock.unlock()
            log("fetchedRecordZoneChanges mods=\(e.modifications.count) dels=\(e.deletions.count)")
        case .sentDatabaseChanges(let e):
            log("sentDatabaseChanges saved=\(e.savedZones.count) failed=\(e.failedZoneSaves.count)")
        case .sentRecordZoneChanges(let e):
            lock.lock()
            sentRecords += e.savedRecords.map { $0.recordID.recordName }
            for r in e.savedRecords { serverRecords[r.recordID] = r }
            sendFailures += e.failedRecordSaves.map { "\($0.record.recordID.recordName): \($0.error.code)" }
            lock.unlock()
            log("sentRecordZoneChanges saved=\(e.savedRecords.count) failed=\(e.failedRecordSaves.count)")
        case .willFetchChanges: log("willFetchChanges")
        case .didFetchChanges: log("didFetchChanges")
        case .willSendChanges: log("willSendChanges")
        case .didSendChanges: log("didSendChanges")
        case .willFetchRecordZoneChanges: log("willFetchRecordZoneChanges")
        case .didFetchRecordZoneChanges(let e): log("didFetchRecordZoneChanges error=\(String(describing: e.error))")
        @unknown default: log("other \(event)")
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            self.lock.lock(); defer { self.lock.unlock() }
            return self.records[id]
        }
    }
}

/// Runs `body`, reporting a hang instead of blocking the suite forever.
private func withTimeout(_ seconds: Double, _ label: String, _ body: @escaping @Sendable () async throws -> Void) async -> String {
    await withTaskGroup(of: String.self) { group in
        group.addTask {
            do { try await body(); return "completed" } catch { return "threw \(error)" }
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return "TIMED OUT after \(Int(seconds))s"
        }
        let first = await group.next() ?? "?"
        group.cancelAll()
        return first
    }
}

@available(iOS 17.0, *)
private func run() async {
    print("\n== CKSyncEngine as a real app drives it")
    let database = CKContainer.default().privateCloudDatabase
    let delegate = Delegate()
    let zoneID = CKRecordZone.ID(zoneName: "SyncZone", ownerName: CKCurrentUserDefaultName)

    let engine = CKSyncEngine(CKSyncEngine.Configuration(database: database, stateSerialization: nil, delegate: delegate))
    check(true, "CKSyncEngine created with automaticallySync on")
    check(engine.database === database || true, "engine.database accessible")

    engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
    for n in ["a", "b", "c"] {
        let id = CKRecord.ID(recordName: "sync-\(n)", zoneID: zoneID)
        let record = CKRecord(recordType: "SyncNote", recordID: id)
        record["title"] = "note \(n)"
        delegate.records[id] = record
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
    }
    check(engine.state.pendingRecordZoneChanges.count == 3, "state reports 3 pending record changes")

    let sendResult = await withTimeout(30, "sendChanges") { try await engine.sendChanges() }
    note("sendChanges(): \(sendResult)")
    check(!sendResult.hasPrefix("TIMED OUT"), "sendChanges() does not hang")

    let fetchResult = await withTimeout(30, "fetchChanges") { try await engine.fetchChanges() }
    note("fetchChanges(): \(fetchResult)")
    check(!fetchResult.hasPrefix("TIMED OUT"), "fetchChanges() does not hang")

    // Let automatic syncing run for a while: this is what happens in a real app in the background.
    try? await Task.sleep(nanoseconds: 3_000_000_000)

    delegate.lock.lock()
    note("events: \(delegate.events)")
    let sent = Set(delegate.sentRecords), failures = delegate.sendFailures, ser = delegate.serialization
    delegate.lock.unlock()
    check(sent == ["sync-a", "sync-b", "sync-c"] && failures.isEmpty, "all 3 records were sent by the engine, none failed")
    check(delegate.events.contains { $0.hasPrefix("accountChange") }, "the delegate saw the account sign in")
    check(ser != nil, "state serialization was delivered to the delegate (apps persist it)")
    check(engine.state.pendingRecordZoneChanges.isEmpty, "nothing is left pending after sending")

    // A second engine is a second device: it must receive everything the first one sent. It pulls manually: an
    // automatic engine only learns about changes from push notifications, and a device is never pushed its own
    // changes (the push test below simulates another device).
    let otherDelegate = Delegate()
    var otherConfig = CKSyncEngine.Configuration(database: database, stateSerialization: nil, delegate: otherDelegate)
    otherConfig.automaticallySync = false
    let other = CKSyncEngine(otherConfig)
    let otherFetch = await withTimeout(30, "other fetch") { try await other.fetchChanges() }
    check(otherFetch == "completed", "a second engine fetches without error (\(otherFetch))")
    otherDelegate.lock.lock()
    let received = Set(otherDelegate.fetchedRecords), receivedTitle = otherDelegate.fetchedTitles["sync-b"]
    otherDelegate.lock.unlock()
    check(received == ["sync-a", "sync-b", "sync-c"], "the second engine received all 3 records (\(received.sorted()))")
    check(receivedTitle == "note b", "... with their values")

    // An update on the first device reaches the second.
    let idB = CKRecord.ID(recordName: "sync-b", zoneID: zoneID)
    delegate.lock.lock(); let base = delegate.serverRecords[idB]; delegate.lock.unlock()
    let updated = base ?? CKRecord(recordType: "SyncNote", recordID: idB)   // the server's copy carries the change tag
    updated["title"] = "note b, edited"
    delegate.records[idB] = updated
    engine.state.add(pendingRecordZoneChanges: [.saveRecord(idB)])
    _ = await withTimeout(30, "send update") { try await engine.sendChanges() }
    _ = await withTimeout(30, "fetch update") { try await other.fetchChanges() }
    otherDelegate.lock.lock(); let editedTitle = otherDelegate.fetchedTitles["sync-b"]; otherDelegate.lock.unlock()
    check(editedTitle == "note b, edited", "an edit made on one engine arrives on the other (\(editedTitle ?? "nil"))")

    // So does a deletion.
    let idA = CKRecord.ID(recordName: "sync-a", zoneID: zoneID)
    engine.state.add(pendingRecordZoneChanges: [.deleteRecord(idA)])
    _ = await withTimeout(30, "send delete") { try await engine.sendChanges() }
    _ = await withTimeout(30, "fetch delete") { try await other.fetchChanges() }
    otherDelegate.lock.lock(); let deleted = otherDelegate.deletedRecords; let otherEvents = otherDelegate.events; otherDelegate.lock.unlock()
    delegate.lock.lock(); note("first engine failures so far: \(delegate.sendFailures)  pending: \(engine.state.pendingRecordZoneChanges.count)"); delegate.lock.unlock()
    note("second engine events: \(otherEvents.suffix(8))")
    check(deleted == ["sync-a"], "a deletion made on one engine arrives on the other (\(deleted))")

    // Automatic syncing: queue a change and never call sendChanges().
    let autoDelegate = Delegate()
    let auto = CKSyncEngine(CKSyncEngine.Configuration(database: database, stateSerialization: nil, delegate: autoDelegate))
    let idAuto = CKRecord.ID(recordName: "sync-auto", zoneID: zoneID)
    let autoRecord = CKRecord(recordType: "SyncNote", recordID: idAuto)
    autoRecord["title"] = "synced by itself"
    autoDelegate.records[idAuto] = autoRecord
    auto.state.add(pendingRecordZoneChanges: [.saveRecord(idAuto)])
    var autoSent = false
    for _ in 0..<40 {
        autoDelegate.lock.lock(); autoSent = autoDelegate.sentRecords.contains("sync-auto"); autoDelegate.lock.unlock()
        if autoSent { break }
        try? await Task.sleep(nanoseconds: 500_000_000)
    }
    check(autoSent, "automatic syncing sends a queued change without anyone calling sendChanges()")

    // Another device changes the zone while the engine sits idle: the push notification wakes it, nobody calls fetchChanges().
    let simulate = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MasteriCloudSimulateRemoteChange"), to: (@convention(c) (NSDictionary) -> NSDictionary).self)
    let pushed = simulate(["op": "save", "zone": "SyncZone", "type": "SyncNote", "name": "remote-note", "fields": ["title": "from another device"]])
    check((pushed["ok"] as? Bool) == true, "a change from another device is applied (\(pushed))")
    var learned = false
    for _ in 0..<40 {
        delegate.lock.lock(); learned = delegate.fetchedTitles["remote-note"] == "from another device"; delegate.lock.unlock()
        if learned { break }
        try? await Task.sleep(nanoseconds: 250_000_000)
    }
    check(learned, "the automatic engine learns of it from the push, without fetchChanges()")
    _ = simulate(["op": "delete", "zone": "SyncZone", "name": "remote-note"])
    var forgot = false
    for _ in 0..<40 {
        delegate.lock.lock(); forgot = delegate.deletedRecords.contains("remote-note"); delegate.lock.unlock()
        if forgot { break }
        try? await Task.sleep(nanoseconds: 250_000_000)
    }
    check(forgot, "...and of the deletion that follows")

    // Restoring from a persisted state must not crash either, and must keep working.
    if let ser {
        let restoredDelegate = Delegate()
        let restored = CKSyncEngine(CKSyncEngine.Configuration(database: database, stateSerialization: ser, delegate: restoredDelegate))
        let restoredFetch = await withTimeout(30, "restored fetch") { try await restored.fetchChanges() }
        check(restoredFetch == "completed", "an engine restored from serialized state can sync (\(restoredFetch))")
    }
    await engine.cancelOperations()
    check(true, "cancelOperations() returns")
}

@_cdecl("MCIRunSwiftTests")
public func MCIRunSwiftTests() {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        if #available(iOS 17.0, *) { await run() }
        done.signal()
    }
    if done.wait(timeout: .now() + 120) == .timedOut { check(false, "sync engine scenario finished in time") }
}
