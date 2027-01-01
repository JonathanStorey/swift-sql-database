import Database
import Foundation
import Synchronization
import Testing
import Versioning

/// A note, the value every scenario syncs: text that merges key by key, and a count of likes that merges by adding
/// both sides' changes, as a `Mergeable` type of its own.
struct Note: Codable, Equatable, Identifiable, Sendable {
    /// A count that merges by adding each side's change since the base, so likes on two devices both count.
    struct Likes: RawRepresentable, Codable, Equatable, Sendable, Mergeable {
        var rawValue: Int

        func merging(with theirs: Likes, from base: Likes) throws(MergeConflict) -> Likes {
            try merging(with: theirs, from: base, using: .rawValue(.sum()))
        }
    }

    var id: String
    var title: String
    var body: String
    var likes: Likes

    init(id: String, title: String, body: String = "", likes: Int = 0) {
        self.id = id
        self.title = title
        self.body = body
        self.likes = Likes(rawValue: likes)
    }
}

/// A server for scenarios, kept in memory: the records and the change feed that every ``TestDevice`` made with it syncs through,
/// as CloudKit or an HTTP service would serve them.
///
///     let server: TestServer = TestServer()
///     let phone: TestDevice = try TestDevice(server)
///     let mac: TestDevice = try TestDevice(server)
///     phone.insert(Note(id: "n1", title: "Groceries"))
///     try await phone.sync()
///     try await mac.sync()   // the mac now has the note
///
/// It is written as an app's own would be, with `import Database` and nothing more, and behaves as a real one does:
/// - Each record has a version, which its tag names. A save is taken only when it names the live version, or none for a new
///   record, so a device that missed a change must fetch and merge it first.
/// - A save sent again under a key it already took is answered as before.
/// - The feed gives each device every change since its token, its own uploads and all deletions included.
///
/// A scenario can write as another device or app version would, with ``write(_:id:type:columns:)``, refuse a save with
/// ``refuseNextSave(of:with:type:)``, act in the middle of a sync with ``whileFetching(_:)`` and ``whileSending(_:)``, which can
/// also throw ``Offline`` there, and make every request one that may fail with ``State/faults``.
///
/// It keeps the files of a value's assets by name, as a bucket for files would, and fails a scenario when a value it saves names one it
/// was never sent. ``State/files`` says how a device gets them back.
///
/// It keeps a relationship as a record like any other. ``ColumnServer`` keeps the same service's as columns.
final class TestServer: SyncableServer {
    /// A record's address: its type and its id, as uploads have them.
    typealias Key = Database.Relationship.End

    /// The record type of ``Note``.
    static let table: String = "Note"

    /// One record as the server keeps it.
    struct Record: Sendable {
        /// The record's JSON, or nil once deleted.
        var json: String?
        /// How many times the record was saved.
        var version: Int
        /// The record's place in the change feed.
        var sequence: Int
        /// What the properties of the record refer to, for a ``ColumnServer``.
        var columns: [String: [Key]] = [:]
        /// When the columns last changed.
        var related: Timestamp?
        var tag: Data { TestServer.tag(version) }
    }

    enum Files: Sendable {
        /// With their values, every time.
        case all
        /// One at a time, for the names a device does not have.
        case missing
        /// Not at all, as when a download of one failed.
        case none
    }

    /// Everything the server holds.
    struct State: Sendable {
        var records: [Key: Record] = [:]
        /// The last change's place in the feed, which is also the token a device holds after fetching it.
        var sequence: Int = 0
        /// Saves to refuse, once each.
        var refusals: [Key: Database.Upload.Answer] = [:]
        /// The answer to each save taken, by its key, so one sent again is answered as it was.
        var answers: [UUID: Database.Upload.Answer] = [:]
        /// How many saves were taken, so a scenario can tell that a sync sent nothing.
        var saves: Int = 0
        /// Every upload that came, in order, as in `"insert Note"`, or `"delete author"` for a relationship.
        var log: [String] = []
        /// Chooses, for each request, whether the network fails before it arrives or after it was served, one time in eight each.
        /// Nil for a network that never fails.
        var faults: SeededGenerator?
        /// Whether another device saves just before each upload, so that none ever names the live version.
        var isContested: Bool = false
        /// Whether a relationship is removed from a column only of the version its tag names, as of any other value.
        var checksColumns: Bool = false
        /// The bytes of each file, by the name that the JSON has for it.
        var blobs: [String: Data] = [:]
        /// How the files of the changes in a page are sent.
        var files: Files = .all
        /// How many files were sent here and there, so a scenario can tell that none went twice.
        var transfers: (up: Int, down: Int) = (up: 0, down: 0)
        /// What happens after the next page of changes, and while the next page of uploads is in flight.
        fileprivate var whileFetching: (@Sendable () throws -> Void)?
        fileprivate var whileSending: (@Sendable () throws -> Void)?

