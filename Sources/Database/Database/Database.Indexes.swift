#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization

extension Database {
    /// What list fetches asked of the container's indexes in this launch, kept in memory only: `asked`, each index
    /// by name, `false` once one fetch asked for it and `true` once it is built, was already there, or will not be;
    /// `wanted`, the ones asked for twice that the next commit builds, with their table and columns. A name spells
    /// only the stored properties a fetch tests and sorts by, never a constant, so an app's own fetches bound them.
    typealias IndexRequests = (asked: [String: Bool], wanted: [String: (table: String, columns: [String])])

    /// The most indexes list fetches build on one table. Each index costs every save that writes a row of the table
    /// about a tenth more, so a table keeps the ones its fetches ask for, and one no longer asked for gives way.
    static let indexesPerTable: Int = 6

    /// Asks for the index on `columns` of `table` that a list fetch of this shape reads through. The second time a
    /// fetch asks, the next commit builds it (``buildWantedIndexes(_:)``): so a search run
    /// once never costs every later save an index, a fetch never waits on a build, and the fetches an app repeats read
    /// through their index from the first one after that commit. The index stays in the file, so later launches start
    /// with it.
    ///
    ///     database.index(["(coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC", "id"], on: "Person")
    ///     // At the next commit: CREATE INDEX "Person((coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC, id)" ON "Person" (…)
    ///
    /// It leaves deletions out, in the words of ``PredicateSQL/isValue(_:)``, so a count is read from the index alone, opening no row.
    /// SQLite takes it only for a query that tests the same words, as every list and count does.
    ///
    /// The index is named by its columns, so a fetch finds one an earlier launch built, and one whose columns start
    /// with these, which serves the same shape, as a page's index serves a lookup by its sort. A table keeps at most
    /// ``indexesPerTable`` such indexes: when it has that many, one that no fetch has asked for in this launch is
    /// dropped to make room, and with none, nothing is built. One sorted by a locale's collation, as
    /// `SortDescriptor(\.title)` is by default on Apple platforms, is rebuilt when a launch's locale differs from the
    /// one it was built under (``Database/collationVersion``).
    func index(_ columns: [String], on table: String) {
        guard !columns.isEmpty else { return }
        let name: String = Self.indexName(columns, on: table)
        indexes.withLock { (requests: inout IndexRequests) -> Void in
            // The second ask only: the first only counts, and a built one needs nothing. A database that is only read
            // never commits, so what it waits for is bounded too.
            switch requests.asked[name] {
            case nil: requests.asked[name] = false
            case false? where requests.wanted.count < 64: requests.wanted[name] = (table: table, columns: columns)
            default: break
            }
        }
    }

    /// The name of the index on `columns` of `table`.
    static func indexName(_ columns: [String], on table: String) -> String { "\(table)(\(columns.joined(separator: ", ")))" }

    /// The columns of the index that gives a list its `order`: those it sorts by, and the id that breaks its ties. Ascending is an
    /// index's own order, so a lookup of the same value finds this index by its name. An index holds nothing of another value, so the
    /// columns end before the first read through a relationship, and are none when that is what a list sorts by first.
    static func indexColumns(sortedBy order: [String]) -> [String] {
        let columns: [String] = order.prefix { (term: String) -> Bool in !term.hasPrefix(PredicateSQL.relatedTerm) }
            .map { (term: String) -> String in term.hasSuffix(" ASC") ? String(term.dropLast(4)) : term }
        return columns.isEmpty ? [] : columns + ["id"]
    }

