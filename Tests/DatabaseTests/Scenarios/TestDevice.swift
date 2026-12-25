import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// A device in a scenario: an app's database, synced with a ``TestServer`` through ``Database/sync()``, and the app's own reads
/// and writes of notes.
///
///     try phone.edit(note: "n1") { $0.title = "Shopping" }
///     try await phone.sync()
///
/// A scenario can also take one step of a sync at a time, by the device's session: ``pull()``, ``push()``, and the halves of a
/// push, ``upload()`` and ``confirm(_:)``. So it can edit while an upload is in flight, lose an answer, or upload without a pull to
/// meet a conflict.
final class TestDevice: Sendable {
    /// One upload the server took, and its answer.
    typealias Upload = (upload: Database.Upload, answer: Database.Upload.Answer)

    let server: TestServer
    /// The database's file, or nil for a database in memory.
    let url: URL?
    /// The app's database, and the context the app edits in. Both are replaced by ``relaunch()``.
    ///
    /// An app edits in the main context, which merges every save whenever the main thread is free. So that a scenario
    /// plays the same each time, this one is not the main one, and a scenario says when it does so with `app.refresh()`.
    private let launch: Mutex<(database: Database, app: Database.Context)>

    /// The app's database, as of the current launch.
    var database: Database { launch.withLock { (launch: inout (database: Database, app: Database.Context)) -> Database in launch.database } }
    /// The context the app edits in, as of the current launch.
    var app: Database.Context { launch.withLock { (launch: inout (database: Database, app: Database.Context)) -> Database.Context in launch.app } }
    /// What the server works with, as of the current launch.
    var session: Database.Session { database.remote.withLock { (remote: inout (server: any SyncableServer, session: Database.Session)?) -> Database.Session in remote!.session } }

    /// A new device that syncs with `server`, its database the file at `url`, as an app's is, or an empty one in memory. Only a
    /// file has a write-ahead log, so only there do a context's reads not wait on a transaction.
    init(_ server: TestServer, at url: URL? = nil) throws {
        self.server = server
        self.url = url
        let database: Database = try url.map { (url: URL) throws -> Database in try Database(at: url, server: server) } ?? Database(server: server)
        launch = Mutex((database: database, app: Database.Context(database)))
    }

    /// A new launch of the app, as after the process ends: unsaved drafts in the app's context are lost, the session starts anew,
    /// and no type is registered.
    ///
    /// A file is closed and opened again, so every connection, statement and cache starts fresh. A database in memory
    /// cannot outlive its connection, so it stays open: its registrations are forgotten, and the app gets a new context.
    func relaunch() throws {
        try launch.withLock { (launch: inout (database: Database, app: Database.Context)) throws -> Void in
            if let url {
                try launch.database.close()
                launch.database = try Database(at: url, server: server)
            } else {
                let session: Database.Session = Database.Session(launch.database)
                launch.database.remote.withLock { (remote: inout (server: any SyncableServer, session: Database.Session)?) -> Void in remote = (server: server, session: session) }
                launch.database.connection.withLock { (connection: inout Database.Connection) -> Void in
                    connection.schemas = [:]
                    connection.reconciledVersions = [:]
                }
            }
            launch.app = Database.Context(launch.database)
        }
    }

    // MARK: Syncing

    /// Syncs as an app does: fetches, sends while anything waits, and merges any conflict.
    func sync() async throws {
        try await database.sync()
    }

    /// Downloads every change since this device's token.
    func pull() async throws {
        try await server.fetchChanges(session)
    }

    /// Sends every change and saves the answers, without a pull before or after. A change made while an upload whose answer was
    /// lost was in flight goes once that one is sent again and answered.
    func push() async throws {
        var saves: Int = -1
        while saves < server.saves, try !waiting().isEmpty {
            saves = server.saves
            try await server.sendChanges(session)
        }
    }