        /// Whether the network fails this time.
        fileprivate mutating func fails() -> Bool {
            guard var random: SeededGenerator = faults else { return false }
            defer { faults = random }
            return Int.random(in: 0..<8, using: &random) == 0
        }
    }

    /// The network is down, or lost an answer.
    struct Offline: Error {}

    let name: String
    /// How many uploads it asks for at once, nil for all.
    let limit: Int?
    /// How many changes it sends at once, nil for all.
    let pageSize: Int?
    private let state: Mutex<State> = Mutex(State())

    init(name: String = "TestServer", limit: Int? = nil, pageSize: Int? = nil) {
        self.name = name
        self.limit = limit
        self.pageSize = pageSize
    }

    /// The tag of `version`, and the token after the change `version` of the feed.
    static func tag(_ version: Int) -> Data { Data(String(version).utf8) }

    /// The number a tag or token names.
    static func version(_ tag: Data) -> Int { Int(String(decoding: tag, as: UTF8.self)) ?? 0 }

    /// Reads or changes what the server holds.
    func with<Result: Sendable>(_ body: @Sendable (inout State) throws -> Result) rethrows -> Result {
        try state.withLock { (state: inout State) throws -> Result in try body(&state) }
    }

    // MARK: SyncableServer

    func fetchChanges(_ session: Database.Session) async throws {
        try await fetchChanges(session) { (batch: inout Database.Batch, key: Key, record: Record, assets: [String: URL]) -> Void in
            if let json: String = record.json {
                batch.insert(json: json, type: key.type, id: key.id, tag: record.tag, assets: assets)
            } else {
                batch.delete(type: key.type, id: key.id, tag: record.tag)
            }
        }
    }

    func sendChanges(_ session: Database.Session) async throws {
        try await sendChanges(session, inColumns: false)
    }

    /// Saves every change since the session's token, a page at a time, each record as `insert` gives it to the batch.
    func fetchChanges(_ session: Database.Session, _ insert: @Sendable (inout Database.Batch, Key, Record, [String: URL]) -> Void) async throws {
        while true {
            let start: Int = try await session.token.map { (token: Data) -> Int in TestServer.version(token) } ?? 0
            if with({ $0.fails() }) { throw Offline() }
            let all: (changes: [(key: Key, record: Record)], token: Int) = changes(since: start)
            let page: [(key: Key, record: Record)] = Array(all.changes.prefix(pageSize ?? .max))
            let isLast: Bool = page.count == all.changes.count
            let token: Int = isLast ? all.token : page.last?.record.sequence ?? all.token
            let folder: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            var files: [[String: URL]] = []
            for (_, record): (Key, Record) in page { files.append(try await download(record, to: folder, for: session)) }
            let downloads: [[String: URL]] = files
            try await session.transaction { (batch: inout Database.Batch) throws -> Void in
                for ((key, record), assets): ((key: Key, record: Record), [String: URL]) in zip(page, downloads) { insert(&batch, key, record, assets) }
                batch.insert(token: TestServer.tag(token))
            }
            try with { (state: inout State) -> (@Sendable () throws -> Void)? in
                defer { state.whileFetching = nil }
                return state.whileFetching
            }?()
            if isLast { return }
        }
    }

