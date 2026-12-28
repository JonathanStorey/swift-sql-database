#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
@testable import Database
import Testing

/// Every kind of fetch, read every way SQLite can: whether the way a context chooses is about the quickest, and whether all find the same.
///
/// A cell of the grid is a condition, a shape (every value, a count, a sorted page or any 50), the indexes there are, and how many
/// drafts. The statements its fetch runs are run once more on their own, with those that weigh one way against another, and timed
/// against the same query read through no index, through each index in turn, as SQLite itself would, and with each way its condition
/// can be written.
@Suite(.serialized) struct ReadingGrid {
    struct Note: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        var title: String
        /// `rare` for a thousandth, `last` for a twentieth, those of the highest rank, and `common` for half of the others.
        var kind: String
        /// Two orders of the notes, neither the one they are stored in.
        var rank: Int
        var date: Int
        /// The order they are stored in.
        var added: Int
        /// In order within each of twenty runs, stored one after the other, as dates from as many devices are.
        var logged: Int
        /// What only an index of no use to the others is on.
        var size: Int
        var body: String
        @Reference var writer: Writer?
        @References var labels: [Label]
    }

    struct Writer: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        var name: String
    }

    struct Label: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        var name: String
    }

    enum Shape: String, CaseIterable {
        case all = "every one", sorted = "every one by rank", count, page = "first 50 by rank", unsorted = "any 50"
    }

    enum Indexes: String, CaseIterable {
        case none = "no index", other = "another's index", own = "its own indexes"
    }

    /// What one read costs, in nanoseconds, and what it found, which the order counts in when the query sorts.
    typealias Reading = (time: Double, found: Int)

    /// A small grid in every run: each way finds what the context's own does. No time is compared.
    @Test func everyWayFindsTheSame() throws { try Self.fill(count: 400) }

    /// The grid at 20,000 notes, printed where the way chosen takes half as long again as the quickest and 0.1 ms more. Of notes of 1.5
    /// KB, whose table is slower to read, only by their own values.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil), arguments: [30, 250]) func theQuickestWayIsChosen(words: Int) throws { try Self.fill(count: 20_000, words: words) }

    static func fill(count: Int, words length: Int = 30) throws {
        let isLarge: Bool = length > 100
        let isTimed: Bool = count > 1_000
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let database: Database = try Database(at: URL(filePath: path))
        let writers: [Writer] = (0..<count / 5).map { (index: Int) -> Writer in Writer(name: "Writer \(index)") }
        let labels: [Label] = (0..<22).map { (index: Int) -> Label in Label(name: "Label \(index)") }
        let notes: [Note] = (0..<count).map { (index: Int) -> Note in
            let rank: Int = index &* 7_919 % count
            let kind: String = rank >= count - count / 20 ? "last" : index % 1_000 == count / 20 ? "rare" : index % 2 == 0 ? "common" : "other"
            return Note(title: "Note \(index)", kind: kind, rank: rank, date: index &* 6_101 % count, added: index, logged: index % (count / 20) * 20 + index / (count / 20), size: index % 97,
                        body: String(repeating: "Words ", count: length))
        }
        let saving: Database.Context = Database.Context(database)
        saving.insert(writers)
        saving.insert(labels)
        saving.insert(notes)
        for (index, note): (Int, Note) in notes.enumerated() {
            if index % 50 != 3 { saving.insert(writers[index % writers.count], into: note.writer) }
            saving.insert((index % 4 == 0 ? [labels[0]] : []) + (index % 100 == 1 ? [labels[1]] : []) + (index % 50 == 7 ? [] : [labels[2 + index % 20]]), into: note.labels)
        }
        try saving.save()

        let (rare, last, common, words): (String, String, String, String) = ("rare", "last", "common", "Note 1")
        let (low, high, thirds): (Int, Int, Int) = (count / 400, count / 5, count * 2 / 3)
        let (writer, usual, seldom): (Writer, Label, Label) = (writers[7], labels[0], labels[1])
        let (name, label): (String, String) = (writer.name, seldom.name)
        var conditions: [(name: String, predicate: Predicate<Note>?)] = [
            ("everyone", nil),
            ("kind == rare", #Predicate { $0.kind == rare }),
            ("kind == last", #Predicate { $0.kind == last }),
            ("kind == common", #Predicate { $0.kind == common }),
            ("rank < few", #Predicate { $0.rank < low }),
            ("rank > most", #Predicate { $0.rank > high }),
            ("added > most", #Predicate { $0.added > high }),
            ("logged > most", #Predicate { $0.logged > high }),
            ("rank > two thirds", #Predicate { $0.rank > thirds }),
            ("logged > two thirds", #Predicate { $0.logged > thirds }),
            ("title.contains(some)", #Predicate { $0.title.contains(words) }),
            ("title.contains(none)", #Predicate { $0.title.contains("Page") }),
            ("kind == common && rank < few", #Predicate { $0.kind == common && $0.rank < low }),
            ("kind == common && title.contains(some)", #Predicate { $0.kind == common && $0.title.contains(words) }),
            ("kind == rare || rank < few", #Predicate { $0.kind == rare || $0.rank < low }),
            ("kind == common || rank > most", #Predicate { $0.kind == common || $0.rank > high }),
            ("writer == one", #Predicate { $0.writer == writer }),
            ("writer?.name == one", #Predicate { $0.writer?.name == name }),
            ("writer == nil", #Predicate { $0.writer == nil }),
            ("labels.contains(rare)", #Predicate { $0.labels.contains(seldom) }),
            ("labels.contains(common)", #Predicate { $0.labels.contains(usual) }),
            ("labels.contains { name == rare }", #Predicate { $0.labels.contains { $0.name == label } }),
            ("!labels.isEmpty", #Predicate { !$0.labels.isEmpty }),
            ("kind == common && labels.contains(common)", #Predicate { $0.kind == common && $0.labels.contains(usual) }),
        ]
        if isLarge { conditions.removeAll { (condition: (name: String, predicate: Predicate<Note>?)) -> Bool in condition.name.contains("writer") || condition.name.contains("labels") } }
        var slow: [(ratio: Double, line: String)] = []
        var cells: Int = 0
        for shape: Shape in Shape.allCases {
            for condition: (name: String, predicate: Predicate<Note>?) in conditions {
                for indexes: Indexes in Indexes.allCases {
                    let context: Database.Context = Database.Context(database)
                    try Self.removeIndexes(from: database)
                    if indexes != .none {
                        for _ in 0..<2 { _ = context.fetchCount(Note.self, where: #Predicate { $0.size == 98 }) }
                        if indexes == .own { for _ in 0..<2 { try Self.read(shape, condition.predicate, in: context) } }
                        try database.commit()
                    }
                    for drafts: Int in [0, 100] {
                        for note: Note in notes.prefix(drafts) {
                            var edited: Note = note
                            edited.title += " again"
                            context.insert(edited)
                        }
                        let title: String = "\(isLarge ? "large, " : "")\(condition.name), \(shape.rawValue), \(indexes.rawValue), \(drafts) drafts"
                        let (chosen, ways): (Reading, [(name: String, reading: Reading)]) = try Self.ways(shape, condition.predicate, in: context, isTimed: isTimed)
                        cells += 1
                        // Any 50 can be any.
                        if shape != .unsorted { for way: (name: String, reading: Reading) in ways { #expect(way.reading.found == chosen.found, "\(title), \(way.name)") } }
                        guard isTimed, let best: (name: String, reading: Reading) = ways.min(by: { $0.reading.time < $1.reading.time }) else { continue }
                        let ratio: Double = chosen.time / best.reading.time
                        if ratio > 1.5, chosen.time - best.reading.time > 100_000 {
                            slow.append((ratio, "GRID \(title): \(Int(chosen.time / 1_000)) µs, \(Int(best.reading.time / 1_000)) by \(best.name)"))
                        }
                    }
                }
            }
        }
        if isTimed {
            print("GRID \(slow.count) of \(cells) fetches\(isLarge ? " of large values" : "") take half as long again as the quickest way")
            for (_, line): (Double, String) in slow.sorted(by: { $0.ratio > $1.ratio }) { print(line) }
        }
    }

    /// Drops every index fetches built, and forgets what they asked for.
    static func removeIndexes(from database: Database) throws {
        database.indexes.withLock { (requests: inout Database.IndexRequests) -> Void in requests = (asked: [:], wanted: [:]) }
        database.connection.withLock { (connection: inout Database.Connection) -> Void in
            for name: String in indexes(of: [table, Database.tableName(for: Writer.self), Database.tableName(for: Label.self)], in: connection.handle!, schema: "main") { #expect(sqlite3_exec(connection.handle, "DROP INDEX main." + quoted(name), nil, nil, nil) == SQLITE_OK) }
        }
    }

    /// The notes' table.
    static let table: String = Database.tableName(for: Note.self)

    static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// The names of the indexes fetches built on `tables`.
    static func indexes(of tables: [String], in handle: OpaquePointer, schema: String) -> [String] {
        var statement: OpaquePointer? = nil
        sqlite3_prepare_v2(handle, "SELECT name FROM \(schema).sqlite_schema WHERE type = 'index' AND name LIKE '%(%'", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
        return names.filter { (name: String) -> Bool in tables.contains { (table: String) -> Bool in name.hasPrefix(table + "(") } }.sorted()
    }

    static func read(_ shape: Shape, _ predicate: Predicate<Note>?, in context: Database.Context) throws {
        context.forgetLists()
        switch shape {
        case .all: _ = context.fetch(Note.self, where: predicate)
        case .sorted: _ = context.fetch(Note.self, where: predicate, sortedBy: [SortDescriptor(\.rank)])
        case .count: _ = context.fetchCount(Note.self, where: predicate)
        case .page: _ = context.fetch(Note.self, where: predicate, sortedBy: [SortDescriptor(\.rank)], limit: 50)
        case .unsorted: _ = context.fetch(Note.self, where: predicate, limit: 50)
        }
    }

    /// What the statements `context` runs for a fetch cost, and each other way to read the same.
    static func ways(_ shape: Shape, _ predicate: Predicate<Note>?, in context: Database.Context, isTimed: Bool) throws -> (chosen: Reading, others: [(name: String, reading: Reading)]) {
        let handle: OpaquePointer = context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in Int(bitPattern: drafts.handle) }.pointer
        // Once before, so what it settles and compiles is not counted.
        try read(shape, predicate, in: context)
        let run: [String] = try statements(on: handle) { try read(shape, predicate, in: context) }
            .filter { (sql: String) -> Bool in sql.contains(" AS shown") || sql.contains("max(rowid)") }
        let isOrdered: Bool = shape == .page || shape == .sorted
        let most: Int = shape == .unsorted ? 50 : .max

        // A walk that the fetch gave up for the table stops as early here.
        var steps: Int32 = 0
        // The condition each way it can be written, each as the context would run it.
        var written: [(name: String, sql: String)] = [("", run.last!)]
        if let predicate {
            let query: PredicateSQL = try PredicateSQL(predicate, on: Database.Connection.document, isPage: shape == .page)
            var queries: [(name: String, query: PredicateSQL)] = [("listing, ", query), ("testing each, ", query.testingEach)]
            if let walking: PredicateSQL = query.walking { queries += [("walking, ", walking), ("walking and testing each, ", walking.testingEach)] }
            steps = try context.drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int32 in try Database.Context.way(through: Self.table, where: query, orderedBy: [SortDescriptor(\Note.rank).sql(on: Database.Connection.document)!], limit: 50, drafts: &drafts).steps ?? 0 }
            let order: [String] = isOrdered ? [SortDescriptor(\Note.rank).sql(on: Database.Connection.document)!] : []
            for (name, query): (String, PredicateSQL) in queries {
                written += try statements(on: handle) {
                    try context.drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
                        if shape == .count { _ = try Database.Context.count(in: Self.table, where: query, drafts: &drafts) } else if let statement: OpaquePointer = try Database.Context.list(Self.table, by: Database.Context.way(through: Self.table, where: query, orderedBy: order, drafts: &drafts), orderedBy: order, limit: shape == .page ? 50 : nil, selecting: Database.Connection.document + ", id", drafts: &drafts) {
                            sqlite3_step(statement)
                            sqlite3_reset(statement)
                            sqlite3_clear_bindings(statement)
                        }
                    }
                }.filter { (sql: String) -> Bool in sql.contains(" AS shown") }.suffix(1).map { (sql: String) -> (name: String, sql: String) in (name, sql) }
            }
        }

        #expect(run.last!.contains("FROM container.\(quoted(Self.table)) AS shown"))
        // Each through no index, SQLite's choice of any, or one of them.
        let table: String = "FROM container.\(quoted(Self.table)) AS shown"
        let names: [String] = indexes(of: [Self.table], in: handle, schema: "container")
        var ways: [(name: String, sql: String)] = []
        for (way, sql): (String, String) in written {
            var free: String = sql.replacingOccurrences(of: "+" + Database.Connection.document, with: Database.Connection.document)
            for name: String in names { free = free.replacingOccurrences(of: " INDEXED BY " + quoted(name), with: "") }
            for (index, source): (String, String) in [("the table", " NOT INDEXED"), ("SQLite's choice", "")] + names.map({ (name: String) -> (String, String) in ("index " + name.replacingOccurrences(of: Database.Connection.document, with: "document"), " INDEXED BY " + quoted(name)) }) {
                let spelled: String = free.replacingOccurrences(of: table, with: table + source)
                if !ways.contains(where: { $0.sql == spelled }) { ways.append((way + index, spelled)) }
            }
        }
        var others: [(name: String, reading: Reading)] = []
        for (name, sql): (String, String) in ways {
            // An index the query cannot use does not compile.
            if let reading: Reading = Self.time([sql], on: handle, most: most, isOrdered: isOrdered, isTimed: isTimed) { others.append((name, reading)) }
        }
        let chosen: Reading = try #require(Self.time(run, on: handle, most: most, isOrdered: isOrdered, isTimed: isTimed, steps: shape == .page ? steps : 0))
        return (chosen, others)
    }

    /// The best of a few runs of `statements`, one after the other, all but the last for no more than `steps` of SQLite's own when that is
    /// not 0, or nil when one does not compile. What the last finds is what they find.
    static func time(_ statements: [String], on handle: OpaquePointer, most: Int, isOrdered: Bool, isTimed: Bool, steps: Int32 = 0) -> Reading? {
        var compiled: [OpaquePointer] = []
        defer { for statement: OpaquePointer in compiled { sqlite3_finalize(statement) } }
        for sql: String in statements {
            var statement: OpaquePointer? = nil
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
            compiled.append(statement)
        }
        var best: Reading = (.infinity, 0)
        var spent: Double = 0
        // Quick ones more often, as they vary more.
        for _ in 0..<(isTimed ? 20 : 1) where spent < 6_000_000 {
            var found: Int = 0
            let elapsed: Duration = ContinuousClock().measure {
                for (index, statement): (Int, OpaquePointer) in compiled.enumerated() {
                    if steps > 0 {
                        sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 1)
                        sqlite3_progress_handler(handle, index < compiled.count - 1 ? steps : 0, { (_: UnsafeMutableRawPointer?) -> Int32 in 1 }, nil)
                    }
                    found = 0
                    var read: Int = 0
                    while read < most, sqlite3_step(statement) == SQLITE_ROW {
                        read += 1
                        var hash: Int = 0
                        if sqlite3_column_count(statement) == 1 { hash = Int(sqlite3_column_int64(statement, 0)) } else {
                            // The document is read, as a fetch reads it, and the id tells it.
                            hash = Int(sqlite3_column_bytes(statement, 0)) & 0
                            if let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, 1) { for byte: UInt8 in UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 1))) { hash = hash &* 31 &+ Int(byte) } }
                        }
                        found = (isOrdered ? found &* 33 : found) &+ hash
                    }
                    sqlite3_reset(statement)
                }
            }
            let time: Double = Benchmark.nanoseconds(elapsed)
            best = (min(best.time, time), found)
            spent += time
        }
        return best
    }

    /// Each statement `body` starts on `handle`, with its values written in.
    static func statements(on handle: OpaquePointer, _ body: () throws -> Void) throws -> [String] {
        final class Trace { var statements: [String] = [] }
        let trace: Trace = Trace()
        sqlite3_trace_v2(handle, UInt32(SQLITE_TRACE_STMT), { (_: UInt32, context: UnsafeMutableRawPointer?, statement: UnsafeMutableRawPointer?, _: UnsafeMutableRawPointer?) -> Int32 in
            if let context, let statement, let sql: UnsafeMutablePointer<CChar> = sqlite3_expanded_sql(OpaquePointer(statement)) {
                Unmanaged<Trace>.fromOpaque(context).takeUnretainedValue().statements.append(String(cString: sql))
                sqlite3_free(sql)
            }
            return 0
        }, Unmanaged.passUnretained(trace).toOpaque())
        defer { sqlite3_trace_v2(handle, 0, nil, nil) }
        try body()
        return withExtendedLifetime(trace) { trace.statements }
    }
}

private extension Int {
    /// The connection at this address, which leaves its lock as a number.
    var pointer: OpaquePointer { OpaquePointer(bitPattern: self)! }
}
