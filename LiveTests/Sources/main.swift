import AppKit
import CloudKit
import Foundation

/// Asks real iCloud the questions that `CKRecordServer` depends on, and prints what it answers. It judges nothing.
///
/// Everything is in zones of its own, named `Probe…`, which it deletes at the end.

let container: CKContainer = CKContainer(identifier: "iCloud.com.jonathanstorey.example.SwiftRecordsLive")
let database: CKDatabase = container.privateCloudDatabase

typealias Changes = (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>], deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool)

/// An error in one line: its name by number, whether CloudKit says when to try again, and its message.
func describe(_ error: any Error) -> String {
    guard let error = error as? CKError else { return "\(type(of: error)) \(error)" }
    var parts: [String] = ["CKError \(error.code.rawValue)"]
    if let seconds: Double = error.retryAfterSeconds { parts.append("retryAfter \(seconds)") }
    if error.userInfo[CKErrorUserDidResetEncryptedDataKey] != nil { parts.append("encrypted data reset") }
    if let partial: [AnyHashable: any Error] = error.partialErrorsByItemID { parts.append("partial \(Set(partial.values.map { (error: any Error) -> Int in (error as? CKError)?.code.rawValue ?? -1 }))") }
    parts.append(error.userInfo["ServerErrorDescription"] as? String ?? error.localizedDescription)
    return parts.joined(separator: ", ")
}

func section(_ title: String) { print("\n## \(title)") }

/// Prints what `body` answers, or its error.
func ask(_ question: String, _ body: () async throws -> String) async {
    let start: ContinuousClock.Instant = .now
    do {
        let answer: String = try await body()
        print("- \(question): \(answer)  [\((ContinuousClock.now - start).formatted(.units(allowed: [.milliseconds])))]")
    } catch {
        print("- \(question): THROWS \(describe(error))  [\((ContinuousClock.now - start).formatted(.units(allowed: [.milliseconds])))]")
    }
}

/// A new record as the server would write it: each property's JSON in an encrypted field, and the server's own fields in plain ones.
func book(_ name: String, title: String, pages: Int? = 474, photo: URL? = nil, in zone: CKRecordZone.ID) -> CKRecord {
    let record: CKRecord = CKRecord(recordType: "ProbeBook", recordID: CKRecord.ID(recordName: name, zoneID: zone))
    fill(record, title: title, pages: pages)
    if let photo { record["photo"] = CKAsset(fileURL: photo) }
    return record
}

func fill(_ record: CKRecord, title: String, pages: Int? = 474) {
    record.encryptedValues["id"] = "7"
    record.encryptedValues["title"] = "\"\(title)\""
    record.encryptedValues["pages"] = pages.map { (pages: Int) -> String in String(pages) }
    record.encryptedValues["json"] = "{}"
    record["key"] = UUID().uuidString
    record["fields"] = ["id", "title", "pages", "json"]
}

/// What a device keeps as the tag, and the record it makes again from it.
func tag(of record: CKRecord) -> Data {
    let coder: NSKeyedArchiver = NSKeyedArchiver(requiringSecureCoding: true)
    record.encodeSystemFields(with: coder)
    coder.finishEncoding()
    return coder.encodedData
}

func record(from tag: Data) throws -> CKRecord {
    let coder: NSKeyedUnarchiver = try NSKeyedUnarchiver(forReadingFrom: tag)
    coder.requiresSecureCoding = true
    defer { coder.finishDecoding() }
    guard let record: CKRecord = CKRecord(coder: coder) else { throw CocoaError(.coderReadCorrupt) }
    return record
}

func show(_ record: CKRecord) -> String {
    let encrypted: [String] = record.encryptedValues.allKeys().sorted()
    let title: String = record.encryptedValues["title"] as? String ?? "nil"
    let pages: String = record.encryptedValues["pages"] as? String ?? "nil"
    return "title \(title), pages \(pages), photo \(record["photo"] == nil ? "nil" : "present"), key \(record["key"] == nil ? "nil" : "present"), allKeys \(record.allKeys().sorted()), encrypted keys \(encrypted)"
}

@discardableResult
func save(_ records: [CKRecord], deleting: [CKRecord.ID] = []) async throws -> (saveResults: [CKRecord.ID: Result<CKRecord, any Error>], deleteResults: [CKRecord.ID: Result<Void, any Error>]) {
    try await database.modifyRecords(saving: records, deleting: deleting, savePolicy: .ifServerRecordUnchanged, atomically: false)
}

