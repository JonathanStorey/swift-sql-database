#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization
import Versioning

extension Database {
    /// What a ``SyncableServer`` works with: what to upload, where the last download ended, and a way to save what arrives.
    ///
    /// Its work is done in the background, also for a server on the main actor. It does not keep the database alive, and throws
    /// once that is closed or gone.
    public actor Session {
        private weak var database: Database?
        /// The context everything is saved through, which the database's life bounds, as it does that of its main context.
        private let context: Context
        /// The values whose last upload met a conflict, by type, each with the tag it had, as it is not handed out before another
        /// version arrives.
        private var conflicts: [String: [Row.ID: Data?]] = [:]
        /// How many uploads were answered, and how many of those met no conflict.
        private var answered: (all: Int, settled: Int) = (all: 0, settled: 0)
        /// The start under way or done, nil when none was made or it threw.
        private var starting: Task<Void, any Error>?
        /// The sync under way, and the one that follows it, which every call made meanwhile shares.
        private var syncing: (running: Task<Void, any Error>?, waiting: Task<Void, any Error>?) = (running: nil, waiting: nil)
        /// The session whose sync the current task is part of, and the number of that sync, so a server that calls
        /// ``Database/sync()`` from its own functions throws rather than waits for itself.
        @TaskLocal private static var current: (session: ObjectIdentifier, run: Int)?
        /// The number of the sync under way, nil when none is, and how many there were.
        private var run: (current: Int?, count: Int) = (current: nil, count: 0)

        init(_ database: Database) {
            self.database = database
            context = Context(ownedBy: database)
        }

        /// The database, kept alive for as long as the caller holds it.
        private func open() throws -> Database {
            guard let database, database.isOpen else { throw DatabaseError.closed }
            return database
        }

        // MARK: What a server calls

        /// The token saved last, where the next fetch starts, or nil to start from the beginning.
        public var token: Data? {
            get throws {
                let database: Database = try open()
                return try withExtendedLifetime(database) { () throws -> Data? in try context.fetchToken() }
            }
        }

        /// The changes to send, at most `limit` of them.
        ///
        /// Any sent before without an answer come first, as they were. The others come in an order that a server with foreign keys
        /// can save them in: new and edited values, relationships, deleted relationships, then deleted values.
        ///
        /// Answer each through ``transaction(_:)``. Until then it is handed out again. One that met a conflict waits for the next
        /// fetch.
        public func uploads(limit: Int? = nil) throws -> [Upload] {
            let database: Database = try open()
            return try withExtendedLifetime(database) { () throws -> [Upload] in
                try context.fetchPending(limit: limit, excluding: conflicts).compactMap { (pending: (type: String, row: Row)) throws -> Upload? in
                    try Upload(type: pending.type, row: pending.row, assetsDirectory: database.assetsDirectory)
                }
            }
        }

        /// Whether the file a value's JSON names, `"<value>/<checksum>.asset"`, is here already, for a server that downloads files one at a time.
        ///
        ///     if try await !session.hasAsset(name) { files["scan"] = try await api.download(name) }
        public func hasAsset(_ name: String) throws -> Bool {
            guard let directory: URL = try open().assetsDirectory, name.isAssetPath else { return false }
            return FileManager.default.fileExists(atPath: directory.appending(path: name).path(percentEncoded: false))
        }

        /// Saves what `body` gives the batch, or none of it when `body` throws.
        ///
        /// It throws only what `body` does, a database error, such as a full disk, or for a type that no value can have, such as an
        /// empty one. A record that is wrong in itself is saved as a ``Failure`` on its row.
        ///
        /// A download and an answer for the same value are saved one after the other. The token goes with the last, so ending
        /// between them, as in a crash, never skips a change.
        public func transaction(_ body: @Sendable (inout Batch) throws -> Void) throws {
            let database: Database = try open()
            try withExtendedLifetime(database) { () throws -> Void in
                var batch: Batch = Batch()
                try body(&batch)
                do {
                    try save(batch, in: database)
                } catch {
                    context.rollback()
                    throw error
                }
            }
        }

        private func save(_ batch: Batch, in database: Database) throws {
            // The context keeps one draft for each value, so an answer and a download of the same one need two saves.
            var isAnswer: [String: [Row.ID: Bool]] = [:]
            func prepare(_ type: String, _ id: Row.ID, asAnswer: Bool) throws {
                if let kept: Bool = isAnswer[type]?[id], kept != asAnswer {
                    try context.save()
                    isAnswer = [:]
                }
                isAnswer[type, default: [:]][id] = asAnswer
            }
            for change: Batch.Change in batch.changes {
                switch change {
                case .download(let version, let type, let text, let tag, let assets):
                    let id: Row.ID = try context.id(text, of: (try? version.get()) ?? nil, type: type)
                    try prepare(type, id, asAnswer: false)
                    switch version {
                    case .success(let theirs): try context.insert(theirs: theirs, id: id, tag: tag, type: type, assets: assets)
                    case .failure(let failure): try context.insert(failure: failure, id: id, tag: tag, type: type)
                    }
                case .answer(let answer, let upload):
                    let id: Row.ID = upload.pending.id
                    try prepare(upload.type, id, asAnswer: true)
                    let row: Row = Row(id: id, schema: nil, modified: Date(), upload: upload.pending.upload)
                    answered.all += 1
                    if case .saved(let tag) = answer {
                        try context.insert(uploaded: row, tag: tag, type: upload.type)
                    } else if let failure: Failure = answer.failure {
                        try context.insert(failure: failure, uploaded: row, type: upload.type)
                    } else {
                        try context.insert(conflicted: row, type: upload.type)
                        conflicts[upload.type, default: [:]].updateValue(upload.pending.upload.tag, forKey: id)
                    }
                    if answer != .conflict { answered.settled += 1 }
                case .replacement(let targets, let property, let source, let added, let tag):
                    for (relationship, theirs): (Relationship, Data?) in try database.replacing(property, of: source, with: targets, added: added) {
                        let id: Row.ID = .string(relationship.id.uuidString)
                        try prepare(Relationship.table, id, asAnswer: false)
                        try context.insert(theirs: theirs, id: id, tag: tag, type: Relationship.table)
                    }
                case .removal(let value):
                    if let value { try context.validate(value.type) }
                    try context.save()
                    isAnswer = [:]
                    let row: (type: String, id: Row.ID)? = try value.map { (value: (type: String, id: String)) throws -> (type: String, id: Row.ID) in
                        (type: value.type, id: try context.id(value.id, of: nil, type: value.type))
                    }
                    try database.transaction { (connection: inout Connection) throws -> Void in try connection.removeTags(of: row) }
                    if let row { conflicts[row.type]?.removeValue(forKey: row.id) } else { conflicts = [:] }
                }
            }
            if let token: Data? = batch.token { context.insert(token: token) }
            try context.save()
        }

        // MARK: What the database calls

        /// Starts `server` once, after forgetting what another one kept here.
        func start(_ server: any SyncableServer) async throws {
            if let starting { return try await starting.value }
            let task: Task<Void, any Error> = Task { () async throws -> Void in
                try adopt(server.name)
                try await server.start(self)
            }
            starting = task
            do {
                try await task.value
            } catch {
                starting = nil
                throw error
            }
        }

        private func adopt(_ name: String) throws {
            try open().transaction { (connection: inout Connection) throws -> Void in try connection.adopt(server: name) }
        }

        /// Syncs with `server` after every change made before this call. Calls made while one runs share the next.
        func sync(with server: any SyncableServer) async throws {
            if let current: (session: ObjectIdentifier, run: Int) = Self.current, current.session == ObjectIdentifier(self), current.run == run.current {
                throw DatabaseError.misuse("A server called sync() on the database that is syncing with it, which would wait for itself.")
            }
            if let waiting: Task<Void, any Error> = syncing.waiting { return try await waiting.value }
            let previous: Task<Void, any Error>? = syncing.running
            let task: Task<Void, any Error> = Task { () async throws -> Void in
                if let previous {
                    _ = await previous.result
                    syncing = (running: syncing.waiting, waiting: nil)
                }
                run = (current: run.count + 1, count: run.count + 1)
                defer {
                    run.current = nil
                    if syncing.waiting == nil { syncing.running = nil }
                }
                try await Self.$current.withValue((session: ObjectIdentifier(self), run: run.count)) { () async throws -> Void in try await exchange(with: server) }
            }
            if previous == nil { syncing.running = task } else { syncing.waiting = task }
            try await task.value
        }

        /// Fetches, then sends while anything waits, and fetches again after a conflict, to merge with what was met.
        private func exchange(with server: any SyncableServer) async throws {
            try await start(server)
            try await fetch(server)
            // Sends in a row that settled nothing, as when another device saves the same value each time.
            var futile: Int = 0
            while futile < 3, try isWaiting() {
                let before: (all: Int, settled: Int) = answered
                try await server.sendChanges(self)
                // A server that answers nothing has nothing more to do now.
                guard answered.all > before.all else { return }
                futile = answered.settled > before.settled ? 0 : futile + 1
                if answered.all - before.all > answered.settled - before.settled { try await fetch(server) }
            }
        }

        private func fetch(_ server: any SyncableServer) async throws {
            // What the server has now arrives, so any left is worth sending again.
            conflicts = [:]
            try await server.fetchChanges(self)
        }

        private func isWaiting() throws -> Bool {
            try open().transaction { (connection: inout Connection) throws -> Bool in
                try connection.tables().contains { (table: String) throws -> Bool in
                    try connection.hasRow(in: table, where: "upload IS NOT NULL") || connection.hasRow(in: table, where: Connection.isReady)
                }
            }
        }
    }