    /// Sends every change to the server, and returns the answers without saving them: the uploads in flight.
    func upload() async throws -> [Upload] {
        try await session.uploads().map { (upload: Database.Upload) throws -> Upload in (upload: upload, answer: try server.save(upload)) }
    }

    /// Saves the server's answers to `uploads`: a value it took is in sync, one it refused says why, and one that met a conflict
    /// waits for the next pull to bring the version to merge with.
    func confirm(_ uploads: [Upload]) async throws {
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            for (upload, answer): (Database.Upload, Database.Upload.Answer) in uploads { batch.insert(answer, for: upload) }
        }
    }

    /// The rows the next push would send, read without handing out an upload: every unanswered upload, and every
    /// change of its own with no failure and no merge waiting.
    func waiting() throws -> [(type: String, row: Database.Row)] {
        try database.connection.withLock { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            var waiting: [(type: String, row: Database.Row)] = []
            for table: String in try connection.tables() {
                for row: Database.Row in try connection.fetch(in: table)
                where row.upload != nil || (row.ours != nil && row.failure == nil && row.base == nil) {
                    waiting.append((type: table, row: row))
                }
            }
            return waiting
        }
    }

    /// Forgets the change token, so the next pull receives every change again, as after a token the server expired.
    func forgetToken() async throws {
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in batch.removeToken() }
    }

    /// Registers ``Note``, as an app does at launch.
    func register() throws {
        try database.register(Note.self)
    }

    // MARK: The app

    /// Saves `note`, as the app does: kept in the app's context and saved at once.
    func insert(_ note: Note) throws {
        app.insert(note)
        try app.save()
    }

    /// Deletes the note with `id`, as the app does.
    func delete(note id: String) throws {
        app.delete(Note.self, id: id)
        try app.save()
    }

    /// The note with `id`, as the app reads it, through the app's context: its draft when it has one, otherwise the
    /// database's last commit, settled in memory and never written.
    func note(_ id: String) throws -> Note? {
        try app.fetch(Note.self, id: id)
    }

    /// The notes as the app lists them, through the app's context: by title, then id, up to `limit`, drafts included.
    func notes(limit: Int? = nil) throws -> [Note] {
        try app.fetch(Note.self, sortedBy: [SortDescriptor(\Note.title), SortDescriptor(\Note.id)], limit: limit)
    }

    /// Reads the note with `id`, changes it, and saves it, as an edit in the app does.
    func edit(note id: String, _ change: (inout Note) -> Void) throws {
        guard var note: Note = try self.note(id) else {
            Issue.record("There is no note \(id) to edit.")
            return
        }
        change(&note)
        try insert(note)
    }

    // MARK: The app, drafting in its context before it saves

    /// Keeps `note` as a draft in the app's context, as an app's edit before it saves.
    func draft(_ note: Note) {
        app.insert(note)
    }

    /// Keeps the deletion of the note with `id` as a draft in the app's context.
    func draftDeletion(of id: String) {
        app.delete(Note.self, id: id)
    }

    /// Reads the note with `id` through the app's context, changes it, and keeps it as a draft.
    func draftEdit(note id: String, _ change: (inout Note) -> Void) throws {
        guard var note: Note = try self.note(id) else {
            Issue.record("There is no note \(id) to edit.")
            return
        }
        change(&note)
        draft(note)
    }

    /// Saves the app's drafts into the database.
    func save() throws {
        try app.save()
    }

    /// Every draft row of notes in the app's context.
    func drafts() throws -> [Database.Row] {
        try app.drafts.connection.withLock { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: TestServer.table)
        }
    }

    // MARK: What a scenario checks

    /// The stored row of the note with `id`, settled or not.
    func row(_ id: String) throws -> Database.Row? {
        try database.fetch(id: .string(id), in: TestServer.table)
    }

    /// Every stored row of notes, tombstones included.
    func rows() throws -> [Database.Row] {
        try database.connection.withLock { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: TestServer.table)
        }
    }
}