/// Saves one record and returns what iCloud made of it, throwing its own error.
@discardableResult
func saveOne(_ record: CKRecord) async throws -> CKRecord {
    guard let result: Result<CKRecord, any Error> = try await save([record]).saveResults[record.recordID] else { throw CocoaError(.featureUnsupported) }
    return try result.get()
}

func fetch(in zone: CKRecordZone.ID, since token: CKServerChangeToken? = nil, keys: [String]? = nil, limit: Int? = nil) async throws -> Changes {
    try await database.recordZoneChanges(inZoneWith: zone, since: token, desiredKeys: keys, resultsLimit: limit)
}

func show(_ changes: Changes) -> String {
    let records: [String] = changes.modificationResultsByID.map { (id: CKRecord.ID, result: Result<CKDatabase.RecordZoneChange.Modification, any Error>) -> String in
        switch result {
        case .success(let modification): "\(id.recordName.prefix(40)) {\(show(modification.record))}"
        case .failure(let error): "\(id.recordName.prefix(40)) FAILS \(describe(error))"
        }
    }
    let deletions: [String] = changes.deletions.map { (deletion: CKDatabase.RecordZoneChange.Deletion) -> String in "\(deletion.recordID.recordName) of \(deletion.recordType)" }
    return "\(records.count) changed \(records.count > 3 ? "" : records.joined(separator: "; ")), deleted \(deletions), moreComing \(changes.moreComing)"
}

/// How many results there are of each kind.
func tally<T>(_ results: some Collection<Result<T, any Error>>) -> String {
    var counts: [String: Int] = [:]
    for result: Result<T, any Error> in results {
        switch result {
        case .success: counts["success", default: 0] += 1
        case .failure(let error): counts[describe(error), default: 0] += 1
        }
    }
    return counts.sorted { $0.key < $1.key }.map { "\($0.value) x \($0.key)" }.joined(separator: " | ")
}

func file(bytes: Int) throws -> URL {
    let url: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
    return url
}