    /// Syncs with the server this database was opened with: downloads what changed there, merges, and uploads what changed here.
    ///
    ///     try await database.sync()
    ///
    /// Only what a context saved is uploaded. A call made while another runs waits for it, then syncs again for whatever was saved
    /// since, once for all who wait.
    ///
    /// A value changed both here and there is merged by the rules of its type, so it waits to upload until that type is known. Name
    /// the types that sync at launch with ``register(_:)``, or it waits for the first save of one.
    /// - Throws: The server's error, such as one of the network, or a database error. Nothing is lost, and the next call continues.
    public func sync() async throws {
        guard let (server, session): (any SyncableServer, Session) = remote.withLock({ (remote: inout (server: any SyncableServer, session: Session)?) -> (server: any SyncableServer, session: Session)? in remote }) else {
            throw DatabaseError.misuse("Open the database with a server to sync it: Database(at: url, server: server).")
        }
        // The session does not keep this alive.
        defer { withExtendedLifetime(self) {} }
        try await session.sync(with: server)
    }

    /// What changes when `targets` are all the server lists for `property` of `source`: each relationship to insert, with its
    /// JSONB, or to delete, with none. Those made here that it never had are not among them.
    fileprivate func replacing(_ property: String, of source: Relationship.End, with targets: [Relationship.End], added: Date) throws -> [(relationship: Relationship, theirs: Data?)] {
        try transaction { (connection: inout Connection) throws -> [(relationship: Relationship, theirs: Data?)] in
            var changes: [(relationship: Relationship, theirs: Data?)] = []
            /// The server's version of a relationship as kept here, nil for one it never had.
            func theirs(_ id: UUID) throws -> Data? {
                try connection.fetch(id: .string(id.uuidString), in: Relationship.table)?.theirs
            }
            for (index, target): (Int, Relationship.End) in targets.enumerated() {
                // A millisecond apart, as a `@References` is in the order they were added.
                let relationship: Relationship = Relationship(source: source, property: property, target: target, added: added.addingTimeInterval(Double(index) / 1000))
                // One it had stays as it is, but for the tag, which is now that of this version.
                changes.append((relationship: relationship, theirs: try theirs(relationship.id) ?? JSONBEncoder().encode(relationship)))
            }
            for relationship: Relationship.Undated in try connection.relationships(of: source, property: property) where !targets.contains(relationship.target) {
                if try theirs(relationship.id) != nil { changes.append((relationship: Relationship(source: source, property: property, target: relationship.target), theirs: nil)) }
            }
            return changes
        }
    }
}

