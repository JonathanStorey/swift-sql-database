import Database
import Foundation
import Synchronization
import Testing

/// A service in memory, with what a REST or CloudKit one has: a version for each record, which a save must name, a feed of changes,
/// and the key of every save it took. It is reached only through a ``SyncableServer``, written as an app's would be: with
/// `import Database` and nothing more.
final class TestService: Sendable {
    typealias End = Database.Relationship.End

    /// One record. A service with columns keeps in it what its properties refer to.
    struct Record: Sendable {
        var json: String?
        var version: Int
        /// Its place in the feed.
        var sequence: Int
        var columns: [String: [End]] = [:]
        var tag: Data { Data(String(version).utf8) }
    }

    struct State: Sendable {
        var records: [End: Record] = [:]
        var sequence: Int = 0
        var answers: [UUID: Database.Upload.Answer] = [:]
        /// Every upload that came, in order.
        var log: [String] = []
        var fetches: Int = 0
        /// How many saves to take and then lose the answer of.
        var losses: Int = 0
        var refusals: [String: Database.Failure] = [:]
        /// Another device's change just before each save, so that none ever names the live version.
        var isContested: Bool = false
        /// Whether a relationship is removed from a column only of the version its tag names, as of any other value.
        var checksColumns: Bool = false
    }

    struct Offline: Error {}

    let state: Mutex<State> = Mutex(State())

    func with<R: Sendable>(_ body: @Sendable (inout State) throws -> R) rethrows -> R {
        try state.withLock { (state: inout State) throws -> R in try body(&state) }
    }

    /// Saves `json` as another device or an administrator does, or deletes the record for nil.
    func write(_ json: String?, type: String, id: String, columns: [String: [End]]? = nil) {
        with { (state: inout State) -> Void in state.write(json, to: End(type: type, id: id), columns: columns) }
    }

    func json(_ type: String, _ id: String) -> String? {
        with { (state: inout State) -> String? in state.records[End(type: type, id: id)]?.json }
    }

    /// Every upload since the last call.
    func log() -> [String] {
        with { (state: inout State) -> [String] in
            defer { state.log = [] }
            return state.log
        }
    }

    /// Takes `upload`, as a service with each relationship as a record, or with columns that must refer to records it has.
    func save(_ upload: Database.Upload, inColumns: Bool) throws -> Database.Upload.Answer {
        try with { (state: inout State) throws -> Database.Upload.Answer in
            let verb: String = switch upload.change { case .insert: "insert"; case .update: "update"; case .delete: "delete" }
            state.log.append("\(verb) \(upload.relationship?.property ?? upload.type)")
            if let answer: Database.Upload.Answer = state.answers[upload.key] { return answer }
            if let failure: Database.Failure = state.refusals[upload.id] { return .refused(failure) }
            let answer: Database.Upload.Answer = inColumns && upload.relationship != nil ? try state.relate(upload) : state.save(upload, checkingReferences: inColumns)
            if case .saved = answer { state.answers[upload.key] = answer }
            if state.losses > 0 {
                state.losses -= 1
                throw Offline()
            }
            return answer
        }
    }
}

extension TestService.State {
    mutating func write(_ json: String?, to end: TestService.End, columns: [String: [TestService.End]]? = nil) {
        sequence += 1
        var record: TestService.Record = records[end] ?? TestService.Record(version: 0, sequence: 0)
        record.json = json
        record.version += 1
        record.sequence = sequence
        if let columns { record.columns = columns }
        records[end] = record
    }

    fileprivate mutating func save(_ upload: Database.Upload, checkingReferences: Bool) -> Database.Upload.Answer {
        let end: TestService.End = TestService.End(type: upload.type, id: upload.id)
        if isContested { write(records[end]?.json ?? "{}", to: end) }
        let live: TestService.Record? = records[end]?.json == nil ? nil : records[end]
        switch upload.change {
        case .insert(let json):
            guard live == nil else { return .conflict }
            write(json, to: end)
        case .update(let json, let tag):
            guard live?.tag == tag else { return .conflict }
            write(json, to: end)
        case .delete(let tag):
            guard live?.tag == tag else { return .conflict }
            if checkingReferences {
                #expect(!records.values.contains { $0.json != nil && $0.columns.values.joined().contains(end) }, "\(end) was deleted while referred to.")
            }
            write(nil, to: end, columns: [:])
        }
        return .saved(tag: records[end]!.tag)
    }

