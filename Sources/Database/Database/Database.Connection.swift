#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation

extension Database {
    /// An open SQLite connection, nil once closed, and the statements compiled on it, keyed by their SQL. A context's holds what
    /// the context learned of its types too.
    ///
    /// One connection serves one caller at a time; the lock serializes callers, so SQLite's own locking is turned off
    /// (`SQLITE_OPEN_NOMUTEX`). Statements are compiled once and kept under the same lock. A table's shape does not
    /// change, so a kept statement stays valid; if a schema does change, SQLite recompiles it on its next step.
    ///
    /// Reached only through the database's lock, which hands it out `inout` to the database's own functions. Its
    /// methods compile and keep statements, so they are `mutating`.
    struct Connection {
        var handle: OpaquePointer?
        /// Where the files of `@Asset` properties are kept: see ``Database/Assets``.
        var assetsPath: String?
        /// The same, made once, as building a URL costs more than the rest of a small save's work for files.
        lazy var assetsDirectory: URL? = assetsPath.map { (path: String) -> URL in URL(filePath: path, directoryHint: .isDirectory) }
        var isDrafts: Bool = false
        var statements: [String: OpaquePointer] = [:]
        /// On a context's drafts, every type the context has used, and each type those refer to, by name. The one place types are
        /// known: the database's own connection never holds any.
        var types: [String: Schema] = [:]
        /// On a context's drafts, the tables holding drafts, emptied when the drafts are cleared, so saving and listing read no table that
        /// holds none.
        var changed: Set<String> = []
        /// On a database's own connection, what the transaction under way changed, which the contexts are told of when it commits. Nil when no
        /// context would be, so nothing is spent on it.
        var written: Changes? = nil
        /// On a database's own connection, how far it follows the saves of other processes: the file's `data_version`, and the last save read of
        /// those the file keeps, nil while it keeps none. `writer` tells its own from theirs.
        var log: (version: Int64, last: Int64?, writer: Int64) = (version: 0, last: nil, writer: Int64.random(in: Int64.min...Int64.max))
        /// On a database's own connection, the tables whose every row was found checked, each with the schema it was checked against, until a
        /// row that may not be is written there: see ``reconcile(_:limit:)``.
        var stamped: [String: UUID] = [:]
        /// On a context's drafts, the values a `.deleteOrphans` property let go of, unless the app inserted or related them since. A save
        /// deletes each that nothing refers to: see ``Context/deleteOrphans(drafts:)``. Emptied with the drafts.
        var released: Set<Relationship.End> = []
        /// On a context's drafts, each list and count fetched, which follows the edits made since: see ``Context/Followed``.
        var followed: [Context.Query: any Context.Followed] = [:]
        /// On a context's drafts, what it followed until there was too much, whose readers the next edit tells.
        var dropped: Set<Context.Query> = []
        /// On a context's drafts, the tables whose rows waiting to merge in the container are settled for a list
        /// fetch, in `temp."<table>.settled"`.
        var settled: Set<String> = []
        /// On a context's drafts, the container's `data_version` when each table's rows were last settled, so a list
        /// fetch settles again only after the container commits.
        var checked: [String: Int64] = [:]
        /// As ``checked``, for a count or a predicate through a relationship, which has what the type cannot read settled as no value too.
        var hiding: [String: Int64] = [:]
        /// On a context's drafts, the names of the indexes fetches built on each table of the container, read once after it commits:
        /// see ``Context/builtIndexes(on:drafts:)``.
        var built: [String: [String]] = [:]
        /// On a context's drafts, the queries that named a table the container had not made yet, at that `schema_version` of
        /// its file: see ``statement(ifTablesExist:)``.
        var missing: (version: Int64, queries: Set<String>) = (version: 0, queries: [])

        /// Finalizes every kept statement and closes the connection, which is then closed for good.
        mutating func close() {
            for statement: OpaquePointer in statements.values { sqlite3_finalize(statement) }
            sqlite3_close_v2(handle)
            self = Connection(handle: nil)
        }
    }
}

// MARK: - Statements

extension Database.Connection {
    /// The compiled statement for `sql`, as ``statement(_:)`` keeps it, or nil when a table it names is not made yet:
    /// a table is made by the first write of its type, so a missing one holds no rows rather than being an error.
    ///
    /// Compiling to find a table missing costs more than most queries, and a context asks for one table's rows with every
    /// value it inserts before the first save. So a query of a table the container lacks is remembered until the container
    /// makes any table or index.
    mutating func statement(ifTablesExist sql: String) throws -> OpaquePointer? {
        if let kept: OpaquePointer = statements[sql] { return kept }
        // Only a query of the container reads its version, as a save holds the container while it reads the drafts' own tables.
        let isAttached: Bool = isDrafts && (missing.queries.contains(sql) || sql.contains("container."))
        if isAttached {
            // Read before compiling, so a table made in between is asked for again.
            let version: Int64 = try pragma("container.schema_version")
            if version != missing.version { missing = (version: version, queries: []) }
            if missing.queries.contains(sql) { return nil }
        }
        do { return try statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // The drafts' own tables are made without the container's version moving.
            if isAttached, error.message.hasPrefix("no such table: container.") { missing.queries.insert(sql) }
            return nil
        }
    }