extension Database.Context {
    /// The id that `text`, a server's spelling of it, is of: one kind for every value of a type, but `"7"` may be the number or
    /// the string. The value's own `id` tells, then the value already kept, then the type that reads it.
    fileprivate func id(_ text: String, of value: Data?, type: String) throws -> Database.Row.ID {
        let ids: [Database.Row.ID] = Database.Row.ID.reading(text)
        guard ids.count > 1 else { return ids[0] }
        if let value, case .object(let fields) = try JSONBDecoder().decode(JSONRepresentation.self, from: value),
           let id: Database.Row.ID = fields.first(where: { $0.key == "id" })?.value, ids.contains(id) { return id }
        let kept: Database.Row.ID? = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Database.Row.ID? in
            try ids.first { (id: Database.Row.ID) throws -> Bool in
                if drafts.changed.contains(type), try drafts.fetch(id: id, in: type) != nil { return true }
                return try drafts.fetch(id: id, in: type, of: "container") != nil
            }
        }
        if let kept { return kept }
        // An id computed from other fields is known to its type alone.
        if let value, let model: any (Codable & SendableMetatype).Type = container.connection.withLock({ (connection: inout Database.Connection) -> (any (Codable & SendableMetatype).Type)? in
            connection.schemas.values.first { (schema: Database.Schema) -> Bool in schema.table == type }?.type
        }), let decoded: any Codable = try? JSONBDecoder().decode(model, from: value), let id: Database.Row.ID = ids.first(where: { Database.Row.matches(decoded, id: $0) }) { return id }
        return ids[0]
    }
}

