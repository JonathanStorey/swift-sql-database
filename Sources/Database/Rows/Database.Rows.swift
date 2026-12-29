#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Database.Connection {
    /// The row with `id` in `table`, or nil when there is none, on a connection whose lock the caller holds, as
    /// inside ``Database/transaction(_:)``. A missing table means no rows rather than an error.
    ///
    /// `database` names where `table` is: `"main"`, this connection's own database, or one attached to it, as a
    /// context reads its container through `"container"`.
    mutating func fetch(id: Database.Row.ID, in table: String, of database: String = "main") throws -> Database.Row? {
        try withRow(id: id, in: table, of: database) { (statement: OpaquePointer) -> Database.Row in Self.row(id, from: statement) }
    }

    /// On a context's drafts, the container's row with `id` of the type of `schema`, with any merge that waits there made in memory.
    mutating func fetch(id: Database.Row.ID, in schema: Database.Schema) throws -> Database.Row? {
        try fetch(id: id, in: schema.table, of: "container")?.resolved(using: schema, in: assetsDirectory)
    }

    /// Runs `body` on the row with `id` in `table` while SQLite still holds it, so its columns can be read in place,
    /// or returns nil when there is none. A missing table means no rows rather than an error.
    ///
    /// `body` gets the statement on its one result row, columns in order: schema, modified, failure, ours, theirs,
    /// base, tag, upload. The statement is reset when `body` returns, so nothing read in place may outlive it, and nothing
    /// may be written until then.
    mutating func withRow<R>(id: Database.Row.ID, in table: String, of database: String = "main", _ body: (OpaquePointer) throws -> R) throws -> R? {
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload FROM \#(database)."\#(table)" WHERE id = ?1"#
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { return nil }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied id.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(id, to: statement, at: 1)

        guard try step(statement) else { return nil }
        return try body(statement)
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id: an upsert, as a context's drafts
    /// are written. Creates the table the first time a type is written.
    mutating func insert(_ row: Database.Row, into table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"""
            INSERT INTO main."\#(table)" (id, schema, modified, failure, ours, theirs, base, tag, upload)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            ON CONFLICT (id) DO UPDATE SET schema = excluded.schema, modified = excluded.modified,
                failure = excluded.failure, ours = excluded.ours, theirs = excluded.theirs, base = excluded.base,
                tag = excluded.tag, upload = excluded.upload
            """#
        var compiled: OpaquePointer? = try self.statement(ifTablesExist: sql)
        if compiled == nil {
            // One STRICT table per type. `id` is ANY, so an integer, a `UUID`'s bytes and text each stay what they are: see
            // `bind(_:to:at:)`.
            var create: String = #"""
                CREATE TABLE main."\#(table)" (
                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                    failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB, upload BLOB\#(table == Database.Relationship.table ? Database.Relationship.columns : "")
                ) STRICT;
                """#
            if !isDrafts {
                create += #"""
                    CREATE INDEX main."\#(table).ready" ON "\#(table)" (modified)
                        WHERE ours IS NOT NULL AND base IS NULL AND failure IS NULL;
                    CREATE INDEX main."\#(table).waiting" ON "\#(table)" (id)
                        WHERE \#(Self.isWaiting);
                    CREATE INDEX main."\#(table).checked" ON "\#(table)" (schema);
                    CREATE INDEX main."\#(table).sending" ON "\#(table)" (modified) WHERE upload IS NOT NULL;
                    """#
            }
            if table == Database.Relationship.table {
                // Looked up from either end, in the drafts too, where relating many values looks up each one.
                create += Database.Relationship.indexes
            }
            try check(sqlite3_exec(handle, create, nil, nil, nil))
            compiled = try self.statement(sql)
        }
        guard let statement: OpaquePointer = compiled else { throw DatabaseError.closed }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied blobs.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }

        try bind(row.id, to: statement, at: 1)
        try bind(row.schema, to: statement, at: 2)
        try bind(row.modified, to: statement, at: 3)
        try bind(text: row.failure?.rawValue, to: statement, at: 4)
        try bind(row.ours, to: statement, at: 5)
        try bind(row.theirs, to: statement, at: 6)
        try bind(row.base, to: statement, at: 7)
        try bind(row.tag, to: statement, at: 8)
        try bind(row.upload?.data, to: statement, at: 9)
        try step(statement)
        if isDrafts { changed.insert(table) } else if let known: UUID = stamped[table], row.schema != known { stamped[table] = nil }
    }

    /// Writes `ours` and `modified` over the draft with `id` in `table`, in one statement that reads nothing back, and returns whether it
    /// did: what a context does to a draft it already keeps.
    ///
    ///     if try !drafts.update(ours: ours, modified: Date(), id: id, in: table) { /* the first touch, or a rarer change */ }
    ///
    /// It leaves alone a deletion, a draft stamped with a failure, and one made from `ours`, which then changes nothing: the caller tells
    /// them apart. A missing table means no rows rather than an error.
    mutating func update(ours: Data, modified: Date, id: Database.Row.ID, in table: String) throws -> Bool {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"UPDATE main."\#(table)" SET modified = ?2, ours = ?3 WHERE id = ?1 AND failure IS NULL AND ours != x'00' AND base IS NOT ?3"#
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { return false }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(id, to: statement, at: 1)
        try bind(modified, to: statement, at: 2)
        try bind(ours, to: statement, at: 3)
        try step(statement)
        return sqlite3_changes(handle) > 0
    }

    /// Writes `upload` over the row with `id` in `table`, and nothing else: how
    /// ``Database/fetchPending(limit:excluding:)`` keeps an upload in flight.
    mutating func update(upload: Database.Row.Upload, id: Database.Row.ID, in table: String) throws {
        let statement: OpaquePointer = try self.statement(#"UPDATE main."\#(table)" SET upload = ?2 WHERE id = ?1"#)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(id, to: statement, at: 1)
        try bind(upload.data, to: statement, at: 2)
        try step(statement)
        // Nothing the app reads changed, so no one is told.
    }

    /// Removes the row with `id` from `table`, if there is one. A missing table means no rows rather than an error.
    ///
    /// This deletes the row itself. Deleting a value leaves a tombstone instead, a row whose `value` is nil, so the
    /// deletion can sync; removing is for rows that are finished with, such as a deletion the server has confirmed.
    mutating func remove(id: Database.Row.ID, from table: String) throws {
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: #"DELETE FROM main."\#(table)" WHERE id = ?1"#) else { return }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(id, to: statement, at: 1)
        try step(statement)
    }

    /// Drops the draft with `id` from `table`, which then holds none when that was the last.
    mutating func drop(id: Database.Row.ID, from table: String) throws {
        try remove(id: id, from: table)
        if try !hasRow(in: table) { changed.remove(table) }
    }

    /// Notes for the contexts that `row` was written over `stored`, or that it was removed when nil. What only the server hears of, such as a
    /// tag, changes nothing they show.
    private mutating func note(_ row: Database.Row?, over stored: Database.Row?, id: Database.Row.ID, in table: String) {
        guard written != nil else { return }
        // What a merge that waits shows, only the type tells, and whether it reads a value no context checked.
        let isUnsure: Bool = row?.needsMerge ?? false || stored?.needsMerge ?? false || row?.failure != stored?.failure
        guard isUnsure || row?.value != stored?.value else { return }
        written?.insert(id, in: table, from: stored?.value, to: row?.value, isCounted: isUnsure || row?.schema == nil || row?.schema != stored?.schema)
    }

    /// Whether `table` holds a row, or one `condition` selects. A missing table holds none.
    mutating func hasRow(in table: String, where condition: String? = nil) throws -> Bool {
        guard let query: OpaquePointer = try statement(ifTablesExist: #"SELECT 1 FROM main."\#(table)""# + (condition.map { (condition: String) -> String in " WHERE \(condition)" } ?? "") + " LIMIT 1") else { return false }
        defer { sqlite3_reset(query) }
        return try step(query)
    }

    /// Runs `body` on every row of `table`, or those `condition` selects, one at a time, as a save reads a context's
    /// drafts: a page of downloads is never held in memory whole. A missing table means no rows.
    ///
    /// `database` names where `table` is, as in ``fetch(id:in:of:)``.
    ///
    /// `body` must not use this connection, whose statement is stepping; a save writes through the container's.
    mutating func forEachRow(in table: String, of database: String = "main", where condition: String? = nil, _ body: (Database.Row) throws -> Void) throws {
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM \#(database)."\#(table)""# + (condition.map { (condition: String) -> String in " WHERE \(condition)" } ?? "")
        guard let cursor: OpaquePointer = try statement(ifTablesExist: sql) else { return }
        defer { sqlite3_reset(cursor) }
        while try step(cursor) {
            try body(Self.row(try Self.rowID(cursor, 8), from: cursor))
        }
    }

    /// Writes what a server's changes to the type of `schema` left to wait until a context knew it: every merge with an edit made here.
    /// A merge that fails is stamped on its row, but for one this version of the type cannot read, which goes on waiting for one
    /// that can.
    ///
    /// Then it checks at most `limit` of the rows no context has, and stamps each with how the type reads it, so that a count asks no more.
    ///
    /// Both are found through an index, and the rows to check are looked for only when one may have come since none was left, so this costs
    /// next to nothing when there are none.
    /// - Returns: Whether there may be more to check.
    @discardableResult
    mutating func reconcile(_ schema: Database.Schema, limit: Int = 1_000) throws -> Bool {
        // Relationships merge as they arrive.
        guard schema.table != Database.Relationship.table else { return false }
        // Read first, then written, so no write happens while the statement is stepping.
        var waiting: [Database.Row] = []
        try forEachRow(in: schema.table, where: "\(Self.isWaiting) AND upload IS NULL") { (row: Database.Row) -> Void in waiting.append(row) }
        if !schema.assets.isEmpty, !waiting.isEmpty { try lockForWriting() }
        for stored: Database.Row in waiting {
            let row: Database.Row = stored.resolved(using: schema, in: assetsDirectory)
            assert(row.stampHolds(using: schema), "A schema was stamped on \(row.id) without validating it.")
            if row.failure != .schemaMismatch { try persist(row, over: stored, in: schema.table, hasAssets: !schema.assets.isEmpty) }
        }
        guard stamped[schema.table] != schema.id else { return false }
        var stamps: [(id: Database.Row.ID, stamp: UUID)] = []
        try forEachRow(in: schema.table, where: "\(schema.isUnchecked) LIMIT \(limit)") { (row: Database.Row) -> Void in stamps.append((id: row.id, stamp: row.stamp(using: schema))) }
        guard !stamps.isEmpty else {
            stamped[schema.table] = schema.id
            return false
        }
        let update: OpaquePointer = try statement(#"UPDATE main."\#(schema.table)" SET schema = ?2 WHERE id = ?1"#)
        for (id, stamp): (Database.Row.ID, UUID) in stamps {
            defer { sqlite3_reset(update); sqlite3_clear_bindings(update) }
            try bind(id, to: update, at: 1)
            try bind(stamp, to: update, at: 2)
            try step(update)
        }
        if stamps.count < limit { stamped[schema.table] = schema.id }
        return stamps.count == limit
    }

    /// Writes `row` over `stored` when it differs: a row with neither `ours` nor `theirs`, deleted on both sides, is
    /// removed instead, as nothing is left to sync. A type known to have no `@Asset` property `hasAssets`
    /// false, which saves a look for files.
    ///
    /// One in sync that names a file which is not here says so, with ``Database/Failure/missingFile``.
    mutating func persist(_ row: Database.Row, over stored: Database.Row?, in table: String, hasAssets: Bool = true) throws(DatabaseError) {
        if hasAssets, let assetsDirectory, row.failure == nil, row.ours == nil, !row.missingAssets(in: assetsDirectory).isEmpty {
            var row: Database.Row = row
            row.failure = .missingFile
            return try persist(row, over: stored, in: table)
        }
        guard row != stored else { return }
        if hasAssets { try noteAssets(of: stored, replacedBy: row, in: table) }
        do {
            if row.ours == nil && row.theirs == nil {
                guard stored != nil else { return }
                try remove(id: row.id, from: table)
                note(nil, over: stored, id: row.id, in: table)
            } else {
                try insert(row, into: table)
                note(row, over: stored, id: row.id, in: table)
            }
        } catch let error as DatabaseError {
            throw error
        } catch {
            // Only a composite id, encoded to bind, can fail otherwise.
            throw DatabaseError(code: SQLITE_MISMATCH, message: "Cannot bind row ID in \(table): \(error)")
        }
    }

    /// Writes `draft`, a change made here, over `stored`, the row with its id in `table` as just fetched: the write
    /// ``Database/save(_:)`` makes for each draft.
    ///
    ///     try connection.merge(draft, over: try connection.fetch(id: draft.id, in: table), into: table, using: schema)
    ///
    /// The draft is merged with `stored` by ``Database/Row/merging(_:using:in:)``, measured against `draft.base`, the
    /// version it checked out. A missing row has the same value as a deletion.
    /// A tombstone the server never saw, or one it already has, removes the row instead, as there is nothing to tell
    /// it.
    ///
    /// The files of its `@Asset` properties are copied first. One that is missing leaves the property as it was, stamped with
    /// ``Database/Failure/missingFile`` until the value is saved again.
    /// - Returns: The row as it is now, nil for one that was removed or never made.
    /// - Throws: A ``Database/Failure`` before anything is written, or a
    ///   database error, or an error copying a file.
    @discardableResult
    mutating func merge(_ draft: Database.Row, over stored: Database.Row?, into table: String, using schema: Database.Schema) throws -> Database.Row? {
        if !schema.assets.isEmpty { try lockForWriting() }
        // A missing row merges as a deletion: a draft that changed nothing follows it, and an edit restores the value. One a server
        // wrote is settled as the draft's own copy of it was.
        let current: Database.Row = stored?.resolved(using: schema, in: assetsDirectory) ?? Database.Row(id: draft.id, schema: nil, modified: draft.modified)
        guard let assets: Database.Assets = Database.Assets(of: schema, in: assetsDirectory) else {
            guard let written: Database.Row = try current.merging(draft, using: schema, in: assetsDirectory) else { return stored == nil ? nil : current }
            try write(written, over: stored, into: table, using: schema)
            return written
        }
        var draft: Database.Row = draft
        var answered: Database.Row = current
        var isMissing: Bool = false
        if let value: Data = draft.value {
            /// Each of `versions` that there is, but for a deletion.
            func documents(_ versions: Data?...) throws -> [JSONRepresentation] {
                try versions.compactMap { $0 }.filter { $0 != Database.Row.tombstone }.map { (version: Data) throws -> JSONRepresentation in try JSONBDecoder().decode(JSONRepresentation.self, from: version) }
            }
            let document: JSONRepresentation = try documents(value)[0]
            let kept: [JSONRepresentation] = current.isDeleted ? [] : try documents(current.base, current.theirs, current.value)
            let adopted: (document: JSONRepresentation, isMissing: Bool) = try assets.adopting(document, of: draft.id, in: table, keeping: kept, from: try documents(draft.base).first)
            if adopted.document != document { draft.ours = try JSONBEncoder().encode(adopted.document) }
            isMissing = adopted.isMissing
        }
        // Any save of the value is the app's answer to a file that was missing. A merge that waits for one is settled by `merging`.
        if current.failure == .missingFile, current.base == nil { answered.failure = nil }
        let merged: Database.Row? = try answered.merging(draft, using: schema, in: assetsDirectory)
        guard var written: Database.Row = merged ?? (stored != nil && (isMissing || answered != current) ? answered : nil) else { return stored == nil ? nil : current }
        // One that waited for a file may not need to anymore, and one that must now says so.
        if written.needsMerge { written = written.resolved(using: schema, in: assetsDirectory) }
        if isMissing, !written.isDeleted { written.failure = .missingFile }
        try noteAssets(of: stored, replacedBy: written, in: table)
        try write(written, over: stored, into: table, using: schema)
        return written
    }

    /// Writes `written`, what a change made here came to, over `stored`.
    private mutating func write(_ written: Database.Row, over stored: Database.Row?, into table: String, using schema: Database.Schema) throws {
        assert(written.stampHolds(using: schema), "A schema was stamped on \(written.id) without validating it.")
        // Kept while an upload is in flight, so its answer finds the row and the deletion uploads after it.
        if written.isDeleted && (written.tag == nil || written.ours == nil) && written.upload == nil {
            guard stored != nil else { return }
            try remove(id: written.id, from: table)
        } else {
            try insert(written, into: table)
        }
        note(written, over: stored, id: written.id, in: table)
    }

    /// Removes every row from every table that holds rows, keeping the tables, as a context's drafts are cleared
    /// once saved or rolled back.
    ///
    /// Clearing tables in memory fails only when the drafts are closed or memory runs out, and drafts a save already
    /// committed must never save again, so a failure traps.
    mutating func removeAll() {
        // Only the tables written since they were last cleared hold rows.
        for table: String in changed {
            do {
                try run(#"DELETE FROM main."\#(table)""#)
            } catch {
                preconditionFailure("A context could not clear its drafts: \(error)")
            }
        }
        changed.removeAll()
        released.removeAll()
    }

    /// The names of the tables that hold rows, one per type, in no particular order: every table with a type's
    /// columns, so neither SQLite's own (`sqlite_…`), this database's own (`_…`), such as the server table, nor one the
    /// app keeps in the same file. `database` names whose tables:
    /// `"main"`, this connection's own, or one attached to it, as a context reads its container through `"container"`.
    mutating func tables(of database: String = "main") throws -> [String] {
        let list: OpaquePointer = try statement(#"SELECT name FROM \#(database).sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' AND name NOT LIKE '\_%' ESCAPE '\' AND sql LIKE '%failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB%'"#)
        defer { sqlite3_reset(list) }
        var names: [String] = []
        while try step(list) {
            if let name: UnsafePointer<UInt8> = sqlite3_column_text(list, 0) { names.append(String(cString: name)) }
        }
        return names
    }

    /// Whether the row with `id` in `table` of `database` holds a value, which is not read, or nil when there is no row.
    mutating func hasValue(id: Database.Row.ID, in table: String, of database: String = "main") throws -> Bool? {
        try withRow(id: id, in: table, of: database) { (row: OpaquePointer) -> Bool in
            // `ours`, then `theirs`. A tombstone is one byte, and no value's JSONB in `ours` is that byte.
            guard sqlite3_column_type(row, 3) != SQLITE_NULL else { return sqlite3_column_type(row, 4) != SQLITE_NULL }
            return sqlite3_column_bytes(row, 3) != 1 || sqlite3_column_blob(row, 3)?.load(as: UInt8.self) != Database.Row.tombstone[0]
        }
    }

    /// The expression a list fetch filters and sorts on: a row's document, its `ours`, or `theirs` while it has no
    /// change of its own, as ``Database/Row/value`` reads it but for a deletion, which the fetch tests for itself.
    ///
    ///     let query: PredicateSQL = try PredicateSQL(predicate, on: Database.Connection.document)
    ///
    /// Written out in every condition rather than named once in a subquery, because SQLite uses an index on an
    /// expression only where a query spells that same expression on the table's own columns: an index on
    /// `(coalesce(ours, theirs) ->> '$.lastName')` serves a sort by `lastName` written this way, and not one written
    /// on an alias. Not `value`, which `json_each` names a column of its own, so a list's subquery would read that.
    static let document: String = "coalesce(ours, theirs)"

    /// The row with `id` from the current result of `statement`, whose columns are, in order:
    /// schema, modified, failure, ours, theirs, base, tag, upload.
    static func row(_ id: Database.Row.ID, from statement: OpaquePointer?) -> Database.Row {
        // A schema is 16 bytes of `uuid_t`, read in place; anything else was not written here and is treated as unknown.
        let schema: UUID? = sqlite3_column_blob(statement, 0).flatMap { (bytes: UnsafeRawPointer) -> UUID? in
            sqlite3_column_bytes(statement, 0) == 16 ? UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)) : nil
        }
        let milliseconds: Int64 = sqlite3_column_int64(statement, 1)
        // A failure written by a newer version of the app, with a case this one lacks, reads as none.
        let failure: Database.Failure? = sqlite3_column_text(statement, 2).flatMap { (text: UnsafePointer<UInt8>) -> Database.Failure? in
            Database.Failure(rawValue: String(cString: text))
        }
        return Database.Row(
            id: id,
            schema: schema,
            modified: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
            failure: failure,
            ours: blob(statement, 3),
            theirs: blob(statement, 4),
            base: blob(statement, 5),
            tag: blob(statement, 6),
            upload: blob(statement, 7).flatMap(Database.Row.Upload.init(_:))
        )
    }
}