    /// The compiled statement for `sql`, a list fetch's or a count's, kept as ``statement(_:)`` keeps one, but for SQL
    /// that spells a predicate's own values. A predicate that reads a dictionary by a captured key spells that key in
    /// its SQL, so lists take any number of shapes: past ``Database/statementLimit`` kept statements, every one is
    /// finalized, to compile again as asked. And `String`'s `==` ignores Unicode normalization where SQLite's JSON
    /// paths do not, so a kept statement whose SQL differs in its bytes is compiled again.
    ///
    /// Called only by a list or a count, while no other kept statement is stepping.
    mutating func statement(listing sql: String) throws -> OpaquePointer {
        if let kept: OpaquePointer = statements[sql] {
            // The same bytes, compared without copying either.
            if sql.withCString({ (text: UnsafePointer<CChar>) -> Bool in strcmp(sqlite3_sql(kept), text) == 0 }) { return kept }
            sqlite3_finalize(kept)
            statements[sql] = nil
        } else if statements.count >= Database.statementLimit {
            for statement: OpaquePointer in statements.values { sqlite3_finalize(statement) }
            statements.removeAll()
        }
        return try statement(sql)
    }

    /// The compiled statement for `sql`, compiled the first time and kept until the database closes.
    ///
    /// A failure, such as "no such table", is thrown and nothing is kept, so the next call compiles again.
    /// The caller resets the statement when done with it, and must never finalize it.
    mutating func statement(_ sql: String) throws -> OpaquePointer {
        if let kept: OpaquePointer = statements[sql] { return kept }
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        var statement: OpaquePointer? = nil
        let code: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw DatabaseError(code: code, handle: handle)
        }
        statements[sql] = statement
        return statement
    }

    /// Tells SQLite to copy bound text and blobs, as Swift may free or move them before the statement runs.
    static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    /// Moves `statement` to its next row, and returns whether there is one.
    ///
    ///     while try step(statement) { names.append(String(cString: sqlite3_column_text(statement, 0))) }
    @discardableResult func step(_ statement: OpaquePointer) throws -> Bool {
        let code: Int32 = sqlite3_step(statement)
        if code == SQLITE_ROW { return true }
        guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: sqlite3_db_handle(statement)) }
        return false
    }

    /// Throws the error SQLite reported, unless `code`, what a call of its own returned, is `SQLITE_OK`.
    func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw handle.map { (handle: OpaquePointer) -> DatabaseError in DatabaseError(code: code, handle: handle) } ?? .closed }
    }

    /// Runs `sql`, which returns no rows and binds nothing, such as `BEGIN`: compiled once and kept, as every statement is.
    mutating func run(_ sql: String) throws {
        let statement: OpaquePointer = try statement(sql)
        defer { sqlite3_reset(statement) }
        try step(statement)
    }

    /// Binds an id by what its text spells, whatever type it is of: a `UUID`, as `uuidString` writes it, as its 16 bytes, less than
    /// half the text's size and compared byte by byte, an integer as INTEGER, and anything else as TEXT.
    ///
    /// Only a spelling that reads back the same is taken for either, so a lowercase `UUID`, `007` and `+7` stay text.
    func bind(_ id: Database.Row.ID, to statement: OpaquePointer, at index: Int32) throws {
        var id: String = id
        try id.withUTF8 { (text: UnsafeBufferPointer<UInt8>) throws -> Void in
            if let uuid: UUID = UUID(utf8: text, isCaseSensitive: true) { return try bind(uuid, to: statement, at: index) }
            if let integer: Int64 = Int64(canonical: text) { return try check(sqlite3_bind_int64(statement, index, integer)) }
            // Empty text may have no address, which SQLite would read as NULL.
            guard let address: UnsafePointer<UInt8> = text.baseAddress else { return try check(sqlite3_bind_text(statement, index, "", 0, Self.transient)) }
            try address.withMemoryRebound(to: CChar.self, capacity: text.count) { (address: UnsafePointer<CChar>) throws -> Void in
                try check(sqlite3_bind_text(statement, index, address, Int32(text.count), Self.transient))
            }
        }
    }

    /// Binds text as TEXT, whatever it spells, or NULL for nil: an id as a relationship holds it, or a name.
    func bind(text: String?, to statement: OpaquePointer, at index: Int32) throws {
        try check(text.map { (text: String) -> Int32 in sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.transient) } ?? sqlite3_bind_null(statement, index))
    }

    /// Binds a `UUID` as its 16 bytes, or NULL for nil.
    func bind(_ uuid: UUID?, to statement: OpaquePointer, at index: Int32) throws {
        guard let uuid else { return try check(sqlite3_bind_null(statement, index)) }
        try withUnsafeBytes(of: uuid.uuid) { (bytes: UnsafeRawBufferPointer) throws -> Void in
            try check(sqlite3_bind_blob(statement, index, bytes.baseAddress, 16, Self.transient))
        }
    }

    /// Binds a date as its milliseconds since 1970.
    func bind(_ date: Date, to statement: OpaquePointer, at index: Int32) throws {
        try check(sqlite3_bind_int64(statement, index, Int64((date.timeIntervalSince1970 * 1000).rounded())))
    }

    /// Binds a blob, or NULL for nil.
    func bind(_ data: Data?, to statement: OpaquePointer, at index: Int32) throws {
        guard let data else { return try check(sqlite3_bind_null(statement, index)) }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> Void in
            // An empty buffer has no address, which SQLite would read as NULL; a zero-length blob is not NULL.
            guard let address: UnsafeRawPointer = bytes.baseAddress else { return try check(sqlite3_bind_zeroblob(statement, index, 0)) }
            try check(sqlite3_bind_blob(statement, index, address, Int32(bytes.count), Self.transient))
        }
    }

    /// Binds each of a predicate's `arguments` in its numbered place, or throws with none of them bound.
    func bind(_ arguments: [any Sendable], to statement: OpaquePointer) throws {
        do {
            for (offset, argument): (Int, any Sendable) in arguments.enumerated() {
                let index: Int32 = Int32(offset + 1)
                switch argument {
                case let integer as Int64: try check(sqlite3_bind_int64(statement, index, integer))
                case let number as Double: try check(sqlite3_bind_double(statement, index, number))
                case let text as String: try bind(text: text, to: statement, at: index)
                case let jsonb as Data: try bind(jsonb, to: statement, at: index)
                default: try check(sqlite3_bind_null(statement, index))
                }
            }
        } catch {
            sqlite3_clear_bindings(statement)
            throw error
        }
    }

    /// The `UUID` whose 16 bytes `column` of the current result row holds, or nil for anything else.
    static func uuid(_ statement: OpaquePointer?, _ column: Int32) -> UUID? {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB, sqlite3_column_bytes(statement, column) == 16, let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, column) else { return nil }
        return UUID(uuid: bytes.loadUnaligned(as: uuid_t.self))
    }

    /// The id in `column` of the current result row, read back as `bind(_:to:at:)` bound it.
    static func rowID(_ statement: OpaquePointer?, _ column: Int32) throws -> Database.Row.ID {
        if sqlite3_column_type(statement, column) == SQLITE_BLOB {
            guard let uuid: UUID = uuid(statement, column) else { throw DatabaseError(code: SQLITE_CORRUPT, message: "Invalid stored key.") }
            return uuid.text
        }
        // SQLite spells an integer as Swift does.
        guard let text: UnsafePointer<UInt8> = sqlite3_column_text(statement, column) else {
            throw DatabaseError(code: SQLITE_CORRUPT, message: "Missing row key.")
        }
        return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    }

    /// The blob in `column` of the current result row, or nil for NULL.
    static func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let count: Int = Int(sqlite3_column_bytes(statement, column))
        guard let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }
}