    /// The names of the files in `json`, by property.
    static func assets(in json: String?) -> [String: String] {
        guard let json, json.contains(".asset"), let fields: [String: Any] = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return [:] }
        return fields.compactMapValues { (value: Any) -> String? in (value as? String).flatMap { $0.contains(".asset") ? $0 : nil } }
    }

    /// Writes the files of `record` to `folder`, as a download does, and returns them by property.
    private func download(_ record: Record, to folder: URL, for session: Database.Session) async throws -> [String: URL] {
        var files: [String: URL] = [:]
        for (property, name): (String, String) in TestServer.assets(in: record.json) {
            let mode: Files = with { $0.files }
            if mode == .none { continue }
            if mode == .missing, try await session.hasAsset(name) { continue }
            guard let bytes: Data = with({ $0.blobs[name] }) else { continue }
            if with({ $0.fails() }) { throw Offline() }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file: URL = folder.appending(path: UUID().uuidString)
            try bytes.write(to: file)
            files[property] = file
            with { $0.transfers.down += 1 }
        }
        return files
    }

    /// Sends one page of uploads, and saves the answers together.
    func sendChanges(_ session: Database.Session, inColumns: Bool) async throws {
        let answers: [(upload: Database.Upload, answer: Database.Upload.Answer)] = try await session.uploads(limit: limit).map { (upload: Database.Upload) throws -> (upload: Database.Upload, answer: Database.Upload.Answer) in
            (upload: upload, answer: try save(upload, inColumns: inColumns))
        }
        try with { (state: inout State) -> (@Sendable () throws -> Void)? in
            defer { state.whileSending = nil }
            return state.whileSending
        }?()
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            for (upload, answer): (Database.Upload, Database.Upload.Answer) in answers { batch.insert(answer, for: upload) }
        }
    }

    // MARK: What the service does

    /// Every change after `token`, oldest first, and the token that follows them.
    func changes(since token: Int) -> (changes: [(key: Key, record: Record)], token: Int) {
        with { (state: inout State) -> (changes: [(key: Key, record: Record)], token: Int) in
            var changes: [(key: Key, record: Record)] = []
            for (key, record): (Key, Record) in state.records where record.sequence > token { changes.append((key: key, record: record)) }
            changes.sort { $0.record.sequence < $1.record.sequence }
            return (changes: changes, token: state.sequence)
        }
    }

    /// Takes `upload`, or says why not. With `inColumns`, a relationship is a column of its source, which must refer to records
    /// the service has.
    /// - Throws: ``Offline`` when the network fails, whether `upload` was saved or not.
    func save(_ upload: Database.Upload, inColumns: Bool = false) throws -> Database.Upload.Answer {
        let assets: [String: Data] = try upload.assets.mapValues { (file: URL) throws -> Data in try Data(contentsOf: file) }
        return try with { (state: inout State) throws -> Database.Upload.Answer in
            if state.fails() { throw Offline() }
            state.transfers.up += assets.count
            let verb: String = switch upload.change { case .insert: "insert"; case .update: "update"; case .delete: "delete" }
            state.log.append("\(verb) \(upload.relationship?.property ?? upload.type)")
            if let answer: Database.Upload.Answer = state.answers[upload.key] { return answer }
            if let refusal: Database.Upload.Answer = state.refusals.removeValue(forKey: Key(type: upload.type, id: upload.id)) { return refusal }
            let names: [String: String] = switch upload.change {
            case .insert(let json), .update(let json, _): TestServer.assets(in: json)
            case .delete: [:]
            }
            for (property, bytes): (String, Data) in assets {
                if let name: String = names[property] { state.blobs[name] = bytes } else { Issue.record("\(property) of \(upload.id) has a file but no name.") }
            }
            let answer: Database.Upload.Answer = inColumns && upload.relationship != nil ? try state.relate(upload) : state.save(upload, inColumns: inColumns)
            if case .saved = answer {
                for (property, name): (String, String) in names where state.blobs[name] == nil { Issue.record("The file \(name) of \(property) was never sent.") }
                state.saves += 1
                state.answers[upload.key] = answer
            }
            if state.fails() { throw Offline() }
            return answer
        }
    }

    // MARK: What a scenario injects

    /// Writes `json` as the record with `id`, or deletes it for nil, with no version check: another device, or
    /// another version of the app, saving first.
    func write(_ json: String?, id: String, type: String = TestServer.table, columns: [String: [Key]]? = nil) {
        with { (state: inout State) -> Void in state.write(json, to: Key(type: type, id: id), columns: columns) }
    }

    /// Refuses the next save of the record with `id`, as a service refuses one too large or not permitted.
    func refuseNextSave(of id: String, with refusal: Database.Upload.Answer, type: String = TestServer.table) {
        with { (state: inout State) -> Void in state.refusals[Key(type: type, id: id)] = refusal }
    }

    /// Calls `body` once a device has saved the next page of changes, before it asks for another or sends its own.
    func whileFetching(_ body: @escaping @Sendable () throws -> Void) {
        with { (state: inout State) -> Void in state.whileFetching = body }
    }

    /// Calls `body` once the server has saved the next page of uploads, before the device hears of it.
    func whileSending(_ body: @escaping @Sendable () throws -> Void) {
        with { (state: inout State) -> Void in state.whileSending = body }
    }

    // MARK: What a scenario checks

    /// The JSON of the record with `id`, or nil when the server does not have it or deleted it.
    func json(_ id: String, type: String = TestServer.table) -> String? {
        with { (state: inout State) -> String? in state.records[Key(type: type, id: id)]?.json }
    }

    /// The note with `id` as the server holds it.
    func note(_ id: String) throws -> Note? {
        guard let json: String = json(id) else { return nil }
        return try JSONDecoder().decode(Note.self, from: Data(json.utf8))
    }

    /// How many saves the server has taken.
    var saves: Int { with { (state: inout State) -> Int in state.saves } }

    /// Every record that is not deleted.
    var live: Set<Key> { with { (state: inout State) -> Set<Key> in Set(state.records.filter { $0.value.json != nil }.keys) } }

    /// The ids of every live note.
    var noteIDs: Set<String> { Set(live.filter { $0.type == TestServer.table }.map(\.id)) }

    /// Every upload since the last call.
    func log() -> [String] {
        with { (state: inout State) -> [String] in
            defer { state.log = [] }
            return state.log
        }
    }
}

