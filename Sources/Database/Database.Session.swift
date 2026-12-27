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
        /// The values whose last upload met a conflict, by type, each with the tag it had, as it is not handed out before another
        /// version arrives.
        private var conflicts: [String: [Row.ID: Data?]] = [:]
        /// How many uploads were answered, and how many of those met no conflict.
        private var answered: (all: Int, settled: Int) = (all: 0, settled: 0)
        /// The relationships that arrived since the last reconcile, for the contexts that sync to settle.
        private var arrived: [Row.ID] = []
        /// The start under way or done, nil when none was made or it threw.
        private var starting: Task<Void, any Error>?
        /// The sync under way, and the one that follows it, which every call made meanwhile shares.
        private var syncing: (running: Task<Void, any Error>?, waiting: Task<Void, any Error>?) = (running: nil, waiting: nil)
        /// The contexts that called the next sync, whose types merge what it downloads.
        private var contexts: [Context] = []
        /// The session whose sync the current task is part of, and the number of that sync, so a server that calls
        /// ``Context/sync()`` from its own functions throws rather than waits for itself.
        @TaskLocal private static var current: (session: ObjectIdentifier, run: Int)?
        /// The number of the sync under way, nil when none is, and how many there were.
        private var run: (current: Int?, count: Int) = (current: nil, count: 0)

        init(_ database: Database) {
            self.database = database
        }

        /// The database, kept alive for as long as the caller holds it.
        private func open() throws -> Database {
            guard let database, database.isOpen else { throw DatabaseError.closed }
            return database
        }

        // MARK: What a server calls

        /// The token saved last, where the next fetch starts, or nil to start from the beginning.
        public var token: Data? {
            get throws { try open().fetchToken() }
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
            return try database.fetchPending(limit: limit, excluding: conflicts).compactMap { (pending: (type: String, row: Row)) throws -> Upload? in
                try Upload(type: pending.type, row: pending.row, assetsDirectory: database.assetsDirectory)
            }
        }

        /// Whether the file a value's JSON names, `"<value>/<checksum>.asset"`, is here already, for a server that downloads files one at a time.
        ///
        ///     if try await !session.hasAsset(name) { files["scan"] = try await api.download(name) }
        public func hasAsset(_ name: String) throws -> Bool {
            guard let directory: URL = try open().assetsDirectory, name.isAssetPath else { return false }
            return FileManager.default.fileExists(atPath: directory.appending(path: name).path(percentEncoded: false))
        }

        /// Saves what `body` gives the batch, in one transaction, or none of it when anything throws.
        ///
        /// It throws only what `body` does, a database error, such as a full disk, or for a type that no value can have, such as an
        /// empty one. A record that is wrong in itself is saved as a ``Failure`` on its row.
        public func transaction(_ body: @Sendable (inout Batch) throws -> Void) throws {
            var batch: Batch = Batch()
            try body(&batch)
            arrived += try open().save(batch)
            for change: Batch.Change in batch.changes {
                switch change {
                case .answer(.conflict, let upload):
                    answered.all += 1
                    conflicts[upload.type, default: [:]].updateValue(upload.pending.upload.tag, forKey: upload.pending.id)
                case .answer:
                    answered.all += 1
                    answered.settled += 1
                case .removal(let value?):
                    conflicts[value.type] = conflicts[value.type]?.filter { (conflict: (key: Row.ID, value: Data?)) -> Bool in conflict.key.text != value.id }
                case .removal(nil):
                    conflicts = [:]
                case .download, .replacement:
                    break
                }
            }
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

        /// Syncs with `server` after every change made before this call, merging what arrives with the types that `context` knows.
        /// Calls made while one runs share the next.
        func sync(with server: any SyncableServer, for context: Context) async throws {
            if let current: (session: ObjectIdentifier, run: Int) = Self.current, current.session == ObjectIdentifier(self), current.run == run.current {
                throw DatabaseError.misuse("A server called sync() on the database that is syncing with it, which would wait for itself.")
            }
            if !contexts.contains(where: { (other: Context) -> Bool in other === context }) { contexts.append(context) }
            if let waiting: Task<Void, any Error> = syncing.waiting { return try await waiting.value }
            let previous: Task<Void, any Error>? = syncing.running
            let task: Task<Void, any Error> = Task { () async throws -> Void in
                if let previous {
                    _ = await previous.result
                    syncing = (running: syncing.waiting, waiting: nil)
                }
                run = (current: run.count + 1, count: run.count + 1)
                let contexts: [Context] = contexts
                self.contexts = []
                defer {
                    run.current = nil
                    if syncing.waiting == nil { syncing.running = nil }
                }
                try await Self.$current.withValue((session: ObjectIdentifier(self), run: run.count)) { () async throws -> Void in try await exchange(with: server, for: contexts) }
            }
            if previous == nil { syncing.running = task } else { syncing.waiting = task }
            try await task.value
        }

        /// Fetches, then sends while anything waits, and fetches again after a conflict, to merge with what was met.
        private func exchange(with server: any SyncableServer, for contexts: [Context]) async throws {
            try await start(server)
            try await fetch(server, for: contexts)
            // Sends in a row that settled nothing, as when another device saves the same value each time.
            var futile: Int = 0
            while futile < 3, try isWaiting() {
                let before: (all: Int, settled: Int) = answered
                try await server.sendChanges(self)
                // An answer may leave an edit made since to merge.
                try reconcile(contexts)
                // A server that answers nothing has nothing more to do now.
                guard answered.all > before.all else { return }
                futile = answered.settled > before.settled ? 0 : futile + 1
                if answered.all - before.all > answered.settled - before.settled { try await fetch(server, for: contexts) }
            }
        }

        private func fetch(_ server: any SyncableServer, for contexts: [Context]) async throws {
            // What the server has now arrives, so any left is worth sending again.
            conflicts = [:]
            try await server.fetchChanges(self)
            // A value changed on both sides uploads once a type has merged it.
            try reconcile(contexts)
        }

        private func reconcile(_ contexts: [Context]) throws {
            for context: Context in contexts { try context.reconcile(arrived: arrived) }
            arrived = []
        }

        private func isWaiting() throws -> Bool {
            try open().transaction { (connection: inout Connection) throws -> Bool in
                try connection.tables().contains { (table: String) throws -> Bool in
                    try connection.hasRow(in: table, where: "upload IS NOT NULL") || connection.hasRow(in: table, where: Connection.isReady)
                }
            }
        }
    }
}