// MARK: - Reading as one

extension Database.Connection {
    /// Runs `body` in one read transaction, so every statement in it reads the same commit of each attached
    /// database, such as a context's container, and what it writes lands when it returns.
    ///
    ///     let values: [Note] = try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Note] in … }
    ///
    /// It writes only the rows ``Database/Context/settle(_:drafts:)`` keeps in `temp`. The drafts in `main` keep no journal to roll back, so
    /// no draft is written inside it.
    mutating func snapshot<R>(_ body: (inout Database.Connection) throws -> sending R) throws -> sending R {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Deferred: the container's snapshot is taken by the first statement that reads it.
        try run("BEGIN")
        do {
            let result: R = try body(&self)
            try run("COMMIT")
            return result
        } catch {
            // What was settled may have rolled back with it, so the next list fetch settles again.
            checked.removeAll()
            hiding.removeAll()
            settled.removeAll()
            // Some errors end the transaction themselves. Otherwise it rolls back here, and the first error is thrown.
            if sqlite3_get_autocommit(handle) == 0 {
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            }
            throw error
        }
    }

    /// The `data_version` of `database`, `"main"` or an attached one: a number that changes whenever another
    /// connection, in this process or another, commits to it, so a context learns its container moved without
    /// reading a row.
    mutating func dataVersion(of database: String) throws -> Int64 {
        try pragma("\(database).data_version")
    }

    /// The number the pragma `name` reads, such as `container.schema_version`.
    mutating func pragma(_ name: String) throws -> Int64 {
        let statement: OpaquePointer = try statement("PRAGMA \(name)")
        defer { sqlite3_reset(statement) }
        guard try step(statement) else { throw DatabaseError.misuse("PRAGMA \(name) reads nothing.") }
        return sqlite3_column_int64(statement, 0)
    }
}