func runDevelopment() async {
    let run: String = String(UUID().uuidString.prefix(8))
    let zone: CKRecordZone.ID = CKRecordZone.ID(zoneName: "Probe%20\(run)")
    let second: CKRecordZone.ID = CKRecordZone.ID(zoneName: "ProbeVolume\(run)")

    section("Account and zone")
    await ask("userRecordID is the same twice") {
        let first: CKRecord.ID = try await container.userRecordID()
        let again: CKRecord.ID = try await container.userRecordID()
        return "\(first == again)"
    }
    await ask("changes of a zone that was never made") { show(try await fetch(in: zone)) }
    await ask("save into a zone that was never made") { show(try await saveOne(book("ProbeBook:0", title: "No zone", in: zone))) }
    await ask("make the zone, its name percent-encoded") { tally(try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: []).saveResults.values) }
    await ask("make it again") { tally(try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: []).saveResults.values) }
    let subscription: CKRecordZoneSubscription = CKRecordZoneSubscription(zoneID: zone, subscriptionID: "Probe\(run)")
    let notification: CKSubscription.NotificationInfo = CKSubscription.NotificationInfo()
    notification.shouldSendContentAvailable = true
    subscription.notificationInfo = notification
    await ask("subscribe to the zone") { tally(try await database.modifySubscriptions(saving: [subscription], deleting: []).saveResults.values) }
    await ask("subscribe again") { tally(try await database.modifySubscriptions(saving: [subscription], deleting: []).saveResults.values) }
    await ask("changes of an empty zone") { show(try await fetch(in: zone)) }

    section("Saving, and a device's own changes")
    var token: CKServerChangeToken?
    var first: Data?
    await ask("save a record with a file, and fields named id, json, key and fields") {
        let saved: CKRecord = try await saveOne(book("ProbeBook:7", title: "Emma", photo: file(bytes: 50_000), in: zone))
        first = tag(of: saved)
        return "\(show(saved)), tag \(tag(of: saved).count) bytes"
    }
    await ask("own change arrives, straight away, with no token") {
        let changes: Changes = try await fetch(in: zone)
        token = changes.changeToken
        return show(changes)
    }
    var latest: Data? = first
    await ask("edit from the tag alone: a new title, pages set to nil, no photo named") {
        let edited: CKRecord = try record(from: first ?? Data())
        fill(edited, title: "Emma 2", pages: nil)
        let saved: CKRecord = try await saveOne(edited)
        latest = tag(of: saved)
        return show(saved)
    }
    await ask("own edit arrives since the token: title changed, pages gone, photo kept") { show(try await fetch(in: zone, since: token)) }
    await ask("ten edits, each fetched at once: how many arrive at the first try") {
        var seen: Int = 0, from: CKServerChangeToken? = try await fetch(in: zone).changeToken
        for index: Int in 1...10 {
            let edited: CKRecord = try record(from: latest ?? Data())
            fill(edited, title: "Edit \(index)")
            latest = tag(of: try await saveOne(edited))
            let changes: Changes = try await fetch(in: zone, since: from)
            from = changes.changeToken
            if case .success(let modification)? = changes.modificationResultsByID[edited.recordID], modification.record.encryptedValues["title"] as? String == "\"Edit \(index)\"" { seen += 1 }
        }
        return "\(seen) of 10"
    }

    section("Leaving files out")
    await ask("changes naming title, fields and key") { show(try await fetch(in: zone, keys: ["title", "fields", "key"])) }
    await ask("changes naming a field that no record ever had") { show(try await fetch(in: zone, keys: ["title", "fields", "neverSaved\(run)"])) }
    await ask("changes naming no field") { show(try await fetch(in: zone, keys: [])) }
    await ask("the record by id, only its photo") {
        let id: CKRecord.ID = CKRecord.ID(recordName: "ProbeBook:7", zoneID: zone)
        guard let record: CKRecord = try await database.records(for: [id], desiredKeys: ["photo"])[id]?.get() else { return "missing" }
        let size: Int? = try (record["photo"] as? CKAsset)?.fileURL.map { (url: URL) throws -> Int in try Data(contentsOf: url).count }
        return "\(show(record)), file \(size ?? -1) bytes"
    }
    await ask("the record by id, naming a field that no record ever had") {
        let id: CKRecord.ID = CKRecord.ID(recordName: "ProbeBook:7", zoneID: zone)
        return tally(try await database.records(for: [id], desiredKeys: ["title", "neverAsked\(run)"]).values)
    }

    section("Conflicts")
    await ask("save from an old tag") {
        let stale: CKRecord = try record(from: first ?? Data())
        fill(stale, title: "Stale")
        do {
            return "saved: \(show(try await saveOne(stale)))"
        } catch let error as CKError {
            return "\(describe(error)), server record: \(error.serverRecord.map(show) ?? "none")"
        }
    }
    await ask("save as new where a record exists") {
        do {
            return "saved: \(show(try await saveOne(book("ProbeBook:7", title: "New", in: zone))))"
        } catch let error as CKError {
            return "\(describe(error)), server record: \(error.serverRecord.map(show) ?? "none")"
        }
    }
    await ask("one conflict beside one good save, not atomic") {
        let stale: CKRecord = try record(from: first ?? Data())
        fill(stale, title: "Stale")
        return tally(try await save([stale, book("ProbeBook:8", title: "Good", in: zone)]).saveResults.values)
    }
    await ask("the same record twice in one request") {
        let one: CKRecord = book("ProbeBook:9", title: "Twice", in: zone), two: CKRecord = book("ProbeBook:9", title: "Twice 2", in: zone)
        return tally(try await save([one, two]).saveResults.values)
    }

    section("Deleting")
    await ask("delete a record that another device edited since") {
        token = try await fetch(in: zone).changeToken
        return tally(try await save([], deleting: [CKRecord.ID(recordName: "ProbeBook:7", zoneID: zone)]).deleteResults.values)
    }
    await ask("the deletion arrives") { show(try await fetch(in: zone, since: token)) }
    await ask("delete it again") { tally(try await save([], deleting: [CKRecord.ID(recordName: "ProbeBook:7", zoneID: zone)]).deleteResults.values) }
    await ask("delete one that never was") { tally(try await save([], deleting: [CKRecord.ID(recordName: "ProbeBook:never", zoneID: zone)]).deleteResults.values) }
    await ask("save an edit of the deleted record") {
        let edited: CKRecord = try record(from: latest ?? Data())
        fill(edited, title: "After deletion")
        return show(try await saveOne(edited))
    }
    await ask("read a deleted record by id") {
        tally(try await database.records(for: [CKRecord.ID(recordName: "ProbeBook:7", zoneID: zone)], desiredKeys: ["key"]).values)
    }
    await ask("save it as new") { show(try await saveOne(book("ProbeBook:7", title: "Back", in: zone))) }

    section("Names and types")
    // 256 characters, and the types `Probe.Line` and `ProbeBox<Int>`, raise an Objective-C exception before anything is sent.
    for (label, name): (String, String) in [
        ("a colon and percent signs", "ProbeBook:%22a%20b%22"), ("255 characters", "B:" + String(repeating: "a", count: 253)),
    ] {
        await ask("record name with \(label)") { _ = try await saveOne(book(name, title: "Name", in: zone)); return "saved" }
    }
    for type: String in ["Probe_Line"] {
        await ask("record type \(type)") {
            let record: CKRecord = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: "\(type.filter(\.isLetter)):1", zoneID: zone))
            record["key"] = "a"
            _ = try await saveOne(record)
            return "saved"
        }
    }
    for field: String in ["type", "name", "created", "modified", "Title", "parentID", "description", "hash", "self", "self_", "a1"] {
        await ask("encrypted field named \(field)") {
            let record: CKRecord = CKRecord(recordType: "ProbeFields", recordID: CKRecord.ID(recordName: "ProbeFields:\(field)", zoneID: zone))
            record.encryptedValues["title"] = "\"a\""
            record.encryptedValues[field] = "\"b\""
            let saved: CKRecord = try await saveOne(record)
            return "saved, \(saved.encryptedValues.allKeys().sorted())"
        }
    }
    await ask("a field first saved encrypted, now plain") {
        let record: CKRecord = CKRecord(recordType: "ProbeBook", recordID: CKRecord.ID(recordName: "ProbeBook:plain", zoneID: zone))
        record["title"] = "\"plain\""
        _ = try await saveOne(record)
        return "saved"
    }
    await ask("a list field that is empty") {
        let record: CKRecord = CKRecord(recordType: "ProbeBook", recordID: CKRecord.ID(recordName: "ProbeBook:empty", zoneID: zone))
        record["fields"] = [String]()
        _ = try await saveOne(record)
        return "saved"
    }

    section("Volume")
    await ask("make a second zone") { tally(try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: second)], deleting: []).saveResults.values) }
    for count: Int in [200, 400, 401] {
        await ask("save \(count) small records") {
            tally(try await save((0..<count).map { (index: Int) -> CKRecord in book("ProbeBook:\(count)-\(index)", title: "Volume", in: second) }).saveResults.values)
        }
    }
    for (count, size): (Int, Int) in [(10, 150_000), (20, 150_000), (4, 900_000), (1, 900_000), (1, 1_100_000)] {
        await ask("save \(count) records of \(size / 1_000) KB each") {
            tally(try await save((0..<count).map { (index: Int) -> CKRecord in book("ProbeBook:big\(count)-\(size)-\(index)", title: String(repeating: "x", count: size), in: second) }).saveResults.values)
        }
    }
    await ask("fetch the second zone in pages, without big titles") {
        var pages: [Int] = [], from: CKServerChangeToken?, more: Bool = true
        while more, pages.count < 20 {
            let changes: Changes = try await fetch(in: second, since: from, keys: ["key", "fields"])
            pages.append(changes.modificationResultsByID.count)
            (from, more) = (changes.changeToken, changes.moreComing)
        }
        return "pages of \(pages)"
    }
    await ask("fetch with a limit of 50") { show(try await fetch(in: second, keys: ["key"], limit: 50)) }

    section("Tokens and lost zones")
    await ask("a token of another zone") { show(try await fetch(in: second, since: token, keys: ["key"])) }
    await ask("delete the first zone") {
        token = try await fetch(in: zone).changeToken
        return tally(try await database.modifyRecordZones(saving: [], deleting: [zone]).deleteResults.values)
    }
    await ask("changes of the deleted zone since the token") { show(try await fetch(in: zone, since: token)) }
    await ask("save into the deleted zone") { show(try await saveOne(book("ProbeBook:7", title: "Lost zone", in: zone))) }
    await ask("make the zone again") { tally(try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: []).saveResults.values) }
    await ask("changes since the token of the zone before it") { show(try await fetch(in: zone, since: token)) }
    await ask("save with a tag of the zone before it") {
        let edited: CKRecord = try record(from: latest ?? Data())
        fill(edited, title: "Old tag")
        return show(try await saveOne(edited))
    }

    section("Cleaning up")
    await ask("delete the subscription") { tally(try await database.modifySubscriptions(saving: [], deleting: [subscription.subscriptionID]).deleteResults.values) }
    await ask("delete both zones") { tally(try await database.modifyRecordZones(saving: [], deleting: [zone, second]).deleteResults.values) }
}