extension Database.Context {
    /// Syncs the database with the server it was opened with: downloads what changed there, merges, and uploads what changed here.
    ///
    ///     try await context.sync()
    ///
    /// Only what was saved is uploaded, so save this context first. A call made while another runs waits for it, then syncs again
    /// for whatever was saved since, once for all who wait.
    ///
    /// A value changed both here and there is merged by the rules of its type, so it uploads once a context that has used the type
    /// syncs or saves. Until then it waits, and is read merged all the same.
    /// - Throws: The server's error, such as one of the network, or a database error. Nothing is lost, and the next call continues.
    public func sync() async throws {
        // The session keeps neither the database nor its main context alive.
        let database: Database = container
        defer { withExtendedLifetime(database) {} }
        guard let (server, session): (any SyncableServer, Database.Session) = database.remote.withLock({ (remote: inout (server: any SyncableServer, session: Database.Session)?) -> (server: any SyncableServer, session: Database.Session)? in remote }) else {
            throw DatabaseError.misuse("Open the database with a server to sync it: Database(at: url, server: server).")
        }
        try await session.sync(with: server, for: self)
    }

    /// Writes the merges that wait for a type this context has used, so that they can upload, and deletes each relationship
    /// that lost to one of those that `arrived`. Its drafts stay as they are.
    func reconcile(arrived: [Database.Row.ID] = []) throws {
        let types: [String: Database.Schema] = drafts.connection.withLock { (drafts: inout Database.Connection) -> [String: Database.Schema] in drafts.types }
        try container.transaction { (connection: inout Database.Connection) throws -> Void in
            for schema: Database.Schema in types.values { try connection.reconcile(schema) }
            if !arrived.isEmpty { try connection.settleRelationships(arrived: arrived, using: types) }
        }
    }
}