    /// Changes the column of the source, whose version is then the relationship's.
    fileprivate mutating func relate(_ upload: Database.Upload) throws -> Database.Upload.Answer {
        let relationship: Database.Relationship = try #require(upload.relationship)
        // A source deleted by another device takes its columns with it.
        guard var source: TestService.Record = records[relationship.source] else {
            Issue.record("\(relationship.source) is not saved yet.")
            return .conflict
        }
        guard source.json != nil else { return .saved(tag: source.tag) }
        var column: [TestService.End] = (source.columns[relationship.property] ?? []).filter { $0 != relationship.target }
        if case .delete(let tag) = upload.change {
            guard !checksColumns || tag == source.tag else { return .conflict }
        } else {
            #expect(records[relationship.target] != nil, "\(relationship.target) is not saved yet.")
            if relationship.property == "author" { column = [] }
            column.append(relationship.target)
        }
        source.columns[relationship.property] = column
        write(source.json, to: relationship.source, columns: source.columns)
        return .saved(tag: records[relationship.source]!.tag)
    }
}

/// A server that keeps each relationship as a record, as one for CloudKit may.
struct RecordServer: SyncableServer {
    let service: TestService
    var name: String = "RecordServer"
    /// How many uploads it asks for at once.
    var limit: Int? = 1

    func fetchChanges(_ session: Database.Session) async throws {
        try await session.download(from: service) { (batch: inout Database.Batch, end: TestService.End, record: TestService.Record) throws -> Void in
            guard let json: String = record.json else { return try batch.delete(type: end.type, id: end.id, tag: record.tag) }
            try batch.insert(json: json, type: end.type, id: end.id, tag: record.tag)
        }
    }

    func sendChanges(_ session: Database.Session) async throws {
        for upload: Database.Upload in try await session.uploads(limit: limit) {
            let answer: Database.Upload.Answer = try service.save(upload, inColumns: false)
            try await session.transaction { try $0.insert(answer, for: upload) }
        }
    }
}

/// A server that keeps what a book refers to in columns of it, `author_id` and `tag_ids`, as one for SQL may. It lives on the main
/// actor, as an app's own model may.
@MainActor final class ColumnServer: SyncableServer {
    let service: TestService
    private(set) var starts: Int = 0
    private(set) var session: Database.Session?

    init(service: TestService) { self.service = service }

    func start(_ session: Database.Session) async throws {
        starts += 1
        self.session = session
    }

    func fetchChanges(_ session: Database.Session) async throws {
        try await session.download(from: service) { (batch: inout Database.Batch, end: TestService.End, record: TestService.Record) throws -> Void in
            guard let json: String = record.json else { return try batch.delete(type: end.type, id: end.id, tag: record.tag) }
            try batch.insert(json: json, type: end.type, id: end.id, tag: record.tag)
            for (property, targets): (String, [TestService.End]) in record.columns {
                try batch.insert(targets, replacing: property, of: end, added: Date(), tag: record.tag)
            }
        }
    }

    func sendChanges(_ session: Database.Session) async throws {
        for upload: Database.Upload in try await session.uploads(limit: 1) {
            let answer: Database.Upload.Answer = try service.save(upload, inColumns: true)
            try await session.transaction { try $0.insert(answer, for: upload) }
        }
    }
}

extension Database.Session {
    /// Saves every record of `service` that changed since the token, each as `insert` gives it to the batch.
    func download(from service: TestService, _ insert: @Sendable (inout Database.Batch, TestService.End, TestService.Record) throws -> Void) throws {
        let start: Int = try token.map { Int(String(decoding: $0, as: UTF8.self)) ?? 0 } ?? 0
        let (records, sequence): ([(TestService.End, TestService.Record)], Int) = service.with { (state: inout TestService.State) -> ([(TestService.End, TestService.Record)], Int) in
            state.fetches += 1
            return (state.records.filter { $0.value.sequence > start }.map { ($0.key, $0.value) }.sorted { $0.1.sequence < $1.1.sequence }, state.sequence)
        }
        try transaction { (batch: inout Database.Batch) throws -> Void in
            for (end, record): (TestService.End, TestService.Record) in records { try insert(&batch, end, record) }
            batch.insert(token: Data(String(sequence).utf8))
        }
    }
}
