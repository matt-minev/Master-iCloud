// The same APIs reached through the Swift overlay (URL / FileManager / NSMetadataQuery), which can take
// different paths into Foundation than Objective-C callers.
import Foundation

private func check(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    MCITestChecks += 1
    if condition {
        print("  PASS  \(message())")
    } else {
        MCITestFailures += 1
        print("  FAIL  \(message())   [SwiftTests.swift:\(line)]")
    }
    fflush(stdout)
}

private func onMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.sync(execute: block) }
}

@_cdecl("MCIRunSwiftUbiquityTests")
public func runSwiftUbiquityTests() {
    let fm = FileManager.default
    check(fm.ubiquityIdentityToken != nil, "Swift: ubiquityIdentityToken is non-nil")
    guard let container = fm.url(forUbiquityContainerIdentifier: nil) else {
        check(false, "Swift: url(forUbiquityContainerIdentifier: nil) returned nil")
        return
    }
    let documents = container.appendingPathComponent("Documents", isDirectory: true)
    try? fm.createDirectory(at: documents, withIntermediateDirectories: true)
    let file = documents.appendingPathComponent("swift.txt")
    try? "swift content".write(to: file, atomically: true, encoding: .utf8)

    // URL.resourceValues
    do {
        let values = try file.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemContainerDisplayNameKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey,
            .nameKey, .fileSizeKey,
        ])
        check(values.isUbiquitousItem == true, "Swift: URLResourceValues.isUbiquitousItem == true")
        check(values.ubiquitousItemDownloadingStatus == .current, "Swift: ubiquitousItemDownloadingStatus == .current")
        check(values.ubiquitousItemIsUploaded == true, "Swift: ubiquitousItemIsUploaded")
        check(values.ubiquitousItemIsUploading == false && values.ubiquitousItemIsDownloading == false, "Swift: not uploading / downloading")
        check(values.ubiquitousItemHasUnresolvedConflicts == false, "Swift: no unresolved conflicts")
        check(values.ubiquitousItemDownloadingError == nil && values.ubiquitousItemUploadingError == nil, "Swift: no transfer errors")
        check(values.ubiquitousItemContainerDisplayName?.isEmpty == false, "Swift: container display name \(values.ubiquitousItemContainerDisplayName ?? "nil")")
        check(values.name == "swift.txt" && values.fileSize == 13, "Swift: ordinary keys merge in (name=\(values.name ?? "nil"), size=\(values.fileSize ?? -1))")
    } catch {
        check(false, "Swift: resourceValues(forKeys:) threw \(error)")
    }
    do {
        let outside = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("swift-outside.txt")
        try "x".write(to: outside, atomically: true, encoding: .utf8)
        let values = try outside.resourceValues(forKeys: [.isUbiquitousItemKey, .nameKey])
        check(values.isUbiquitousItem != true && values.name == "swift-outside.txt", "Swift: file outside the containers is not ubiquitous")
        try? fm.removeItem(at: outside)
    } catch {
        check(false, "Swift: resourceValues for an outside URL threw \(error)")
    }
    var excluded = URLResourceValues()
    excluded.ubiquitousItemIsExcludedFromSync = true
    var mutableFile = file
    check((try? mutableFile.setResourceValues(excluded)) != nil, "Swift: setResourceValues(ubiquitousItemIsExcludedFromSync)")
    check((try? file.checkResourceIsReachable()) == true, "Swift: checkResourceIsReachable")
    check((try? documents.appendingPathComponent("nope.txt").checkResourceIsReachable()) == nil, "Swift: checkResourceIsReachable throws for a missing file")

    // Listings that prefetch ubiquity keys and are queried again per URL (the usual "show my iCloud documents" code).
    let listed = (try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey], options: [.skipsHiddenFiles])) ?? []
    check(listed.contains(where: { $0.lastPathComponent == "swift.txt" }), "Swift: contentsOfDirectory(at:includingPropertiesForKeys:) lists the file")
    let listedValues = listed.compactMap { try? $0.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]) }
    check(!listedValues.isEmpty && listedValues.allSatisfy { $0.isUbiquitousItem == true && $0.ubiquitousItemDownloadingStatus == .current }, "Swift: every listed URL answers ubiquity keys")
    var enumerated = 0
    if let enumerator = fm.enumerator(at: container, includingPropertiesForKeys: [.ubiquitousItemIsUploadedKey, .isDirectoryKey], options: []) {
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey])
            if values?.ubiquitousItemIsUploaded == true { enumerated += 1 }
        }
    }
    check(enumerated >= 2, "Swift: enumerator URLs answer ubiquity keys (\(enumerated))")

    // FileManager
    check(fm.isUbiquitousItem(at: file), "Swift: isUbiquitousItem(at:)")
    check((try? fm.startDownloadingUbiquitousItem(at: file)) != nil, "Swift: startDownloadingUbiquitousItem(at:)")
    check((try? fm.evictUbiquitousItem(at: file)) != nil, "Swift: evictUbiquitousItem(at:)")
    check((try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded, "Swift: an evicted item reports .notDownloaded")
    check((try? fm.startDownloadingUbiquitousItem(at: file)) != nil, "Swift: startDownloadingUbiquitousItem(at:) after evicting")
    var downloaded = false
    for _ in 0..<150 where !downloaded {
        downloaded = (try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .current
        if !downloaded { Thread.sleep(forTimeInterval: 0.1) }
    }
    check(downloaded, "Swift: the download finishes and the status becomes .current")
    var expiration: NSDate?
    let published = try? fm.url(forPublishingUbiquitousItemAt: file, expiration: &expiration)
    check(published != nil && expiration != nil, "Swift: url(forPublishingUbiquitousItemAt:expiration:)")
    let incoming = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("swift-incoming.txt")
    try? "incoming".write(to: incoming, atomically: true, encoding: .utf8)
    let destination = documents.appendingPathComponent("moved/swift-incoming.txt")
    check((try? fm.setUbiquitous(true, itemAt: incoming, destinationURL: destination)) != nil && fm.fileExists(atPath: destination.path), "Swift: setUbiquitous(true, ...)")
    do {
        try fm.setUbiquitous(true, itemAt: destination, destinationURL: incoming)
        check(false, "Swift: setUbiquitous(true) to an outside destination should throw")
    } catch {
        check(true, "Swift: setUbiquitous(true) to an outside destination throws")
    }
    try? fm.removeItem(at: documents.appendingPathComponent("moved"))

    // iOS 26 sync controls through the async Swift API.
    if #available(iOS 26.0, *) {
        let syncFile = documents.appendingPathComponent("swift-sync.txt")
        try? "sync".write(to: syncFile, atomically: true, encoding: .utf8)
        // The typed URLResourceValues.ubiquitousItemSupportedSyncControls getter casts an Any to a C option set that no
        // Objective-C object can be cast to (NSFileManagerSupportedSyncControls is not _ObjectiveCBridgeable), so it is
        // nil whatever the value is; the raw value is read through NSURL.
        let initial = try? syncFile.resourceValues(forKeys: [.ubiquitousItemIsSyncPausedKey])
        var rawControls: AnyObject?
        try? (syncFile as NSURL).getResourceValue(&rawControls, forKey: .ubiquitousItemSupportedSyncControlsKey)
        check((rawControls as? NSNumber)?.uintValue == (NSFileManagerSupportedSyncControls.pauseSync.rawValue | NSFileManagerSupportedSyncControls.failUploadOnConflict.rawValue), "Swift: NSURL.getResourceValue(.ubiquitousItemSupportedSyncControlsKey) is pauseSync | failUploadOnConflict")
        check(initial?.ubiquitousItemIsSyncPaused == false, "Swift: ubiquitousItemIsSyncPaused starts false")
        let finished = DispatchSemaphore(value: 0)
        var results: [String: Bool] = [:]
        Task {
            do {
                try await fm.pauseSyncForUbiquitousItem(at: syncFile)
                results["pause"] = true
                results["paused"] = (try? syncFile.resourceValues(forKeys: [.ubiquitousItemIsSyncPausedKey]).ubiquitousItemIsSyncPaused) == true
                let uploaded = try await fm.uploadLocalVersionOfUbiquitousItem(at: syncFile, withConflictResolutionPolicy: .conflictPolicyDefault)
                results["upload"] = uploaded.url.lastPathComponent == "swift-sync.txt"
                let latest = try await fm.fetchLatestRemoteVersionOfItem(at: syncFile)
                results["fetch"] = latest.url.lastPathComponent == "swift-sync.txt"
                try await fm.resumeSyncForUbiquitousItem(at: syncFile, with: .preserveLocalChanges)
                results["resume"] = (try? syncFile.resourceValues(forKeys: [.ubiquitousItemIsSyncPausedKey]).ubiquitousItemIsSyncPaused) == false
            } catch {
                results["error"] = true
                print("  note  Swift sync controls threw \(error)")
            }
            finished.signal()
        }
        check(finished.wait(timeout: .now() + 30) == .success, "Swift: the async sync-control calls complete")
        check(results["pause"] == true && results["paused"] == true, "Swift: try await pauseSyncForUbiquitousItem(at:)")
        check(results["upload"] == true, "Swift: try await uploadLocalVersionOfUbiquitousItem(at:withConflictResolutionPolicy:)")
        check(results["fetch"] == true, "Swift: try await fetchLatestRemoteVersionOfItem(at:)")
        check(results["resume"] == true && results["error"] == nil, "Swift: try await resumeSyncForUbiquitousItem(at:with:)")
        var failed = false
        let failure = DispatchSemaphore(value: 0)
        Task {
            do { try await fm.resumeSyncForUbiquitousItem(at: syncFile, with: .preserveLocalChanges) } catch { failed = true }
            failure.signal()
        }
        _ = failure.wait(timeout: .now() + 30)
        check(failed, "Swift: resuming an item that is not paused throws")
    }

    // NSUbiquitousKeyValueStore
    let store = NSUbiquitousKeyValueStore.default
    store.set("swift string", forKey: "swift.string")
    store.set(true, forKey: "swift.bool")
    store.set(Int64(1) << 40, forKey: "swift.int")
    store.set(2.5, forKey: "swift.double")
    store.set(["a", 1, true] as [Any], forKey: "swift.array")
    store.set(["k": "v"], forKey: "swift.dict")
    store.set(Data([1, 2, 3]), forKey: "swift.data")
    check(store.string(forKey: "swift.string") == "swift string", "Swift KVS: string")
    check(store.bool(forKey: "swift.bool") && !store.bool(forKey: "swift.missing"), "Swift KVS: bool, missing bool is false")
    check(store.longLong(forKey: "swift.int") == Int64(1) << 40 && store.longLong(forKey: "swift.missing") == 0, "Swift KVS: longLong")
    check(store.double(forKey: "swift.double") == 2.5, "Swift KVS: double")
    check(store.array(forKey: "swift.array")?.count == 3, "Swift KVS: array")
    check(store.dictionary(forKey: "swift.dict")?["k"] as? String == "v", "Swift KVS: dictionary")
    check(store.data(forKey: "swift.data") == Data([1, 2, 3]), "Swift KVS: data")
    check(store.object(forKey: "swift.missing") == nil && store.string(forKey: "swift.bool") == nil, "Swift KVS: missing / wrong type are nil")
    check(store.dictionaryRepresentation["swift.string"] as? String == "swift string", "Swift KVS: dictionaryRepresentation")
    check(store.synchronize(), "Swift KVS: synchronize")
    store.removeObject(forKey: "swift.string")
    check(store.string(forKey: "swift.string") == nil, "Swift KVS: removeObject")

    // NSMetadataQuery
    let query = NSMetadataQuery()
    query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
    query.predicate = NSPredicate(format: "%K LIKE '*.txt'", NSMetadataItemFSNameKey)
    query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSNameKey, ascending: true)]
    let finished = DispatchSemaphore(value: 0)
    let observer = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: nil) { _ in finished.signal() }
    var started = false
    onMain { started = query.start() }
    check(started, "Swift: NSMetadataQuery.start()")
    check(finished.wait(timeout: .now() + 15) == .success, "Swift: DidFinishGathering notification")
    let items = (query.results as? [NSMetadataItem]) ?? []
    let names = items.compactMap { $0.value(forAttribute: NSMetadataItemFSNameKey) as? String }
    check(names.contains("swift.txt"), "Swift: results contain swift.txt (\(names))")
    if let item = items.first(where: { ($0.value(forAttribute: NSMetadataItemFSNameKey) as? String) == "swift.txt" }) {
        check((item.value(forAttribute: NSMetadataItemURLKey) as? URL)?.lastPathComponent == "swift.txt", "Swift: URL attribute bridges to URL")
        check((item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.intValue == 13, "Swift: size attribute")
        check(item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String == NSMetadataUbiquitousItemDownloadingStatusCurrent, "Swift: downloading status attribute")
        check((item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date) != nil, "Swift: date attribute bridges to Date")
    }
    check(query.resultCount == items.count && query.result(at: 0) is NSMetadataItem, "Swift: resultCount / result(at:)")
    check((query.value(ofAttribute: NSMetadataItemFSNameKey, forResultAt: 0) as? String) == names.first, "Swift: value(ofAttribute:forResultAt:)")
    onMain { query.stop() }
    NotificationCenter.default.removeObserver(observer)
    check(query.isStopped, "Swift: stop()")
}