extension Database.Connection {
    /// The id that `text`, a server's spelling of it, is of: one kind for every value of a type, but `"7"` may be the number or
    /// the string. The value's own `id` tells, then the row already kept, then the other ids of the type, then any field that
    /// holds it. A computed id that none of them tells is taken for a number until ``reconcile(_:)`` knows its type.
    mutating func id(_ text: String, of value: Data? = nil, in table: String) throws -> Database.Row.ID {
        let ids: [Database.Row.ID] = Database.Row.ID.reading(text)
        guard ids.count > 1 else { return ids[0] }
        var fields: [(key: String, value: JSONRepresentation)] = []
        if let value, case .object(let object) = try JSONBDecoder().decode(JSONRepresentation.self, from: value) { fields = Array(object) }
        if let id: Database.Row.ID = fields.first(where: { $0.key == "id" })?.value, ids.contains(id) { return id }
        if let kept: Database.Row.ID = try ids.first(where: { (id: Database.Row.ID) throws -> Bool in try hasValue(id: id, in: table) != nil }) { return kept }
        if let statement: OpaquePointer = try statement(ifTablesExist: #"SELECT id FROM main."\#(table)" LIMIT 1"#) {
            defer { sqlite3_reset(statement) }
            if sqlite3_step(statement) == SQLITE_ROW {
                if case .string = try Self.rowID(statement, 0) { return .string(text) }
                return ids[0]
            }
        }
        if let id: Database.Row.ID = fields.first(where: { ids.contains($0.value) })?.value { return id }
        // `"2.10"` is no longer itself once a number.
        if case .number = ids[0], Int(text) == nil { return .string(text) }
        return ids[0]
    }

    /// What changes when `targets` are all the server lists for `property` of `source`: the id of each relationship to insert, with
    /// its JSONB, or to delete, with none. Those made here that it never had are not among them.
    mutating func replacing(_ property: String, of source: Database.Relationship.End, with targets: [Database.Relationship.End], added: Date) throws -> [(id: Database.Row.ID, theirs: Data?)] {
        var changes: [(id: Database.Row.ID, theirs: Data?)] = []
        for (index, target): (Int, Database.Relationship.End) in targets.enumerated() {
            // A millisecond apart, as a `@References` is in the order they were added.
            let relationship: Database.Relationship = Database.Relationship(source: source, property: property, target: target, added: added.addingTimeInterval(Double(index) / 1000))
            let id: Database.Row.ID = .string(relationship.id.uuidString)
            // One it had stays as it is, but for the tag, which is now that of this version.
            changes.append((id: id, theirs: try fetch(id: id, in: Database.Relationship.table)?.theirs ?? JSONBEncoder().encode(relationship)))
        }
        for relationship: Database.Relationship.Undated in try relationships(of: source, property: property) where !targets.contains(relationship.target) {
            let id: Database.Row.ID = .string(Database.Relationship(source: source, property: property, target: relationship.target).id.uuidString)
            if try fetch(id: id, in: Database.Relationship.table)?.theirs != nil { changes.append((id: id, theirs: nil)) }
        }
        return changes
    }

    /// The SQL condition that selects a row with a change to upload, and none in flight.
    static let isReady: String = "ours IS NOT NULL AND failure IS NULL AND base IS NULL AND upload IS NULL"

    /// The SQL condition that selects a row whose merge waits for its type, or for a file: rows with no base merge nothing, and
    /// those that failed otherwise wait for the app. The `waiting` index has them all.
    static let isWaiting: String = "ours IS NOT NULL AND base IS NOT NULL AND (failure IS NULL OR failure = 'missingFile')"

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
    mutating func removeTags(of row: (type: String, id: Database.Row.ID)? = nil) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let condition: String = row == nil ? "" : " AND id = ?1"
        let assets: Database.Assets? = assets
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
