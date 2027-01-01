#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization
import Versioning

extension Database {
    /// A connection between a ``SyncableServer`` and its database.
    ///
    /// Use it to get the changes to upload, and to save downloads and answers. It doesn't keep the database open, and its methods throw
    /// once the database has been released.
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

        /// The token saved with the last download, or nil to download from the beginning.
        public var token: Data? {
            get throws { try open().fetchToken() }
        }

        /// Returns the changes that are waiting to be uploaded.
        ///
        /// Save an answer to each one with ``transaction(_:)``. A change without an answer is returned again the next time, with the same
        /// ``Upload/key``.
        ///
        /// Inserted and edited values come first, followed by relationships, and then deletions, so a server with foreign keys can save them
        /// in order. Uploads that were sent before without an answer come ahead of the others.
        ///
        /// - Parameter limit: The maximum number of changes to return, or nil for all of them.
        public func uploads(limit: Int? = nil) throws -> [Upload] {
            let database: Database = try open()
            return try database.fetchPending(limit: limit, excluding: conflicts).compactMap { (pending: (type: String, row: Row)) throws -> Upload? in
                try Upload(type: pending.type, row: pending.row, assetsDirectory: database.assetsDirectory)
            }
        }

        /// Returns whether the device already has a file.
        ///
        ///     if try await !session.hasAsset(name) { files["photo"] = try await api.download(name) }
        ///
        /// - Parameter name: The name of the file in the value's JSON, such as `"<value>/<checksum>.asset.jpg"`.
        public func hasAsset(_ name: String) throws -> Bool {
            guard let directory: URL = try open().assetsDirectory, name.isAssetPath else { return false }
            return FileManager.default.fileExists(atPath: directory.appending(path: name).path(percentEncoded: false))
        }

        /// Saves downloads, answers and a token together.
        ///
        ///     try await session.transaction { (batch: inout Database.Batch) throws -> Void in
        ///         batch.insert(json: json, type: "Book", id: id, tag: etag)
        ///         batch.insert(token: token)
        ///     }
        ///
        /// If the closure throws, or the database can't be written, nothing is saved. A problem with a single record doesn't throw. It's kept
        /// as a ``Failure`` of that value.
        ///
        /// - Parameter body: A closure that adds changes to the batch.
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
                    conflicts[value.type] = conflicts[value.type]?.filter { (conflict: (key: Row.ID, value: Data?)) -> Bool in conflict.key != value.id }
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
    /// Syncs the database with its server.
    ///
    ///     try await context.save()
    ///     try await context.sync()
    ///
    /// This downloads changes, merges them and uploads what changed on this device. Only saved changes are uploaded. If a sync is already
    /// in progress, this method waits for it and then syncs again.
    ///
    /// Sync from a context that uses your app's types, such as the ``Database/mainContext``, so that values changed on both sides can be
    /// merged and uploaded.
    ///
    /// - Throws: The server's error, such as when there's no network connection, or a ``DatabaseError``. Nothing is lost, and the next sync
    ///   continues from there.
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
        // What arrived is checked a part at a time, so that a save on another thread waits for no more than that.
        for schema: Database.Schema in types.values {
            while try container.transaction({ (connection: inout Database.Connection) throws -> Bool in try connection.reconcile(schema) }) {}
        }
        try container.transaction { (connection: inout Database.Connection) throws -> Void in
            if !arrived.isEmpty { try connection.settleRelationships(arrived: arrived, using: types) }
        }
    }
}