extension Database.Connection {
    /// The SQL condition that selects a row with a change to upload, and none in flight.
    static let isReady: String = "ours IS NOT NULL AND failure IS NULL AND base IS NULL AND upload IS NULL"

    /// Keeps `name` as that of the server this database syncs with. When another was kept, what that one has is forgotten first,
    /// and its token.
    fileprivate mutating func adopt(server name: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        if let statement: OpaquePointer = try statement(ifTablesExist: #"SELECT server FROM main."_server""#) {
            defer { sqlite3_reset(statement) }
            let stepped: Int32 = sqlite3_step(statement)
            guard stepped == SQLITE_ROW || stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            if stepped == SQLITE_ROW, let kept: UnsafePointer<UInt8> = sqlite3_column_text(statement, 0) {
                if String(cString: kept) == name { return }
                sqlite3_reset(statement)
                try removeTags()
            }
        }
        try setServer("server", to: Data(name.utf8))
    }

    /// Sets a column of the one row that says which server this syncs with, `server`, and where its last changes ended, `token`.
    mutating func setServer(_ column: String, to value: Data?) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"INSERT INTO "_server" (id, \#(column)) VALUES (1, \#(column == "server" ? "CAST(?1 AS TEXT)" : "?1")) ON CONFLICT (id) DO UPDATE SET \#(column) = excluded.\#(column)"#
        var compiled: OpaquePointer? = try statement(ifTablesExist: sql)
        if compiled == nil {
            // With no table yet, there is nothing to forget.
            guard value != nil else { return }
            let created: Int32 = sqlite3_exec(handle, #"CREATE TABLE "_server" (id INTEGER PRIMARY KEY CHECK (id = 1), server TEXT, token BLOB) STRICT"#, nil, nil, nil)
            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
            compiled = try statement(sql)
        }
        guard let statement: OpaquePointer = compiled else { return }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = Self.bind(value, to: statement, at: 1)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
    }

    /// Makes `row`, or for nil every row, one the server never had: its value is a change made here, with no upload in flight, and a
    /// row whose value was deleted, or never read, is removed. For every row the token goes too, as it would skip what they are to meet again.
    fileprivate mutating func removeTags(of row: (type: String, id: Database.Row.ID)? = nil) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let condition: String = row == nil ? "" : " AND id = ?1"
        let assets: Database.Assets? = assetsDirectory.map { (directory: URL) -> Database.Assets in Database.Assets(directory: directory, properties: [:]) }
        for table: String in try row.map({ (row: (type: String, id: Database.Row.ID)) -> [String] in [row.type] }) ?? tables() {
            // The server's versions go, and with them what only they named. A file still named is kept, whatever is noted.
            var forgotten: [Database.Row] = []
            try forEachRow(in: table, where: "(instr(theirs, x'2E6173736574') OR instr(base, x'2E6173736574') OR instr(upload, x'2E6173736574'))") { (stored: Database.Row) -> Void in
                if row == nil || row?.id == stored.id { forgotten.append(stored) }
            }
            for stored: Database.Row in forgotten { try noteAssets(of: stored, replacedBy: nil, in: table, using: assets) }
            for sql: String in [
                #"DELETE FROM main."\#(table)" WHERE coalesce(ours, theirs, x'00') IN (x'00', x'\#(Database.Row.unreadable.map { String(format: "%02x", $0) }.joined())')"#,
                // A value that its type cannot read stays so, whatever the server.
                #"UPDATE main."\#(table)" SET ours = coalesce(ours, theirs), theirs = NULL, base = NULL, tag = NULL, upload = NULL, failure = CASE WHEN failure = 'schemaMismatch' THEN failure END WHERE (theirs IS NOT NULL OR tag IS NOT NULL OR upload IS NOT NULL OR failure IS NOT NULL)"#,
            ] {
                guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql + condition) else { break }
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                if let row {
                    let bound: Int32 = try Self.bind(row.id, to: statement, at: 1)
                    guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
                }
                let stepped: Int32 = sqlite3_step(statement)
                guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
                if sqlite3_changes(handle) > 0 { changed.insert(table) }
            }
        }
        if row == nil { try setServer("token", to: nil) }
    }
}
