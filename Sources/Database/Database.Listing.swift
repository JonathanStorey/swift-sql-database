#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database.Connection {
    /// Runs `body` in one read transaction, so every statement in it reads the same commit of each attached
    /// database, such as a context's container, and what it writes lands when it returns.
    ///
    ///     let values: [Note] = try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Note] in … }
    ///
    /// It writes only the rows ``settle(_:)`` keeps in `temp`. The drafts in `main` keep no journal to roll back, so
    /// no draft is written inside it.
    mutating func snapshot<R>(_ body: (inout Database.Connection) throws -> sending R) throws -> sending R {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Deferred: the container's snapshot is taken by the first statement that reads it.
        let begin: OpaquePointer = try statement("BEGIN")
        let begun: Int32 = sqlite3_step(begin)
        sqlite3_reset(begin)
        guard begun == SQLITE_DONE else { throw DatabaseError(code: begun, handle: handle) }
        do {
            let result: R = try body(&self)
            let commit: OpaquePointer = try statement("COMMIT")
            let committed: Int32 = sqlite3_step(commit)
            sqlite3_reset(commit)
            guard committed == SQLITE_DONE else { throw DatabaseError(code: committed, handle: handle) }
            return result
        } catch {
            // What was settled may have rolled back with it, so the next list fetch settles again.
            checked.removeAll()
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
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer = try statement("PRAGMA \(name)")
        defer { sqlite3_reset(statement) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return sqlite3_column_int64(statement, 0)
    }

    /// Settles in memory each row of the container's table for `schema` that waits for a merge the server left, and
    /// keeps its value, or NULL for a deletion, in `temp."<table>.settled"`, where a list fetch reads it in place of
    /// the container's row. What was settled before is cleared first, as it may have merged since.
    ///
    /// Another connection, such as an extension's that downloads with no type registered, can leave such rows at any
    /// time. Usually this is one look through the rows waiting to merge, through their index, that finds none and
    /// writes nothing. A missing table means none.
    mutating func settle(_ schema: Database.Schema) throws {
        let table: String = schema.table
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Nothing settled before has no table to clear.
        if let clear: OpaquePointer = try statement(ifTablesExist: #"DELETE FROM temp."\#(table).settled""#) {
            let cleared: Int32 = sqlite3_step(clear)
            sqlite3_reset(clear)
            guard cleared == SQLITE_DONE else { throw DatabaseError(code: cleared, handle: handle) }
            settled.remove(table)
        }

        // Through the `waiting` index: failed rows wait for the app, and rows with no base merge nothing.
        let sql: String = #"""
            SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM container."\#(table)"
            WHERE ours IS NOT NULL AND base IS NOT NULL AND failure IS NULL
            """#
        guard let waiting: OpaquePointer = try statement(ifTablesExist: sql) else { return }
        var rows: [Database.Row] = []
        do {
            defer { sqlite3_reset(waiting) }
            var stepped: Int32 = sqlite3_step(waiting)
            while stepped == SQLITE_ROW {
                rows.append(Self.row(try Self.rowID(waiting, 8), from: waiting))
                stepped = sqlite3_step(waiting)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        guard !rows.isEmpty else { return }

        // Shaped as a row, `ours` holding the settled value, so a list fetch's test reads it as it reads the others.
        let create: String = #"CREATE TABLE IF NOT EXISTS temp."\#(table).settled" (id ANY PRIMARY KEY NOT NULL, ours BLOB, theirs BLOB) STRICT"#
        let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
        guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
        let insert: OpaquePointer = try statement(#"INSERT INTO temp."\#(table).settled" (id, ours) VALUES (?1, ?2)"#)
        for row: Database.Row in rows {
            let settled: Database.Row = row.resolved(using: schema)
            defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
            var code: Int32 = try Self.bind(settled.id, to: insert, at: 1)
            if code == SQLITE_OK { code = Self.bind(settled.value, to: insert, at: 2) }
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            let stepped: Int32 = sqlite3_step(insert)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        self.settled.insert(table)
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

    /// The kept statement, bound, that reads `selecting`, such as ``document`` or `count(*)`, over the rows a context
    /// shows in `table`, those `predicate` selects or all, sorted by `order` then by id, at most `limit`, in one query
    /// over the context's drafts, the rows ``settle(_:)`` kept, and the container's rows: each id's draft when
    /// it has one, otherwise its settled value, otherwise the container's, and never a deletion. Nil when no source
    /// holds a row. The caller steps it, then resets it.
    ///
    /// `predicate` and `order` read ``document``, so an index the container has on an expression they spell serves
    /// them.
    ///
    /// Each source is one arm of a `UNION ALL`, with the condition written into each arm, so SQLite tests every row
    /// where it reads it; its constants are numbered parameters, so each binds once however many arms spell it. A
    /// source with no rows has no arm, and nothing checks for its ids: with no drafts, the query reads the container
    /// alone, as a query of one table, which an index can answer outright. With drafts, the container's arm is sorted
    /// and limited on its own as well, since only its first `limit` rows can make the page: through an index, it stops
    /// there rather than reading the table.
    ///
    /// Which sources hold rows is known without reading them: the drafts' tables written since they were last
    /// cleared, ``Connection/changed``, and the tables settled, ``Connection/settled``. The container's table is read
    /// unless it is not made yet.
    mutating func list(_ table: String, by way: Way, orderedBy order: [String], limit: Int?, selecting: String) throws -> OpaquePointer? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let drafted: Bool = changed.contains(table)
        let settled: Bool = self.settled.contains(table)
        let predicate: PredicateSQL? = way.predicate
        let arguments: [any Sendable] = predicate?.arguments ?? []

        // Drafts and settled rows are few, so their relationships are tested one by one rather than listed once more.
        let eachTest: String = drafted || settled ? Self.test(predicate?.testingEach) : way.test
        let sorted: String = order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", ") + ", id"
        // The limit's parameter follows the predicate's constants, the same one wherever it is spelled.
        let limited: String = limit == nil ? "" : " LIMIT ?\(arguments.count + 1)"
        // Each source's rows, leaving out the ids an earlier source holds: a draft replaces its row, and a draft or
        // settled row that is a deletion hides it, as the test drops it.
        let notDrafted: String = #"NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
        let notSettled: String = #"NOT EXISTS (SELECT 1 FROM temp."\#(table).settled" AS settled WHERE settled.id = shown.id)"#
        var arms: [String] = []
        if drafted { arms.append(#"SELECT id, ours, theirs FROM main."\#(table)" AS shown WHERE "# + eachTest) }
        if settled { arms.append(#"SELECT id, ours, theirs FROM temp."\#(table).settled" AS shown WHERE "# + (drafted ? notDrafted + " AND " : "") + eachTest) }
        // The container's rows, from `FROM` on.
        let saving: String = "FROM " + way.source + " WHERE " + (drafted ? notDrafted + " AND " : "") + (settled ? notSettled + " AND " : "") + way.test
        // The container alone is one table, sorted and limited as it is read. Beside other arms, only its first
        // `limit` rows can make the page, so its arm stops there, in a subquery of its own, as an arm of a compound
        // cannot sort alone.
        let sql: String = arms.isEmpty
            ? "SELECT \(selecting) " + saving + sorted + limited
            : "SELECT \(selecting) FROM (" + (arms + ["SELECT * FROM (SELECT id, ours, theirs \(saving)\(limit == nil ? "" : sorted + limited))"]).joined(separator: " UNION ALL ") + ")" + sorted + limited
        let related: String = try self.related(to: predicate)
        let statement: OpaquePointer
        do { statement = try self.statement(listing: related + sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // The container's table is not made yet: the other sources alone.
            guard !arms.isEmpty else { return nil }
            statement = try self.statement(listing: related + "SELECT \(selecting) FROM (" + arms.joined(separator: " UNION ALL ") + ")" + sorted + limited)
        }

        // Each constant once, in its numbered place, then the limit.
        var code: Int32 = try Self.bind(arguments, to: statement)
        if code == SQLITE_OK, let limit { code = sqlite3_bind_int64(statement, Int32(arguments.count + 1), Int64(limit)) }
        guard code == SQLITE_OK else {
            let error: DatabaseError = DatabaseError(code: code, handle: handle)
            sqlite3_clear_bindings(statement)
            throw error
        }
        return statement
    }

    /// What a row a context shows meets: it holds a value, not a deletion, that `predicate` selects.
    /// With `isIndexed` false, no index of the container that leaves deletions out is read for it.
    private static func test(_ predicate: PredicateSQL?, isIndexed: Bool = true) -> String {
        let isValue: String = PredicateSQL.isValue(isIndexed ? document : "+" + document)
        guard let predicate else { return isValue }
        return predicate.testsValue ? predicate.condition : isValue + " AND " + predicate.condition
    }

    /// The names of the indexes fetches built on `table` of the container.
    private mutating func builtIndexes(on table: String) throws -> [String] {
        if let names: [String] = built[table] { return names }
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        var names: [String] = []
        let statement: OpaquePointer = try self.statement("SELECT name FROM container.sqlite_schema WHERE tbl_name = ?1 AND type = 'index'")
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let code: Int32 = try Self.bind([table], to: statement)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        var stepped: Int32 = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
            let name: String = String(cString: sqlite3_column_text(statement, 0))
            if name.hasPrefix(table + "(") { names.append(name) }
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        built[table] = names
        return names
    }

    /// Whether the container has an index that begins with `columns` of `table`.
    private mutating func isIndexed(_ columns: [String], of table: String) throws -> Bool {
        let names: [String] = try builtIndexes(on: table)
        guard !names.isEmpty else { return false }
        // A `String`, not a `Substring`, whose characters would be compared one by one.
        let name: String = String(Database.indexName(columns, on: table).dropLast())
        return names.contains { (built: String) -> Bool in built.hasPrefix(name) }
    }

    /// How a fetch reads the container: its predicate, spelled for that, the container's table as `shown`, and the test of its rows.
    ///
    /// A page that walks an index in its order may go through nearly the whole table before it is full. It stops after `steps` of
    /// SQLite's own, and what is left of it is read from the table. It `isFar`, and indexes on the sides of its `||` would have been
    /// quicker, once it went through more than `most` values.
    typealias Way = (predicate: PredicateSQL?, source: String, test: String, steps: Int32?, most: Int64?)

    /// The quickest way to read what `predicate` selects in `table` of the container, in `order`: the one place that chooses.
    ///
    /// A value opened through an index costs about five read in the table's own order, so each choice asks how many values an index
    /// would open. Where that is not known, SQLite counts them in the index, only as far as the choice needs.
    ///
    /// - A count reads an index alone when one holds all it tests, and never opens a value.
    /// - An equality searches its index. A range, or an `||`, does when it finds at most a fifth of the table, and a range also where
    ///   its values follow the order they were added in.
    /// - A page of the first few in an index's order walks it, testing each value, unless its `||` or its test of a relationship finds
    ///   so few that sorting them is quicker: where their number squared is the limit times how many values there are. The 50 newest
    ///   notes with a label a few have are found by listing those few. When a quarter have it, the walk stops after about 200.
    /// - Any other fetch reads the table, or an index that holds all it tests, as one on the title does for
    ///   `$0.title.contains("plan")`. SQLite would take any index for that, so it is named, or kept off.
    mutating func way(through table: String, where predicate: PredicateSQL?, orderedBy order: [String] = [], limit: Int? = nil, isCount: Bool = false) throws -> Way {
        let shown: String = #"container."\#(table)" AS shown"#
        /// Through the index SQLite finds, as every one it can search or walk serves the fetch.
        func indexed(_ predicate: PredicateSQL?, steps: Int32? = nil, most: Int64? = nil) -> Way { (predicate, shown, Self.test(predicate), steps, most) }
        guard predicate != nil || !order.isEmpty else { return isCount ? indexed(nil) : Self.whole(table, where: nil) }
        // The few rows asked for by their ids are found by the table's own index.
        if let predicate, predicate.isByID { return indexed(predicate) }
        // A count of an `||` is read from the indexes of its sides, or tests each value, as it is spelled.
        if isCount, let predicate, predicate.testsValue { return indexed(predicate) }

        let selected: PredicateSQL? = predicate
        var predicate: PredicateSQL? = predicate
        /// About how many rows `source` has, as they are numbered when they are added.
        func rows(_ source: String, _ connection: inout Database.Connection) throws -> Double {
            guard let rows: OpaquePointer = try connection.statement(ifTablesExist: "SELECT max(rowid) FROM \(source)") else { return 0 }
            defer { sqlite3_reset(rows) }
            return sqlite3_step(rows) == SQLITE_ROW ? Double(sqlite3_column_int64(rows, 0)) : 0
        }
        /// `selecting` over the first `limit` rows of `list`, a query that reads what `predicate` does.
        func count(_ list: String, _ predicate: PredicateSQL, limit: Int64, selecting: String = "count(*)", _ connection: inout Database.Connection) throws -> Int64 {
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // Its last parameter is one past the predicate's, as a list's limit is.
            let count: OpaquePointer = try connection.statement(listing: connection.related(to: predicate) + "SELECT \(selecting) FROM (\(list) LIMIT ?\(predicate.arguments.count + 1))")
            defer { sqlite3_reset(count); sqlite3_clear_bindings(count) }
            let code: Int32 = try Self.bind(predicate.arguments + [limit], to: count)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            let stepped: Int32 = sqlite3_step(count)
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            return sqlite3_column_int64(count, 0)
        }
        let saved: String = #"container."\#(table)""#
        // Whether an index serves each side of an `||`.
        var isServed: Bool = false
        if let predicate, !predicate.alternatives.isEmpty {
            isServed = try predicate.alternatives.allSatisfy { (columns: [String]) throws -> Bool in try isIndexed(columns, of: table) }
        }

        // The first few of a sort an index gives, or any few whose relationships are tested, which stop as soon as they are found.
        var isPage: Bool = false
        if limit != nil, !order.isEmpty {
            let first: String = Database.indexColumns(sortedBy: order)[0]
            isPage = try isIndexed((predicate?.equalities ?? []) + [first], of: table) || isIndexed([first], of: table)
        }
        if let limit, isPage || order.isEmpty && predicate?.choices.isEmpty == false {
            let all: Double = try rows(saved, &self)
            let most: Int64 = Int64((Double(limit) * all).squareRoot())
            if let query: PredicateSQL = predicate {
                if isPage, isServed, try count("SELECT 1 FROM \(shown) WHERE \(query.condition)", query, limit: most + 1, &self) <= most { return indexed(query) }
                let walking: PredicateSQL = isPage ? query.walking ?? query : query
                // A test that must fail, as `isEmpty` is, usually does for few, and is made of each, as is one whose list is read
                // from every relationship, which counting it would read too.
                let isListed: Bool = try walking.choices.contains { (choice: (listed: String, list: String, tested: String, isWhole: Bool)) throws -> Bool in
                    try !choice.isWhole && !walking.condition.contains("(NOT " + choice.listed) && count(choice.list, walking, limit: most + 1, &self) <= most
                }
                if isPage, isListed { return indexed(walking) }
                if !isListed { predicate = walking.testingEach }
            }
            if isPage {
                // Drafts and settled rows are read whole before the first, which says nothing of how far the walk went.
                // Testing a relationship of each takes more.
                var steps: Double = all * (predicate?.choices.isEmpty ?? true ? 1 : 40)
                if changed.contains(table) { steps += try rows(#"main."\#(table)""#, &self) * 40 }
                if settled.contains(table) { steps += try rows(#"temp."\#(table).settled""#, &self) * 40 }
                return indexed(predicate, steps: Int32(clamping: Int64(steps) + 1_000), most: selected?.walking == nil || changed.contains(table) || settled.contains(table) ? nil : most)
            }
        }
        // Everything, or all from one value on, in an index's order: sorting them instead is quicker only in a large table.
        if limit == nil, let first: String = order.isEmpty ? nil : Database.indexColumns(sortedBy: order)[0], predicate?.orderings.contains(first) ?? true, try isIndexed([first], of: table) { return indexed(predicate) }
        guard let predicate else { return Self.whole(table, where: nil) }

        // A search. An equality finds few, or finds them in the table's order.
        for column: String in predicate.equalities where try isIndexed([column], of: table) { return indexed(predicate) }
        let range: String? = try predicate.orderings.first { (column: String) throws -> Bool in try isIndexed([column], of: table) }
        if isServed || range != nil {
            if isCount || limit != nil && order.isEmpty { return indexed(predicate) }
            let found: String = isServed ? predicate.condition : Self.test(nil) + " AND " + (range.flatMap { (range: String) -> String? in predicate.ranges[range] } ?? predicate.condition)
            let few: Int64 = Int64(try rows(saved, &self) / 5)
            if try count("SELECT 1 FROM \(shown) WHERE \(found)", predicate, limit: few + 1, &self) <= few { return indexed(predicate) }
            // Values that follow the order they were added in, as dates do, are opened in the table's order: the first 200 lie in few
            // groups of 16 rows, about a page each, where scattered ones have a group each.
            return try !isServed && count("SELECT rowid AS row FROM \(shown) WHERE \(found)", predicate, limit: 200, selecting: "count(DISTINCT row / 16)", &self) < 50 ? indexed(predicate) : Self.whole(table, where: predicate)
        }
        // No index holds what an `||` tests of each side, or a test that reads no stored value or more than those.
        guard !predicate.testsValue, !predicate.values.isEmpty else { return Self.whole(table, where: predicate) }
        for name: String in try builtIndexes(on: table) where predicate.values.values.allSatisfy({ (value: String) -> Bool in name.contains(value) }) {
            // Its columns, as it spells them: SQLite reads text from an index only where the test names the collation too.
            var test: String = predicate.condition
            var rest: String = test
            for value: String in predicate.values.values {
                let collated: String = value + " COLLATE SWIFT"
                rest = rest.replacingOccurrences(of: value, with: "")
                if name.contains(collated) {
                    test = test.replacingOccurrences(of: collated, with: value).replacingOccurrences(of: value, with: collated)
                } else if name.contains(value + " COLLATE") {
                    rest = Self.document
                }
            }
            if !rest.contains(Self.document) {
                return (predicate, shown + " INDEXED BY \"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"", PredicateSQL.isValue(Self.document) + " AND " + test, nil, nil)
            }
        }
        return Self.whole(table, where: predicate)
    }

    /// The way that reads all of `table` in its own order, testing each value.
    private static func whole(_ table: String, where predicate: PredicateSQL?) -> Way {
        (predicate, #"container."\#(table)" AS shown"#, test(predicate?.walking ?? predicate, isIndexed: false), nil, nil)
    }

    /// Binds each of a predicate's `arguments` in its numbered place. Each bind runs only while the ones before it succeeded, so the
    /// first error is the one returned.
    private static func bind(_ arguments: [any Sendable], to statement: OpaquePointer) throws -> Int32 {
        var code: Int32 = SQLITE_OK
        for (offset, argument): (Int, any Sendable) in arguments.enumerated() where code == SQLITE_OK {
            let index: Int32 = Int32(offset + 1)
            switch argument {
            case let integer as Int64: code = sqlite3_bind_int64(statement, index, integer)
            case let number as Double: code = sqlite3_bind_double(statement, index, number)
            case let text as String: code = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
            case let jsonb as Data: code = bind(jsonb, to: statement, at: index)
            case let id as Database.Row.ID: code = try bind(id, to: statement, at: index)
            default: code = sqlite3_bind_null(statement, index)
            }
        }
        return code
    }

    /// The `WITH` that gives `predicate` what it reads through relationships, each table by its ``PredicateSQL/shown(_:)`` name as
    /// the context shows it, or nothing for a predicate that reads none.
    ///
    /// A table is written into the query where it is used, so an index serves it as it would the table itself. What a test found is
    /// kept, as the condition can read it more than once.
    private mutating func related(to predicate: PredicateSQL?) throws -> String {
        guard let predicate, !predicate.related.isEmpty else { return "" }
        let document: String = Database.Connection.document
        var tables: [String] = [Database.Relationship.table]
        for (type, _): (any (Codable & SendableMetatype).Type, [String]) in predicate.related {
            let table: String = Database.tableName(for: type)
            if !tables.contains(table) { tables.append(table) }
        }
        let shown: [String] = try tables.map { (table: String) throws -> String in
            let isRelationship: Bool = table == Database.Relationship.table
            let isServed: Bool = try !isRelationship && predicate.related.contains { (type: any (Codable & SendableMetatype).Type, columns: [String]) throws -> Bool in
                try Database.tableName(for: type) == table && !columns.isEmpty && isIndexed([columns[0]], of: table)
            }
            // Only one with both ends is a relationship.
            let columns: String = isRelationship ? #"id, "source.type", "source.id", property, "target.type", "target.id", added"# : "id, ours, theirs"
            let test: String = isRelationship ? #"typeof("source.id") = 'text' AND typeof("target.id") = 'text'"# : PredicateSQL.isValue(isServed ? document : "+" + document)
            var hiding: [String] = []
            var arms: [String] = []
            for source: String in [changed.contains(table) ? #"main."\#(table)""# : nil, settled.contains(table) && !isRelationship ? #"temp."\#(table).settled""# : nil, #"container."\#(table)""#].compactMap({ $0 }) {
                // A table not made yet holds nothing.
                guard try statement(ifTablesExist: "SELECT 1 FROM \(source)") != nil else { continue }
                arms.append("SELECT \(columns) FROM \(source) AS held WHERE " + (hiding.map { (source: String) -> String in "NOT EXISTS (SELECT 1 FROM \(source) AS other WHERE other.id = held.id)" } + [test]).joined(separator: " AND "))
                hiding.append(source)
            }
            if arms.isEmpty { arms = ["SELECT " + columns.split(separator: ", ").map { (_: Substring) -> String in "NULL" }.joined(separator: ", ") + " WHERE 0"] }
            return "\(PredicateSQL.shown(table))(\(columns)) AS NOT MATERIALIZED (\(arms.joined(separator: " UNION ALL ")))"
        }
        let found: [String] = predicate.found.enumerated().map { (index: Int, sql: String) -> String in "found\(index) AS MATERIALIZED (\(sql))" }
        return "WITH " + (shown + found).joined(separator: ", ") + " "
    }

    /// Runs `body` on each value of `type` a context shows in `table`, with its id, those `predicate` selects or all, sorted
    /// by `order` then by id, at most `limit`, as ``list(_:by:orderedBy:limit:selecting:)`` reads them. A value that
    /// does not decode as `type` is skipped.
    ///
    ///     let query: PredicateSQL = try PredicateSQL(predicate, on: Database.Connection.document)
    ///     try drafts.forEachValue(of: Note.self, in: "Note", where: query, orderedBy: ["(coalesce(ours, theirs) ->> '$.title') COLLATE SWIFT"], limit: 50) { notes.append($1) }
    ///
    /// Each value is decoded in place, from SQLite's own buffer. A value that does not decode, or decodes with another
    /// id, takes no place in the limit: when a sorted page meets one, the query runs once more in the same snapshot,
    /// without a limit, skipping the rows already read, as the id breaks every tie in its order.
    ///
    /// - Returns: Whether a page went through more values along its sort than indexes on the sides of its `||` would have found.
    @discardableResult mutating func forEachValue<T: Decodable & Identifiable & SendableMetatype>(
        of type: T.Type, in table: String, where predicate: PredicateSQL?, orderedBy order: [String] = [], limit: Int? = nil, _ body: (Database.Row.ID, T) -> Void
    ) throws -> Bool where T.ID: Encodable {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        if limit == 0 { return false }
        // A sorted page lets SQLite keep only the first `limit` rows as it sorts. Unsorted, one pass reads rows until
        // enough decode, so it needs no limit.
        var bound: Int? = order.isEmpty ? nil : limit
        var skipped: Int = 0
        var count: Int = 0
        let decoder: JSONBDecoder = JSONBDecoder(assets: schemas[Database.tableName(for: type)]?.assets)
        // Told each row it reads, when the type has relationships.
        let linking: Linking? = Linking.current
        var way: Way = try self.way(through: table, where: predicate, orderedBy: order, limit: limit)
        var isFar: Bool = false
        reading: while let statement: OpaquePointer = try list(table, by: way, orderedBy: order, limit: bound, selecting: Database.Connection.document + ", id") {
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            // Interrupted once it takes so many steps, counted from here.
            sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 1)
            if let steps: Int32 = way.steps { sqlite3_progress_handler(handle, steps, { (_: UnsafeMutableRawPointer?) -> Int32 in 1 }, nil) }
            defer { sqlite3_progress_handler(handle, 0, nil, nil) }
            var read: Int = 0
            var stepped: Int32 = sqlite3_step(statement)
            while stepped == SQLITE_ROW {
                read += 1
                // Its address passes through an `Int`, so the value decoded from it does not share the statement's
                // isolation region and can be sent to the caller.
                let address: Int = Int(bitPattern: sqlite3_column_blob(statement, 0))
                if read > skipped, let bytes: UnsafeRawPointer = UnsafeRawPointer(bitPattern: address) {
                    let document: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                    let id: Database.Row.ID = try Self.rowID(statement, 1)
                    linking?.value?.id = id.text
                    // Another record's value, whose id is not the row's, is skipped too.
                    if let value: T = try? decoder.decode(type, from: document), try Database.Row.ID(id: value.id) == id {
                        body(id, value)
                        count += 1
                        if count == limit { break }
                    }
                }
                stepped = sqlite3_step(statement)
            }
            if let most: Int64 = way.most { isFar = sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 1) > most }
            if count == limit { break reading }
            if stepped == SQLITE_INTERRUPT, way.steps != nil {
                // The rest of the page from the table, sorted the same.
                (way, skipped) = (Self.whole(table, where: predicate), max(read, skipped))
                continue
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            // A full page short of values hid unreadable rows: read on past them, once.
            guard let page: Int = bound, read == page else { break }
            skipped = read
            bound = nil
        }
        return isFar
    }

    /// Runs `body` on each value of `type` a context shows in `table` whose id is one of `ids`, as a relationship holds them, in their
    /// order and with the id's place, or on nil for one it does not show.
    ///
    ///     try drafts.forEachValue(of: Tag.self, ids: ["fiction", "classic"], in: "Tag") { (_: Int, tag: Tag?) in … }
    ///
    /// One statement, bound and stepped once for each: faster than one query for all of them, which would keep their order and
    /// find each again by its id.
    mutating func forEachValue<T: Decodable & Identifiable & SendableMetatype>(of type: T.Type, ids: [String], in table: String, _ body: (Int, T?) -> Void) throws where T.ID: Encodable {
        let decoder: JSONBDecoder = JSONBDecoder(assets: schemas[Database.tableName(for: type)]?.assets)
        let linking: Linking? = Linking.current
        try forEachRow(ids: ids, in: table, selecting: Database.Connection.document) { (index: Int, row: (key: Database.Row.ID, statement: OpaquePointer)?) -> Void in
            linking?.value?.id = ids[index]
            // As in `forEachValue(of:in:where:orderedBy:limit:_:)`.
            guard let row, let bytes: UnsafeRawPointer = UnsafeRawPointer(bitPattern: Int(bitPattern: sqlite3_column_blob(row.statement, 0))),
                  let value: T = try? decoder.decode(type, from: UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row.statement, 0)))),
                  (try? Database.Row.ID(id: value.id)) == row.key else { return body(index, nil) }
            body(index, value)
        }
    }

    /// How many of `ids`, as a relationship holds them, a context shows a value for in `table`. Nothing is decoded.
    mutating func count(ids: [String], in table: String) throws -> Int {
        var count: Int = 0
        try forEachRow(ids: ids, in: table, selecting: "1") { (_: Int, row: (key: Database.Row.ID, statement: OpaquePointer)?) -> Void in if row != nil { count += 1 } }
        return count
    }

    /// Runs `body` on the row of each of `ids`, as a relationship holds them, that a context shows in `table`, or on nil for none: the
    /// key it was found by, and the statement ``list(_:by:orderedBy:limit:selecting:)`` makes, on that row.
    private mutating func forEachRow(ids: [String], in table: String, selecting: String, _ body: (Int, (key: Database.Row.ID, statement: OpaquePointer)?) -> Void) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let statement: OpaquePointer = try list(table, by: way(through: table, where: .id), orderedBy: [], limit: nil, selecting: selecting) else {
            for index: Int in ids.indices { body(index, nil) }
            return
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        for (index, id): (Int, String) in ids.enumerated() {
            var found: Bool = false
            for key: Database.Row.ID in Database.Row.ID.reading(id) where !found {
                sqlite3_reset(statement)
                let code: Int32 = try Self.bind(key, to: statement, at: 1)
                guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                let stepped: Int32 = sqlite3_step(statement)
                guard stepped == SQLITE_ROW || stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
                if stepped == SQLITE_ROW {
                    body(index, (key: key, statement: statement))
                    found = true
                }
            }
            if !found { body(index, nil) }
        }
    }

    /// How many values a context shows in `table`, those `predicate` selects or all, as
    /// ``list(_:by:orderedBy:limit:selecting:)`` counts them: SQLite counts, through an index where one serves, and
    /// nothing is decoded. A value that would not decode counts, as SQLite cannot tell.
    ///
    /// Beside drafts or settled rows, the container's rows are counted as if there were none, which an index does alone. Then
    /// each row one of those takes the place of is found by its id, and not counted, and they are counted themselves.
    ///
    ///     let open: Int = try drafts.count(in: "Note", where: query)
    mutating func count(in table: String, where predicate: PredicateSQL?) throws -> Int {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let drafted: String? = changed.contains(table) ? #"main."\#(table)""# : nil
        let settled: String? = self.settled.contains(table) ? #"temp."\#(table).settled""# : nil
        let saved: String = #"container."\#(table)""#
        let sources: [String] = [drafted, settled].compactMap { $0 }
        let statement: OpaquePointer
        if !sources.isEmpty, try self.statement(ifTablesExist: "SELECT 1 FROM \(saved)") != nil {
            let eachTest: String = Self.test(predicate?.testingEach)
            func count(_ rows: String, _ test: String) -> String { "(SELECT count(*) FROM \(rows) AS shown WHERE \(test))" }
            // `CROSS JOIN` keeps the order: from the few ids to their rows.
            let hidden: String = "(" + sources.map { (source: String) -> String in "SELECT id AS hidden FROM \(source)" }.joined(separator: " UNION ") + ") CROSS JOIN \(saved)"
            let way: Way = try self.way(through: table, where: predicate, isCount: true)
            var sql: String = "SELECT (SELECT count(*) FROM \(way.source) WHERE \(way.test)) - \(count(hidden, "shown.id = hidden AND " + eachTest))"
            if let drafted { sql += " + " + count(drafted, eachTest) }
            // A draft takes the place of a settled row too.
            if let settled { sql += " + " + count(settled, (drafted.map { (drafted: String) -> String in "NOT EXISTS (SELECT 1 FROM \(drafted) AS draft WHERE draft.id = shown.id) AND " } ?? "") + eachTest) }
            statement = try self.statement(listing: related(to: predicate) + sql)
            let code: Int32 = try Self.bind(predicate?.arguments ?? [], to: statement)
            guard code == SQLITE_OK else {
                sqlite3_clear_bindings(statement)
                throw DatabaseError(code: code, handle: handle)
            }
        } else {
            guard let listed: OpaquePointer = try list(table, by: way(through: table, where: predicate, isCount: true), orderedBy: [], limit: nil, selecting: "count(*)") else { return 0 }
            statement = listed
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return Int(sqlite3_column_int64(statement, 0))
    }
}

extension Database.Context {
    // MARK: Reading for a server

    /// The rows to upload, in an order that a server with foreign keys can save them in, with the table each belongs to, each with its ``Database/Row/upload``:
    /// what to send, the key to send it under, and the tag the save must name.
    ///
    ///     let pending: [(type: String, row: Database.Row)] = try context.fetchPending(limit: 400)
    ///     for (type, row) in pending {
    ///         guard let upload: Database.Row.Upload = row.upload else { continue }
    ///         // Send `try upload.json`, or a deletion when it is nil, under `upload.key`, naming `upload.expected`.
    ///     }
    ///
    /// An upload whose answer never came, as when the connection dropped or the app quit, is handed out again exactly
    /// as it was, before any new one: the server answers a key it already saved with the tag it saved it as, so a
    /// lost answer never saves a change twice, and a change made since waits for that answer to upload from it. Every
    /// other row with a change of its own gets a new upload of its value now, kept in the container until its answer
    /// is received with ``insert(uploaded:tag:type:)``, ``insert(failure:uploaded:type:)`` or
    /// ``insert(conflicted:type:)``. Until then, a server version that arrives for that row waits beside it, unmerged,
    /// since only the answer says whether that version already holds what was sent.
    ///
    /// `type` is a table name, as ``Database/tableName(for:)`` writes it, to fetch from one type; nil fetches from
    /// every type. `limit` caps the rows read from each table, and the whole result; nil, or a negative limit, reads
    /// them all. Rows in `excluded`, by type and id, are left out and get no upload while they have the tag it gives.
    ///
    /// Values made or edited come first, then relationships, deleted relationships and deleted values, each oldest change
    /// first, so a relationship never comes before a value it needs, nor a value's deletion before those of its relationships.
    ///
    /// This skips failures and pending merges. If another connection downloads unregistered records, register their
    /// types again before collecting uploads to settle that work. Making new uploads writes the container, so this
    /// waits on its writer.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error.
    func fetchPending(type: String? = nil, limit: Int? = nil, excluding excluded: [String: [Database.Row.ID: Data?]] = [:]) throws -> [(type: String, row: Database.Row)] {
        try requireOpen()
        if let type { try validate(type) }
        return try container.transaction { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // One table, or every table the container has created.
            let tables: [String] = try type.map { (type: String) -> [String] in [type] } ?? connection.tables()

            // Unanswered uploads, then rows with a change and none in flight, those made or edited apart from those deleted, so
            // a limit never leaves out one that goes before another: each through its partial index on `modified`.
            // Each group is filled in the order the server needs it: unanswered uploads, then new ones, each as values made or
            // edited, relationships, deleted relationships and deleted values. So only the dates within a group are compared.
            var groups: [[(type: String, row: Database.Row)]] = Array(repeating: [], count: 8)
            for table: String in tables {
                let isRelationship: Bool = table == Database.Relationship.table
                let excluded: [Database.Row.ID: Data?] = excluded[table] ?? [:]
                for condition: String in ["upload IS NOT NULL", "\(Database.Connection.isReady) AND ours <> x'00'", "\(Database.Connection.isReady) AND ours = x'00'"] {
                    guard let statement: OpaquePointer = try connection.statement(ifTablesExist: #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM main."\#(table)" WHERE \#(condition) ORDER BY modified LIMIT ?1"#) else { break }
                    defer { sqlite3_reset(statement) }
                    // A negative limit is no limit.
                    let bound: Int32 = sqlite3_bind_int64(statement, 1, limit.map { (limit: Int) -> Int64 in limit < 0 ? -1 : Int64(limit + excluded.count) } ?? -1)
                    guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
                    var stepped: Int32 = sqlite3_step(statement)
                    while stepped == SQLITE_ROW {
                        let row: Database.Row = Database.Connection.row(try Database.Connection.rowID(statement, 8), from: statement)
                        if excluded.isEmpty || excluded[row.id] != .some(row.tag) {
                            let isDeletion: Bool = (row.upload?.sent ?? row.ours) == Database.Row.tombstone
                            let group: Int = isDeletion ? (isRelationship ? 2 : 3) : (isRelationship ? 1 : 0)
                            groups[row.upload == nil ? group + 4 : group].append((type: table, row: row))
                        }
                        stepped = sqlite3_step(statement)
                    }
                    guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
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
    /// Read from the container's last commit, as ``fetchPending(type:limit:)`` reads; a token waiting in this context
    /// is not saved yet.
    ///
    ///     let token: Data? = try context.fetchToken()
    ///
    /// A server hands back one token per batch rather than one per record: a `CKServerChangeToken`, or a REST
    /// server's "changes since" cursor.
    /// - Throws: A database error.
    func fetchToken() throws -> Data? {
        try requireOpen()
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Data? in
            guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
            guard let statement: OpaquePointer = try drafts.statement(ifTablesExist: #"SELECT token FROM container."_server""#) else { return nil }
            defer { sqlite3_reset(statement) }
            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            return Database.Connection.blob(statement, 0)
        }
    }
}