    /// Builds the indexes fetches asked for twice, after a commit on `connection`, the writer, whose lock the caller
    /// holds: an index costs about as much as a page scan per thousand rows, 13–156 ms on 10,000, and a save already
    /// writes. An index changes no row, so no context's value moves. One that fails, such as on a read-only file, or
    /// while another process writes, is wanted again by the next commit; one on a table not written yet waits for
    /// the next fetch to ask again.
    func buildWantedIndexes(_ connection: inout Connection) {
        let wanted: [String: (table: String, columns: [String])] = indexes.withLock { (requests: inout IndexRequests) -> [String: (table: String, columns: [String])] in
            defer { requests.wanted.removeAll() }
            return requests.wanted
        }
        guard !wanted.isEmpty, let handle: OpaquePointer = connection.handle else { return }
        // Another process may hold the file's write lock. An index can wait for the next commit, so it is skipped
        // rather than waited for, and the save's timeout comes back after.
        guard sqlite3_busy_timeout(handle, 0) == SQLITE_OK else { return }
        defer { sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds) }
        for (name, request): (String, (table: String, columns: [String])) in wanted {
            do {
                guard try build(name, on: request.table, columns: request.columns, &connection) else { continue }
                indexes.withLock { (requests: inout IndexRequests) -> Void in requests.asked[name] = true }
            } catch {
                indexes.withLock { (requests: inout IndexRequests) -> Void in requests.wanted[name] = request }
            }
        }
    }

    /// Creates the index `name` on `columns` of `table`, making room for it at the cap: `true` once it or one serving
    /// its shape exists, or at a cap no index can leave, and `false` when the table does not exist yet.
    /// - Throws: A ``DatabaseError`` when it failed and may be tried again.
    private func build(_ name: String, on table: String, columns: [String], _ connection: inout Connection) throws -> Bool {
        // The table's own row and its indexes' names.
        let statement: OpaquePointer = try connection.statement("SELECT name FROM main.sqlite_schema WHERE tbl_name = ?1")
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try connection.bind(text: table, to: statement, at: 1)
        var names: [String] = []
        while try connection.step(statement) { names.append(String(cString: sqlite3_column_text(statement, 0))) }
        guard names.contains(table) else { return false }
        /// Whether the index named `built` serves the shape whose index is named `asked`: it is that index, or
        /// starts with its columns, as a page's index serves a lookup of the value it sorts by.
        func serves(_ built: String, _ asked: String) -> Bool {
            built == asked || built.hasPrefix(asked.dropLast() + ", ")
        }
        guard !names.contains(where: { (built: String) -> Bool in serves(built, name) }) else { return true }
        let built: [String] = names.filter { (name: String) -> Bool in name.hasPrefix(table + "(") }
        var replacement: String? = nil
        if built.count >= Database.indexesPerTable {
            // Full: one no fetch has asked for in this launch makes room, as an index an app still reads is asked
            // for every launch, and one it no longer reads, such as after an update changed its fetches, is not.
            let asked: [String: Bool] = indexes.withLock { (requests: inout IndexRequests) -> [String: Bool] in requests.asked }
            guard let unused: String = built.first(where: { (built: String) -> Bool in
                !asked.keys.contains { (asked: String) -> Bool in serves(built, asked) }
            }) else { return true }
            replacement = #"DROP INDEX main."\#(unused.replacingOccurrences(of: "\"", with: "\"\""))""#
        }
        let quoted: String = name.replacingOccurrences(of: "\"", with: "\"\"")
        let create: String = #"CREATE INDEX IF NOT EXISTS main."\#(quoted)" ON "\#(table)" (\#(columns.joined(separator: ", "))) WHERE \#(PredicateSQL.isValue(Connection.document))"#
        guard let drop: String = replacement else {
            try connection.check(sqlite3_exec(connection.handle, create, nil, nil, nil))
            return true
        }
        // One transaction, so a failure keeps the index being replaced.
        try connection.check(sqlite3_exec(connection.handle, "BEGIN", nil, nil, nil))
        defer { if sqlite3_get_autocommit(connection.handle) == 0 { sqlite3_exec(connection.handle, "ROLLBACK", nil, nil, nil) } }
        try connection.check(sqlite3_exec(connection.handle, "\(drop); \(create); COMMIT", nil, nil, nil))
        return true
    }

    // MARK: Indexes on text

    /// The version of the order the text collations give, which ``init(path:readOnlyURI:)`` keeps in a file's
    /// `user_version`: a 32-bit FNV-1a hash of the operating system's version, which names its build, so every update
    /// counts as a change, of this library's own collation code, numbered before it, and on Apple platforms of the
    /// locale the localized collations follow, as the process launched with it.
    ///
    /// A locale changed while the app runs leaves localized indexes in the old order until the next open. iOS ends
    /// apps when the language changes, and such an index only orders a page: no filter reads through it.
    static let collationVersion: Int32 = {
        var hash: UInt32 = 2_166_136_261
        #if canImport(Darwin)
        let locale: String = " \(Locale.current.identifier) \(Locale.current.collation.identifier)"
        #else
        let locale: String = ""
        #endif
        for byte: UInt8 in "3 \(ProcessInfo.processInfo.operatingSystemVersionString)\(locale)".utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        // Never 0, a new file's own `user_version`, so a new file is stamped as it opens.
        return Int32(bitPattern: hash == 0 ? 1 : hash)
    }()
}

extension Database.Connection {
    /// Rebuilds every index on text when the order of text changed since the file's were built, which ``Database/collationVersion`` tells.
    ///
    /// An index on text keeps rows in the order its collation gave when it was built: Swift's own `String` order,
    /// Foundation's lexical one, which an OS update can change, as a new Unicode version changes how some text
    /// normalizes, and on Apple platforms the localized ones, which also change with the user's locale. The index
    /// would then hand back pages in the old order. So the file keeps the version its indexes were built under, and
    /// an open under another rebuilds them. A file in use by another process may refuse, and then the next open tries again.
    mutating func rebuildStaleIndexes() {
        guard (try? pragma("user_version")) != Int64(Database.collationVersion) else { return }
        #if canImport(Darwin)
        let collations: String = "REINDEX SWIFT; REINDEX LEXICAL; REINDEX LOCALIZED; REINDEX LOCALIZED_STANDARD"
        #else
        let collations: String = "REINDEX SWIFT; REINDEX LEXICAL"
        #endif
        sqlite3_exec(handle, "\(collations); PRAGMA user_version = \(Database.collationVersion)", nil, nil, nil)
    }
}