/// What production answers for a record type, and nothing else, that its schema does not have. It refuses the record, so nothing is saved.
func runProduction() async {
    section("Production")
    await ask("save a record of a type that was never deployed, in the default zone") {
        let record: CKRecord = CKRecord(recordType: "ProbeNeverDeployed", recordID: CKRecord.ID(recordName: "ProbeNeverDeployed:1"))
        record["key"] = "a"
        _ = try await saveOne(record)
        let id: CKRecord.ID = record.recordID
        return "saved, and deleted again: \(tally(try await save([], deleting: [id]).deleteResults.values))"
    }
}

/// The questions that the first run raised, and the removal of every zone and subscription that a probe left behind.
func runFollowUp() async {
    let zone: CKRecordZone.ID = CKRecordZone.ID(zoneName: "ProbeMore\(UUID().uuidString.prefix(8))")
    let subscription: CKRecordZoneSubscription = CKRecordZoneSubscription(zoneID: zone, subscriptionID: zone.zoneName)
    let notification: CKSubscription.NotificationInfo = CKSubscription.NotificationInfo()
    notification.shouldSendContentAvailable = true
    subscription.notificationInfo = notification

    section("The size of a tag")
    await ask("make a zone and subscribe") {
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: [])
        return tally(try await database.modifySubscriptions(saving: [subscription], deleting: []).saveResults.values)
    }
    await ask("bytes as they are, and compressed") {
        let saved: CKRecord = try await saveOne(book("ProbeBook:\(UUID().uuidString)", title: "Size", in: zone))
        let data: Data = tag(of: saved)
        let sizes: [String] = try [("zlib", NSData.CompressionAlgorithm.zlib), ("lzfse", .lzfse), ("lz4", .lz4)].map { (name: String, algorithm: NSData.CompressionAlgorithm) throws -> String in
            "\(name) \(try (data as NSData).compressed(using: algorithm).count)"
        }
        let clock: ContinuousClock = ContinuousClock()
        let time: Duration = try clock.measure { for _ in 0..<1_000 { _ = try (data as NSData).compressed(using: .zlib) } }
        let back: Duration = try clock.measure { for _ in 0..<1_000 { _ = try record(from: data) } }
        return "\(data.count), \(sizes.joined(separator: ", ")), zlib \(time / 1_000) each, a record from a tag \(back / 1_000) each"
    }

    section("Is a subscription lost with its zone")
    await ask("subscriptions after the zone is deleted") {
        _ = try await database.modifyRecordZones(saving: [], deleting: [zone])
        let left: [CKSubscription] = try await database.allSubscriptions()
        return "\(left.contains { (left: CKSubscription) -> Bool in left.subscriptionID == subscription.subscriptionID } ? "kept" : "gone")"
    }
    await ask("subscribe to a zone that does not exist") { tally(try await database.modifySubscriptions(saving: [subscription], deleting: []).saveResults.values) }

    section("Cleaning up")
    await ask("delete every zone of a probe") {
        let zones: [CKRecordZone.ID] = try await database.allRecordZones().map(\.zoneID).filter { (zone: CKRecordZone.ID) -> Bool in zone.zoneName.hasPrefix("Probe") }
        guard !zones.isEmpty else { return "none left" }
        return "\(zones.map(\.zoneName)): \(tally(try await database.modifyRecordZones(saving: [], deleting: zones).deleteResults.values))"
    }
    await ask("delete every subscription of a probe") {
        let ids: [CKSubscription.ID] = try await database.allSubscriptions().map(\.subscriptionID).filter { (id: CKSubscription.ID) -> Bool in id.hasPrefix("Probe") }
        guard !ids.isEmpty else { return "none left" }
        return "\(ids): \(tally(try await database.modifySubscriptions(saving: [], deleting: ids).deleteResults.values))"
    }
}

/// Runs once the app has launched.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            setvbuf(stdout, nil, _IONBF, 0)
            let status: CKAccountStatus = (try? await container.accountStatus()) ?? .couldNotDetermine
            guard status == .available else {
                print("iCloud is not available (account status \(status.rawValue)).")
                exit(2)
            }
            if CommandLine.arguments.contains("production") {
                await runProduction()
            } else if CommandLine.arguments.contains("more") {
                await runFollowUp()
            } else {
                await runDevelopment()
            }
            exit(0)
        }
    }
}

let delegate: AppDelegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