extension Database.Connection {
    /// What changes when `targets` are all the server lists for `property` of `source`: the id of each relationship to insert, with
    /// its JSONB, or to delete, with none. Those made here that it never had are not among them.
    mutating func replacing(_ property: String, of source: Database.Relationship.End, with targets: [Database.Relationship.End], timestamp: Timestamp) throws -> [(id: Database.Row.ID, theirs: Data?)] {
        var changes: [(id: Database.Row.ID, theirs: Data?)] = []
        for (index, target): (Int, Database.Relationship.End) in targets.enumerated() {
            // Each a little later than the one before, and the same on every device, as a `@References` is in the order they were made.
            let relationship: Database.Relationship = Database.Relationship(source: source, property: property, target: target, timestamp: timestamp.advanced(by: index))
            let id: Database.Row.ID = relationship.id.text
            // One it had stays as it is, but for the tag, which is now that of this version.
            changes.append((id: id, theirs: try fetch(id: id, in: Database.Relationship.table)?.theirs ?? JSONBEncoder().encode(relationship)))
        }
        for relationship: Database.Relationship.Undated in try relationships(of: source, property: property) where !targets.contains(relationship.target) {
            let id: Database.Row.ID = Database.Relationship(source: source, property: property, target: relationship.target).id.text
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
        if let statement: OpaquePointer = try statement(ifTablesExist: #"SELECT server FROM main."_server""#) {
            defer { sqlite3_reset(statement) }
            if try step(statement), let kept: UnsafePointer<UInt8> = sqlite3_column_text(statement, 0) {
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
            try check(sqlite3_exec(handle, #"CREATE TABLE "_server" (id INTEGER PRIMARY KEY CHECK (id = 1), server TEXT, token BLOB) STRICT"#, nil, nil, nil))
            compiled = try statement(sql)
        }
        guard let statement: OpaquePointer = compiled else { return }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(value, to: statement, at: 1)
        try step(statement)
    }

    /// Makes `row`, or for nil every row, one the server never had: its value is a change made here, with no upload in flight, and a
    /// row whose value was deleted, or never read, is removed. For every row the token goes too, as it would skip what they are to meet again.
    mutating func removeTags(of row: (type: String, id: Database.Row.ID)? = nil) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let condition: String = row == nil ? "" : " AND id = ?1"
        for table: String in try row.map({ (row: (type: String, id: Database.Row.ID)) -> [String] in [row.type] }) ?? tables() {
            // The server's versions go, and with them what only they named. A file still named is kept, whatever is noted.
            var forgotten: [Database.Row] = []
            try forEachRow(in: table, where: "(instr(theirs, x'2E6173736574') OR instr(base, x'2E6173736574') OR instr(upload, x'2E6173736574'))") { (stored: Database.Row) -> Void in
                if row == nil || row?.id == stored.id { forgotten.append(stored) }
            }
            for stored: Database.Row in forgotten { try noteAssets(of: stored, replacedBy: nil, in: table) }
            for sql: String in [
                #"DELETE FROM main."\#(table)" WHERE coalesce(ours, theirs, x'00') IN (x'00', x'\#(Database.Row.unreadable.map { String(format: "%02x", $0) }.joined())')"#,
                // A value that its type cannot read stays so, whatever the server.
                #"UPDATE main."\#(table)" SET ours = coalesce(ours, theirs), theirs = NULL, base = NULL, tag = NULL, upload = NULL, failure = CASE WHEN failure = 'schemaMismatch' THEN failure END WHERE (theirs IS NOT NULL OR tag IS NOT NULL OR upload IS NOT NULL OR failure IS NOT NULL)"#,
            ] {
                guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql + condition) else { break }
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                if let row {
                    try bind(row.id, to: statement, at: 1)
                }
                try step(statement)
                if sqlite3_changes(handle) > 0 { written?.insertAll() }
            }
        }
        if row == nil { try setServer("token", to: nil) }
    }
}

extension Database {
    // MARK: Reading for a server

    /// The rows to upload, in an order that a server with foreign keys can save them in, with the table each belongs to, each with its ``Database/Row/upload``:
    /// what to send, the key to send it under, and the tag the save must name.
    ///
    ///     let pending: [(type: String, row: Database.Row)] = try database.fetchPending(limit: 400)
    ///     for (type, row) in pending {
    ///         guard let upload: Database.Row.Upload = row.upload else { continue }
    ///         // Send `try upload.json`, or a deletion when it is nil, under `upload.key`, naming `upload.expected`.
    ///     }
    ///
    /// An upload whose answer never came, as when the connection dropped or the app quit, is handed out again exactly
    /// as it was, before any new one: the server answers a key it already saved with the tag it saved it as, so a
    /// lost answer never saves a change twice, and a change made since waits for that answer to upload from it. Every
    /// other row with a change of its own gets a new upload of its value now, kept in the container until its answer
    /// is saved by ``save(_:)``. Until then, a server version that arrives for that row waits beside it, unmerged,
    /// since only the answer says whether that version already holds what was sent.
    ///
    /// `limit` caps the rows read from each table, and the whole result; nil, or a negative limit, reads
    /// them all. Rows in `excluded`, by type and id, are left out and get no upload while they have the tag it gives.
    ///
    /// Values made or edited come first, then relationships, deleted relationships and deleted values, each oldest change
    /// first, so a relationship never comes before a value it needs, nor a value's deletion before those of its relationships.
    ///
    /// This skips failures, and merges that wait for a context that knows their type.
    /// - Throws: A database error.
    func fetchPending(limit: Int? = nil, excluding excluded: [String: [Database.Row.ID: Data?]] = [:]) throws -> [(type: String, row: Database.Row)] {
        try transaction { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            // Unanswered uploads, then rows with a change and none in flight, those made or edited apart from those deleted, so
            // a limit never leaves out one that goes before another: each through its partial index on `modified`.
            // Each group is filled in the order the server needs it: unanswered uploads, then new ones, each as values made or
            // edited, relationships, deleted relationships and deleted values. So only the dates within a group are compared.
            var groups: [[(type: String, row: Database.Row)]] = Array(repeating: [], count: 8)
            for table: String in try connection.tables() {
                let isRelationship: Bool = table == Database.Relationship.table
                let excluded: [Database.Row.ID: Data?] = excluded[table] ?? [:]
                for condition: String in ["upload IS NOT NULL", "\(Database.Connection.isReady) AND ours <> x'00'", "\(Database.Connection.isReady) AND ours = x'00'"] {
                    guard let statement: OpaquePointer = try connection.statement(ifTablesExist: #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM main."\#(table)" WHERE \#(condition) ORDER BY modified LIMIT ?1"#) else { break }
                    defer { sqlite3_reset(statement) }
                    // A negative limit is no limit.
                    try connection.check(sqlite3_bind_int64(statement, 1, limit.map { (limit: Int) -> Int64 in limit < 0 ? -1 : Int64(limit + excluded.count) } ?? -1))
                    while try connection.step(statement) {
                        let row: Database.Row = Database.Connection.row(try Database.Connection.rowID(statement, 8), from: statement)
                        if excluded.isEmpty || excluded[row.id] != .some(row.tag) {
                            let isDeletion: Bool = (row.upload?.sent ?? row.ours) == Database.Row.tombstone
                            let group: Int = isDeletion ? (isRelationship ? 2 : 3) : (isRelationship ? 1 : 0)
                            groups[row.upload == nil ? group + 4 : group].append((type: table, row: row))
                        }
                    }
                }
            }
            // SQLite lists each table by date already, so only a group with rows from several tables has any sorting to do.
            for index: Int in groups.indices { groups[index].sort { $0.row.modified < $1.row.modified } }
            var found: [(type: String, row: Database.Row)] = groups.flatMap(\.self)
            // Only those handed out get a new upload.
            if let limit, limit >= 0, found.count > limit { found.removeLast(found.count - limit) }
            for index: Int in found.indices where found[index].row.upload == nil {
                let row: Database.Row = found[index].row
                guard let ours: Data = row.ours else { continue }
                let upload: Database.Row.Upload = Database.Row.Upload(key: UUID(), tag: row.tag, creates: row.theirs == nil, sent: ours)
                try connection.update(upload: upload, id: row.id, in: found[index].type)
                found[index].row.upload = upload
            }
            return found
        }
    }

    /// The token last saved, or nil when there is none, so a fetch of changes starts from the beginning.
    ///
    ///     let token: Data? = try database.fetchToken()
    ///
    /// A server hands back one token per batch rather than one per record: a `CKServerChangeToken`, or a REST
    /// server's "changes since" cursor.
    /// - Throws: A database error.
    func fetchToken() throws -> Data? {
        try connection.withLock { (connection: inout Connection) throws -> Data? in
            guard let statement: OpaquePointer = try connection.statement(ifTablesExist: #"SELECT token FROM main."_server""#) else { return nil }
            defer { sqlite3_reset(statement) }
            guard try connection.step(statement) else { return nil }
            return Database.Connection.blob(statement, 0)
        }
    }
}