extension TestServer.State {
    /// Saves `json` at `key` as its next version, or deletes it for nil. Its columns stay as they are when `columns` is nil.
    fileprivate mutating func write(_ json: String?, to key: TestServer.Key, columns: [String: [TestServer.Key]]? = nil) {
        sequence += 1
        var record: TestServer.Record = records[key] ?? TestServer.Record(version: 0, sequence: 0)
        record.json = json
        record.version += 1
        record.sequence = sequence
        if let columns {
            record.columns = columns
        }
        records[key] = record
    }

    fileprivate mutating func save(_ upload: Database.Upload, inColumns: Bool) -> Database.Upload.Answer {
        let key: TestServer.Key = TestServer.Key(type: upload.type, id: upload.id)
        if isContested { write(records[key]?.json ?? "{}", to: key) }
        // A deleted record has no live version: only a save as new may follow it.
        let live: Data? = records[key].flatMap { (record: TestServer.Record) -> Data? in record.json == nil ? nil : record.tag }
        let (json, tag): (String?, Data?) = switch upload.change {
        case .insert(let json): (json, nil)
        case .update(let json, let tag): (json, tag)
        case .delete(let tag): (nil, tag)
        }
        guard tag == live else { return .conflict }
        // What refers to it no longer does, as with `ON DELETE SET NULL`.
        if inColumns, json == nil {
            for (source, record): (TestServer.Key, TestServer.Record) in records where record.columns.values.joined().contains(key) {
                write(record.json, to: source, columns: record.columns.mapValues { (targets: [TestServer.Key]) -> [TestServer.Key] in targets.filter { $0 != key } })
            }
        }
        write(json, to: key, columns: json == nil ? [:] : nil)
        return .saved(tag: records[key]!.tag)
    }

    /// Changes the column of the source, whose version is then the relationship's.
    fileprivate mutating func relate(_ upload: Database.Upload) throws -> Database.Upload.Answer {
        let relationship: Database.Relationship = try #require(upload.relationship)
        // A source deleted by another device takes its columns with it.
        guard let source: TestServer.Record = records[relationship.source] else {
            Issue.record("\(relationship.source) is not saved yet.")
            return .conflict
        }
        guard source.json != nil else { return .saved(tag: source.tag) }
        var columns: [String: [TestServer.Key]] = source.columns
        var column: [TestServer.Key] = (columns[relationship.property] ?? []).filter { $0 != relationship.target }
        if case .delete(let tag) = upload.change {
            guard !checksColumns || tag == source.tag else { return .conflict }
        } else {
            #expect(records[relationship.target] != nil, "\(relationship.target) is not saved yet.")
            if relationship.property == "author" { column = [] }
            // One that another device deleted meanwhile is nothing to refer to.
            if records[relationship.target]?.json != nil { column.append(relationship.target) }
        }
        columns[relationship.property] = column
        records[relationship.source]!.related = max(source.related ?? relationship.timestamp, relationship.timestamp)
        write(source.json, to: relationship.source, columns: columns)
        return .saved(tag: records[relationship.source]!.tag)
    }
}

/// A server that keeps what a book refers to in columns of it, `author_id` and `tag_ids`, as one for SQL may. It lives on the main
/// actor, as an app's own model may.
@MainActor final class ColumnServer: SyncableServer {
    let service: TestServer

    init(service: TestServer) { self.service = service }

    func fetchChanges(_ session: Database.Session) async throws {
        try await service.fetchChanges(session) { (batch: inout Database.Batch, key: TestServer.Key, record: TestServer.Record, assets: [String: URL]) -> Void in
            guard let json: String = record.json else { return batch.delete(type: key.type, id: key.id, tag: record.tag) }
            batch.insert(json: json, type: key.type, id: key.id, tag: record.tag, assets: assets)
            // Every column, as an empty one says that the book no longer refers to anything.
            guard key.type == "ServerScenarios.Book" else { return }
            for property: String in ["author", "tags"] {
                batch.insert(record.columns[property] ?? [], replacing: property, of: key, timestamp: record.related ?? Timestamp(), tag: record.tag)
            }
        }
    }

    func sendChanges(_ session: Database.Session) async throws {
        try await service.sendChanges(session, inColumns: true)
    }
}
