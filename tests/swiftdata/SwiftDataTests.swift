import Foundation
import SwiftData
import CloudKit

@Model
final class Journal {
    var title: String = ""
    var body: String = ""
    var created: Date = Date()
    init(title: String, body: String) { self.title = title; self.body = body }
}

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    MCITestChecks += 1
    if condition { print("  PASS  \(message)") }
    else { MCITestFailures += 1; print("  FAIL  \(message)   [SwiftDataTests.swift:\(line)]") }
    fflush(stdout)
}

@available(iOS 17.0, *)
@MainActor
private func run() async {
    print("\n== SwiftData with a CloudKit database")
    let schema = Schema([Journal.self])
    let storeURL = URL.temporaryDirectory.appending(path: "swiftdata-\(UUID().uuidString).store")

    // The two common ways apps ask for iCloud sync.
    for (label, database) in [("explicit private container", ModelConfiguration.CloudKitDatabase.private("iCloud.com.example.journal")),
                              ("automatic", ModelConfiguration.CloudKitDatabase.automatic)] {
        let url = storeURL.deletingLastPathComponent().appending(path: "\(label.replacingOccurrences(of: " ", with: "-")).store")
        let configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: database)
        do {
            let container = try ModelContainer(for: schema, configurations: [configuration])
            check(true, "ModelContainer created (\(label))")
            let context = container.mainContext
            context.insert(Journal(title: "first", body: "saved through SwiftData"))
            context.insert(Journal(title: "second", body: "also saved"))
            try context.save()
            let found = try context.fetch(FetchDescriptor<Journal>(sortBy: [SortDescriptor(\.title)]))
            check(found.map(\.title) == ["first", "second"], "data saved and read back (\(label))")
            check(FileManager.default.fileExists(atPath: url.path), "the store is a local file (\(label))")
        } catch {
            check(false, "ModelContainer (\(label)) threw \(error)")
        }
    }

    // SwiftData syncs through Core Data's mirroring, which runs on the local CloudKit store: what the app saves is
    // exported as records, and what another device changes is imported.
    let containerID = "iCloud.com.example.journal"
    let url = storeURL.deletingLastPathComponent().appending(path: "mirrored-\(UUID().uuidString).store")
    let simulate = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MasteriCloudSimulateRemoteChange"), to: (@convention(c) (NSDictionary) -> NSDictionary).self)
    do {
        let configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .private(containerID))
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        context.insert(Journal(title: "exported by SwiftData", body: "body"))
        try context.save()

        let cloud = CKContainer(identifier: containerID).privateCloudDatabase
        var mirrorZone: CKRecordZone.ID?
        var exported: CKRecord?
        for _ in 0..<100 {
            if let zones = try? await cloud.allRecordZones(), let zone = zones.first(where: { $0.zoneID.zoneName.hasPrefix("com.apple.coredata") }) {
                mirrorZone = zone.zoneID
                if let changes = try? await cloud.recordZoneChanges(inZoneWith: zone.zoneID, since: nil) {
                    exported = changes.modificationResultsByID.values.compactMap { try? $0.get().record }.first { $0.recordType == "CD_Journal" }
                }
            }
            if exported != nil { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        check(exported?["CD_title"] as? String == "exported by SwiftData", "the saved model was exported as a CloudKit record (\(exported?.recordType ?? "none"))")

        if let mirrorZone, let exported {
            var fields = [String: Any]()
            for key in exported.allKeys() {
                let value = exported[key]
                if value is String || value is NSNumber { fields[key] = value }
                if let date = value as? Date { fields[key] = ["$date": date.timeIntervalSince1970] }
            }
            fields["CD_title"] = "from another device"
            let reply = simulate(["op": "save", "container": containerID, "zone": mirrorZone.zoneName, "type": "CD_Journal", "name": UUID().uuidString, "fields": fields])
            check((reply["ok"] as? Bool) == true, "a model created on another device is saved into the mirroring zone")
            var titles = [String]()
            for _ in 0..<100 {
                titles = ((try? context.fetch(FetchDescriptor<Journal>(sortBy: [SortDescriptor(\.title)]))) ?? []).map(\.title)
                if titles.contains("from another device") { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            check(titles.contains("from another device"), "SwiftData imports it (\(titles))")
        }
    } catch {
        check(false, "mirrored ModelContainer threw \(error)")
    }
}

@_cdecl("MCIRunSwiftTests")
public func MCIRunSwiftTests() {
    let done = DispatchSemaphore(value: 0)
    Task { @MainActor in
        if #available(iOS 17.0, *) { await run() }
        done.signal()
    }
    if done.wait(timeout: .now() + 90) == .timedOut { check(false, "SwiftData scenario finished in time") }
}
