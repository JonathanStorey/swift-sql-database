#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization
import Versioning

// The compiler tries overloads in the order of their files, so the `fetch` of a relationship, in Database.Context.Relationships.swift,
// must sort before these. The other way, `context.fetch(book.author) == nil` in a longer condition takes it five times as long to compile.

extension Database.Context {
    /// The values of `type` the app sees through this context, those `predicate` selects or all, sorted by `sort`,
    /// at most `limit`: each draft's value where it has one, otherwise the container's, as ``fetch(_:id:)`` reads one.
    /// A deletion, or a value that does not decode, is never returned.
    ///
    ///     let firstPage: [Note] = context.fetch(Note.self, where: #Predicate { $0.rank > 2 }, sortedBy: [SortDescriptor(\.title)], limit: 50)
    ///
    /// The database filters and sorts drafts together with the last commit. Unreadable rows
    /// are skipped and do not consume the limit. Values that sort the same come in the order
    /// the database keeps their ids: integers by value, those a `String` spells too, then other text by its UTF-8 bytes, which
    /// is not always `String`'s order for text beyond ASCII, and a `UUID` by its bytes. Without `sort`, they come in no set order.
    /// The container is read in one snapshot, through its file attached read-only, so the query never waits on its writer, as
    /// ``fetch(_:id:)`` does not.
    ///
    /// Lists and counts reuse pending server merges in memory until the container commits. Drafts take priority.
    ///
    /// `predicate` can read through a relationship, as `$0.author?.name == "Ann"` or `$0.tags.contains(fiction)`, where it finds
    /// what ``fetch(_:including:)`` of the relationship shows. A value compared with one there is compared by its id alone. What it tests of the
    /// other type is indexed too, as below. A value's own id, as in `$0.id == id` or `ids.contains($0.id)`, finds its row directly.
    ///
    /// The second fetch of a shape in a launch, the same stored values tested for equality, the same sort, and with
    /// no sort the same ordered value, asks for an index on them: the values tested, then the sort. The next save
    /// builds it. From then on, in this launch and later ones, a fetch of that shape searches the index for the
    /// values the predicate selects, and reads a sorted page in order, stopping at `limit`. A table keeps at most six,
    /// and one no fetch has asked for in a launch gives way to a new shape. When `predicate` is an `||` whose every side can use
    /// an index, each side gets its own. A sorted page of one gets the sort's first, and the sides' only if it goes through many
    /// values before it is full. It then reads whichever is quicker for what the sides find.
    ///
    /// A view that calls it in its `body` updates, before any save, as a value it shows is edited, and as one enters, leaves or moves. The
    /// context keeps what the list shows from its second fetch on, and puts an edited value in its place there, so typing runs no query.
    /// The query runs again where only the database can tell: as a value leaves a full page, moves to where another sorts the same, or
    /// enters without `sort`, and after most edits when `predicate` reads through a relationship. So a list always shows what the query
    /// would find now.
    ///
    /// An enum sorts by its own `<`, in the database when it is a `CaseIterable` raw-value one. Swift sorts by what the database cannot order,
    /// such as a computed property or a `Comparable` struct. It then reads every value `predicate` selects, whatever the `limit`, which a debug
    /// build says once. Such a property must read its own value alone, not this context.
    ///
    /// It traps as ``fetch(_:id:)`` does. It also traps when the database cannot run `predicate` exactly as Swift does, such as one that
    /// reads a computed property, when Swift would sort by what a relationship refers to, such as `\.tags.count`, or when `limit` is
    /// negative. Those are programmer errors, so the first run of the fetch shows them, not a list that is quietly wrong.
    ///
    /// Each value comes with the values `properties` of it refer to, read together, so an author of many books is read once:
    ///
    ///     let books: [Book] = context.fetch(Book.self, sortedBy: [SortDescriptor(\.title)], limit: 50, including: \.author, \.tags)
    ///     let name: String? = books.first?.author?.name
    ///
    /// ``fetch(_:id:including:)`` tells what they read.
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<Fields<T>>? = nil, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil, including properties: PartialKeyPath<T>...
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate, sortedBy: sort, limit: limit, including: properties)
    }

    /// As ``fetch(_:where:sortedBy:limit:including:)`` with the properties one by one, for a list of them kept elsewhere.
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<Fields<T>>? = nil, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil, including properties: [PartialKeyPath<T>]
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Condition<T> in Self.condition(predicate) }, sortedBy: sort, limit: limit, including: properties)
    }

    /// As ``fetch(_:where:sortedBy:limit:including:)``, for a predicate of Foundation's own, such as `#Predicate<Note> { … }`, whose type is not
    /// isolated to an actor.
    @_disfavoredOverload
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil, including properties: PartialKeyPath<T>...
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate, sortedBy: sort, limit: limit, including: properties)
    }

    /// As ``fetch(_:where:sortedBy:limit:including:)`` with the properties one by one, for a predicate of Foundation's own.
    @_disfavoredOverload
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil, including properties: [PartialKeyPath<T>]
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate.map { (predicate: Predicate<T>) -> Condition<T> in Self.condition(predicate) }, sortedBy: sort, limit: limit, including: properties)
    }

    /// As ``fetch(_:where:sortedBy:limit:including:)``, but each value is live, as one of ``fetch(_:live:)`` is, so it needs no `including:`. The context
    /// follows it for as long as `reader` keeps it.
    package func fetch<T: Codable & Identifiable>(
        live type: T.Type, where predicate: Predicate<Fields<T>>?, sortedBy sort: [SortDescriptor<T>], limit: Int?, reader: Reader? = nil
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Condition<T> in Self.condition(predicate) }, sortedBy: sort, limit: limit, including: [], for: .live, reader: reader)
    }

    /// As ``fetch(_:where:sortedBy:limit:including:)``, for a list whose rows each fetch their own. Whoever reads it is told as a value enters,
    /// leaves or moves, and not of an edit that does none of these. The context follows it for as long as `reader` keeps it.
    package func fetch<T: Codable & Identifiable>(
        listing type: T.Type, where predicate: Predicate<Fields<T>>?, sortedBy sort: [SortDescriptor<T>], limit: Int?, reader: Reader? = nil
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Condition<T> in Self.condition(predicate) }, sortedBy: sort, limit: limit, including: [], for: .rows, reader: reader)
    }

    /// What such a fetch asks, equal for two that ask the same, though a `Predicate` cannot be compared.
    package func query<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<Fields<T>>?, sortedBy sort: [SortDescriptor<T>], limit: Int?
    ) -> AnyHashable where T.ID: Encodable {
        read { () throws -> AnyHashable in
            try AnyHashable(query(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Condition<T> in Self.condition(predicate) }, sortedBy: sort, limit: limit, including: [], for: .rows).query)
        }
    }

    /// A predicate on a `T`: as SQL, for a query that is sorted and limited or not, by the types the context knows, and as Swift tests a value.
    private typealias Condition<T> = (sql: (_ isPage: Bool, _ types: [String: Database.Schema]) throws -> PredicateSQL, matches: (T) -> Bool)

    /// `predicate` as a fetch uses it. Where evaluating it throws, it selects nothing, as its SQL does.
    private static func condition<T: Decodable>(_ predicate: Predicate<Fields<T>>) -> Condition<T> {
        (sql: { (isPage: Bool, types: [String: Database.Schema]) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document, isPage: isPage, types: types) },
         matches: { (value: T) -> Bool in (try? predicate.evaluate(Fields(value))) ?? false })
    }

    /// As that, for a predicate of Foundation's own.
    private static func condition<T: Decodable>(_ predicate: Predicate<T>) -> Condition<T> {
        (sql: { (isPage: Bool, types: [String: Database.Schema]) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document, isPage: isPage, types: types) },
         matches: { (value: T) -> Bool in (try? predicate.evaluate(value)) ?? false })
    }

    /// How to test an edited value: in Swift, or by `sql` where only that tells which of two texts comes first.
    private static func matches<T: Codable & Identifiable>(_ predicate: Condition<T>?, as sql: PredicateSQL?) -> (T, inout Database.Connection) throws -> Bool where T.ID: Encodable {
        guard let predicate else { return { (_: T, _: inout Database.Connection) -> Bool in true } }
        guard let sql, sql.ordersText else { return { (value: T, _: inout Database.Connection) -> Bool in predicate.matches(value) } }
        let count: Int = sql.arguments.count
        return { (value: T, drafts: inout Database.Connection) throws -> Bool in
            let statement: OpaquePointer = try drafts.statement("SELECT 1 FROM (SELECT ?\(count + 1) AS id, ?\(count + 2) AS ours, NULL AS theirs) AS shown WHERE \(sql.condition)")
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            try drafts.bind(sql.arguments, to: statement)
            try drafts.bind(Database.Row.ID(key: value.id, of: T.self), to: statement, at: Int32(count + 1))
            try drafts.bind(JSONBEncoder(assetsDirectory: drafts.assetsDirectory).encode(value), to: statement, at: Int32(count + 2))
            return try drafts.step(statement)
        }
    }

    /// `predicate`, on values of `type`, as SQL. The drafts are not held meanwhile, as it encodes the predicate's constants, whose own
    /// `encode(to:)` may use the context.
    private func translate<T: Codable>(_ predicate: Condition<T>?, of type: T.Type, isPage: Bool = false) throws -> PredicateSQL? {
        try predicate?.sql(isPage, drafts.connection.withLock { (drafts: inout Database.Connection) -> [String: Database.Schema] in
            _ = drafts.types[type]
            return drafts.types
        })
    }

    /// What a fetch asks, with its predicate and its sort as SQL. Throws when the database cannot run its predicate as Swift does.
    ///
    /// When it cannot order by one of `sort`, Swift sorts by them all: `isInSwift`, and `order` is that of the ids, which breaks ties.
    private func query<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Condition<T>?, sortedBy sort: [SortDescriptor<T>], limit: Int?, including properties: [PartialKeyPath<T>], for use: Query.Use
    ) throws -> (query: Query, condition: PredicateSQL?, order: [String], isInSwift: Bool) where T.ID: Encodable {
        // SQLite reads a negative limit as none, where `prefix(_:)` traps: neither is what a caller meant.
        if let limit, limit < 0 {
            throw DatabaseError(code: SQLITE_MISUSE, message: "A fetch of \(T.self) asked for a negative limit, \(limit).")
        }
        var condition: PredicateSQL? = try translate(predicate, of: type, isPage: !sort.isEmpty && limit != nil)
        var order: [String] = sort.compactMap { (descriptor: SortDescriptor<T>) -> String? in
            if let term: String = descriptor.sql(on: Database.Connection.document) { return term }
            // A sort through a relationship joins it, as a predicate does, so without one it is of one that selects every value.
            var query: PredicateSQL = condition ?? PredicateSQL(condition: "1")
            let types: [String: Database.Schema] = drafts.connection.withLock { (drafts: inout Database.Connection) -> [String: Database.Schema] in
                _ = drafts.types[type]
                return drafts.types
            }
            guard let term: String = descriptor.sql(joining: &query, types: types) else { return nil }
            condition = query
            return term
        }
        let isInSwift: Bool = order.count < sort.count
        if isInSwift {
            try PredicateSQL.checkOrdering(by: sort)
            // Without what the others join.
            condition = try translate(predicate, of: type)
            order = ["id"]
        }
        let query: Query = Query(Database.tableName(for: type), as: List<T>.self, where: condition, sortedBy: order, inSwiftBy: isInSwift ? sort : [], limit: limit, including: properties, for: use)
        return (query: query, condition: condition, order: order, isInSwift: isInSwift)
    }

    private func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Condition<T>?, sortedBy sort: [SortDescriptor<T>], limit: Int?, including properties: [PartialKeyPath<T>], for use: Query.Use = .copies, reader: Reader? = nil
    ) -> [T] where T.ID: Encodable {
        read { () throws -> [T] in
            let (query, condition, order, isInSwift): (Query, PredicateSQL?, [String], Bool) = try query(type, where: predicate, sortedBy: sort, limit: limit, including: properties, for: use)
            let table: String = Database.tableName(for: type)
            requestIndexes(on: table, for: condition, sortedBy: isInSwift ? [] : order, isPage: !isInSwift && !sort.isEmpty && limit != nil)
            // The views that show the list hold the same values as it keeps, which are only read.
            nonisolated(unsafe) var values: [T] = []
            let isFar: Bool = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Bool in
                let schema: Database.Schema = drafts.types[type]
                let types: [String: Database.Schema] = drafts.types
                let list: List<T> = register(query, drafts: &drafts) { () -> List<T> in
                    // A value alone does not tell what a predicate reads of another, so its own type is one it cannot follow then.
                    let read: [String] = condition?.related.map(\.table) ?? []
                    let included: [String] = properties.isEmpty ? [] : schema.relationships.values.map(\.target)
                    return List(matches: Self.matches(predicate, as: condition), sortedBy: sort, isInSwift: isInSwift, limit: limit, including: properties, for: use, related: Set(read.isEmpty ? included : [table] + read + included),
                                hasObjects: schema.hasObjects || included.contains { (target: String) -> Bool in types[target]?.hasObjects ?? false })
                }
                if let reader { list.show(to: reader) }
                if let shown: [T] = try list.values(at: drafts.dataVersion(of: "container")) {
                    values = shown
                    return false
                }
                // One snapshot of the container for server merges and the query, so both read the same commit.
                return try drafts.snapshot { (drafts: inout Database.Connection) throws -> Bool in
                    let schema: Database.Schema = try update(type, drafts: &drafts)
                    for (related, _): (String, [String]) in condition?.related ?? [] { if let schema: Database.Schema = drafts.types[related] { try update(schema, hidesUnreadable: true, drafts: &drafts) } }
                    let scope: Database.Relationship.Scope? = schema.relationships.isEmpty ? nil : Database.Relationship.Scope.$current.withValue(use == .live ? Database.Relationship.Scope(live: self) : nil) { () -> Database.Relationship.Scope in
                        Database.Relationship.Scope(value: (type: schema.table, id: "", relationships: schema.relationships), isDecoding: true)
                    }
                    let isFar: Bool = try Database.Relationship.Scope.$current.withValue(scope) { () throws -> Bool in
                        try Self.forEachValue(of: type, in: schema.table, where: condition, orderedBy: order, limit: isInSwift && limit != 0 ? nil : limit, drafts: &drafts) { (_: Database.Row.ID, value: T) -> Void in values.append(value) }
                    }
                    if isInSwift { values = try list.sorted(values) }
                    try include(properties, in: values, drafts: &drafts)
                    try list.keep(values, at: drafts.dataVersion(of: "container"))
                    return isFar
                }
            }
            if isFar { for columns: [String] in condition?.alternatives ?? [] { container.index(columns, on: table) } }
            return values
        }
    }

    /// Counts the matching values, as many as a fetch without a limit returns, without decoding them.
    ///
    /// A value from a server that `type` cannot read does not count, as no fetch returns it. A save or a sync checks each once and keeps
    /// the answer with it, and a count decodes only those that wait for that. One that only the type's own `init(from:)` refuses counts.
    ///
    ///     let open: Int = context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
    ///
    /// The second count of a shape in a launch asks for the index it reads through, as a list fetch does: the values it
    /// tests for equality, then the first value it orders. A list fetch's index that begins with those serves it.
    ///
    /// A view that calls it in its `body` updates, before any save, as a value starts or stops matching.
    ///
    /// It traps as ``fetch(_:where:sortedBy:limit:including:)`` does.
    public func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<Fields<T>>? = nil) -> Int where T.ID: Encodable {
        fetchCount(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Condition<T> in Self.condition(predicate) })
    }

    /// As ``fetchCount(_:where:)``, for a predicate of Foundation's own, such as `#Predicate<Note> { … }`, whose type is not isolated to
    /// an actor.
    @_disfavoredOverload
    public func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>?) -> Int where T.ID: Encodable {
        fetchCount(type, where: predicate.map { (predicate: Predicate<T>) -> Condition<T> in Self.condition(predicate) })
    }

    private func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Condition<T>?) -> Int where T.ID: Encodable {
        read { () throws -> Int in
            // As in `fetch(_:where:sortedBy:limit:including:)`.
            let condition: PredicateSQL? = try translate(predicate, of: type)
            let table: String = Database.tableName(for: type)
            requestIndexes(on: table, for: condition)
            if predicate == nil { count }
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
                if let predicate, let condition {
                    _ = register(Query(table, as: Count<T>.self, where: condition), drafts: &drafts) { () -> Count<T> in
                        Count(matches: Self.matches(predicate, as: condition), related: condition.related.isEmpty ? [] : Set([table] + condition.related.map(\.table)))
                    }
                }
                return try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                    for (related, _): (String, [String]) in condition?.related ?? [] { if let schema: Database.Schema = drafts.types[related] { try update(schema, hidesUnreadable: true, drafts: &drafts) } }
                    return try Self.count(in: update(type, hidesUnreadable: true, drafts: &drafts).table, where: condition, drafts: &drafts)
                }
            }
        }
    }

    /// The schema of `type`, with the container's rows waiting to merge settled for a list fetch.
    /// With `hidesUnreadable`, for what only SQLite reads, such as a count or what a predicate tests through a relationship, what
    /// its type cannot read is settled as no value too.
    func update<T: Codable>(_ type: T.Type, hidesUnreadable: Bool = false, drafts: inout Database.Connection) throws -> Database.Schema {
        let schema: Database.Schema = drafts.types[type]
        try update(schema, hidesUnreadable: hidesUnreadable, drafts: &drafts)
        return schema
    }

    /// Settles the container's rows of the type of `schema` that wait to merge, again only when the container committed since: the
    /// drafts are read by the query itself, so they never call for settling.
    private func update(_ schema: Database.Schema, hidesUnreadable: Bool = false, drafts: inout Database.Connection) throws {
        let version: Int64 = try drafts.dataVersion(of: "container")
        guard (hidesUnreadable ? drafts.hiding : drafts.checked)[schema.table] != version else { return }
        try Self.settle(schema, hidesUnreadable: hidesUnreadable, drafts: &drafts)
        drafts.checked[schema.table] = version
        if hidesUnreadable { drafts.hiding[schema.table] = version }
        drafts.built[schema.table] = nil
    }
}

// MARK: - The query

extension Database.Context {
    /// Settles in memory each row of the container's table for `schema` that waits for a merge the server left, and
    /// keeps its value, or NULL for a deletion, in `temp."<table>.settled"`, where a list fetch reads it in place of
    /// the container's row. What was settled before is cleared first, as it may have merged since.
    ///
    /// A server's changes can leave such rows at any time. Usually this is one look through the rows waiting to merge, through their index, that finds none and
    /// writes nothing. A missing table means none.
    ///
    /// With `hidesUnreadable`, a row the type cannot read is kept too, as no value, as SQLite cannot tell it from the others.
    static func settle(_ schema: Database.Schema, hidesUnreadable: Bool = false, drafts: inout Database.Connection) throws {
        let table: String = schema.table
        guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
        // Nothing settled before has no table to clear.
        if let clear: OpaquePointer = try drafts.statement(ifTablesExist: #"DELETE FROM temp."\#(table).settled""#) {
            defer { sqlite3_reset(clear) }
            try drafts.step(clear)
            drafts.settled.remove(table)
        }

        // Through the `waiting` index.
        let sql: String = #"""
            SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM container."\#(table)"
            WHERE \#(Database.Connection.isWaiting)
            """#
        guard let waiting: OpaquePointer = try drafts.statement(ifTablesExist: sql) else { return }
        var rows: [Database.Row] = []
        do {
            defer { sqlite3_reset(waiting) }
            while try drafts.step(waiting) {
                rows.append(Database.Connection.row(try Database.Connection.rowID(waiting, 8), from: waiting))
            }
        }
        var unreadable: [Database.Row.ID] = []
        if hidesUnreadable {
            let stamp: UUID = schema.stamp(isRead: false)
            let isUnreadable: String = "schema = x'\(stamp.uuidString.replacing("-", with: ""))'"
            try drafts.forEachRow(in: table, of: "container", where: "\(isUnreadable) OR \(schema.isUnchecked)") { (row: Database.Row) -> Void in
                if row.schema == stamp || row.stamp(using: schema) == stamp { unreadable.append(row.id) }
            }
        }
        guard !rows.isEmpty || !unreadable.isEmpty else { return }

        // Shaped as a row, `ours` holding the settled value, so a list fetch's test reads it as it reads the others.
        let create: String = #"CREATE TABLE IF NOT EXISTS temp."\#(table).settled" (id ANY PRIMARY KEY NOT NULL, ours BLOB, theirs BLOB) STRICT"#
        try drafts.check(sqlite3_exec(handle, create, nil, nil, nil))
        let insert: OpaquePointer = try drafts.statement(#"INSERT OR IGNORE INTO temp."\#(table).settled" (id, ours) VALUES (?1, ?2)"#)
        for row: Database.Row in rows {
            let settled: Database.Row = row.resolved(using: schema, in: drafts.assetsDirectory)
            defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
            try drafts.bind(settled.id, to: insert, at: 1)
            try drafts.bind(settled.stamp(using: schema) == schema.stamp(isRead: false) ? nil : settled.value, to: insert, at: 2)
            try drafts.step(insert)
        }
        // One that waits to merge is settled already.
        for id: Database.Row.ID in unreadable {
            defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
            try drafts.bind(id, to: insert, at: 1)
            try drafts.step(insert)
        }
        drafts.settled.insert(table)
    }

    /// The kept statement, bound, that reads `selecting`, such as ``document`` or `count(*)`, over the rows a context
    /// shows in `table`, those `predicate` selects or all, sorted by `order` then by id, at most `limit`, in one query
    /// over the context's drafts, the rows ``settle(_:drafts:)`` kept, and the container's rows: each id's draft when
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
    /// cleared, ``Database/Connection/changed``, and the tables settled, ``Database/Connection/settled``. The container's table is read
    /// unless it is not made yet.
    static func list(_ table: String, by way: Way, orderedBy order: [String], limit: Int?, selecting: String, drafts: inout Database.Connection) throws -> OpaquePointer? {
        let drafted: Bool = drafts.changed.contains(table)
        let settled: Bool = drafts.settled.contains(table)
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
            : "SELECT \(selecting) FROM (" + (arms + ["SELECT * FROM (SELECT id, ours, theirs \(saving)\(limit == nil ? "" : sorted + limited))"]).joined(separator: " UNION ALL ") + ") AS shown" + sorted + limited
        let related: String = try related(to: predicate, drafts: &drafts)
        let statement: OpaquePointer
        do { statement = try drafts.statement(listing: related + sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // The container's table is not made yet: the other sources alone.
            guard !arms.isEmpty else { return nil }
            statement = try drafts.statement(listing: related + "SELECT \(selecting) FROM (" + arms.joined(separator: " UNION ALL ") + ") AS shown" + sorted + limited)
        }

        // Each constant once, in its numbered place, then the limit.
        try drafts.bind(arguments + (limit.map { (limit: Int) -> [any Sendable] in [Int64(limit)] } ?? []), to: statement)
        return statement
    }

    /// What a row a context shows meets: it holds a value, not a deletion, that `predicate` selects.
    /// With `isIndexed` false, no index of the container that leaves deletions out is read for it.
    private static func test(_ predicate: PredicateSQL?, isIndexed: Bool = true) -> String {
        let isValue: String = PredicateSQL.isValue(isIndexed ? Database.Connection.document : "+" + Database.Connection.document)
        guard let predicate else { return isValue }
        return predicate.testsValue ? predicate.condition : isValue + " AND " + predicate.condition
    }

    /// Asks for the indexes a fetch of this shape reads through, which the next commit builds the second time a fetch asks: see
    /// ``Database/index(_:on:)``.
    ///
    /// The first holds the values `predicate` tests for equality, then the sort and the id that breaks its ties, so SQLite reads a page
    /// in order and stops at its limit, or without a sort the first value it orders. A page gets those of the sides of an `||` only when
    /// it proves far to walk.
    func requestIndexes(on table: String, for predicate: PredicateSQL?, sortedBy order: [String] = [], isPage: Bool = false) {
        let sorted: [String] = Database.indexColumns(sortedBy: order)
        let first: [String] = (predicate?.equalities ?? []) + (sorted.isEmpty ? Array(predicate?.orderings.prefix(1) ?? []) : sorted)
        for columns: [String] in [first] + (isPage ? [] : predicate?.alternatives ?? []) { container.index(columns, on: table) }
        for (related, columns): (String, [String]) in predicate?.related ?? [] { container.index(columns, on: related) }
    }

    /// The names of the indexes fetches built on `table` of the container.
    private static func builtIndexes(on table: String, drafts: inout Database.Connection) throws -> [String] {
        if let names: [String] = drafts.built[table] { return names }
        var names: [String] = []
        let statement: OpaquePointer = try drafts.statement("SELECT name FROM container.sqlite_schema WHERE tbl_name = ?1 AND type = 'index'")
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try drafts.bind(text: table, to: statement, at: 1)
        while try drafts.step(statement) {
            let name: String = String(cString: sqlite3_column_text(statement, 0))
            if name.hasPrefix(table + "(") { names.append(name) }
        }
        drafts.built[table] = names
        return names
    }

    /// Whether the container has an index that begins with `columns` of `table`.
    private static func isIndexed(_ columns: [String], of table: String, drafts: inout Database.Connection) throws -> Bool {
        let names: [String] = try builtIndexes(on: table, drafts: &drafts)
        guard !names.isEmpty else { return false }
        // A `String`, not a `Substring`, whose characters would be compared one by one.
        let name: String = String(Database.indexName(columns, on: table).dropLast())
        return names.contains { (built: String) -> Bool in built.hasPrefix(name) }
    }

    /// How a fetch reads the container: its predicate, spelled for that, the container's table as `shown`, and the test of its rows.
    ///
    /// A page that walks an index in its order may go through nearly the whole table before it is full, when a predicate selects few. It stops after `steps` of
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
    static func way(through table: String, where predicate: PredicateSQL?, orderedBy order: [String] = [], limit: Int? = nil, isCount: Bool = false, drafts: inout Database.Connection) throws -> Way {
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
        func rows(_ source: String) throws -> Double {
            guard let rows: OpaquePointer = try drafts.statement(ifTablesExist: "SELECT max(rowid) FROM \(source)") else { return 0 }
            defer { sqlite3_reset(rows) }
            return try drafts.step(rows) ? Double(sqlite3_column_int64(rows, 0)) : 0
        }
        /// `selecting` over the first `limit` rows of `list`, a query that reads what `predicate` does.
        func count(_ list: String, _ predicate: PredicateSQL, limit: Int64, selecting: String = "count(*)") throws -> Int64 {
            // Its last parameter is one past the predicate's, as a list's limit is.
            let count: OpaquePointer = try drafts.statement(listing: related(to: predicate, drafts: &drafts) + "SELECT \(selecting) FROM (\(list) LIMIT ?\(predicate.arguments.count + 1))")
            defer { sqlite3_reset(count); sqlite3_clear_bindings(count) }
            try drafts.bind(predicate.arguments + [limit], to: count)
            try drafts.step(count)
            return sqlite3_column_int64(count, 0)
        }
        let saved: String = #"container."\#(table)""#
        // Whether an index serves each side of an `||`.
        var isServed: Bool = false
        if let predicate, !predicate.alternatives.isEmpty {
            isServed = try predicate.alternatives.allSatisfy { (columns: [String]) throws -> Bool in try isIndexed(columns, of: table, drafts: &drafts) }
        }

        // The first few of a sort an index gives, or any few whose relationships are tested, which stop as soon as they are found.
        var isPage: Bool = false
        if limit != nil, let first: String = Database.indexColumns(sortedBy: order).first {
            isPage = try isIndexed((predicate?.equalities ?? []) + [first], of: table, drafts: &drafts) || isIndexed([first], of: table, drafts: &drafts)
        }
        if let limit, isPage || order.isEmpty && predicate?.choices.isEmpty == false {
            let all: Double = try rows(saved)
            let most: Int64 = Int64((Double(limit) * all).squareRoot())
            if let query: PredicateSQL = predicate {
                if isPage, isServed, try count("SELECT 1 FROM \(shown) WHERE \(query.condition)", query, limit: most + 1) <= most { return indexed(query) }
                let walking: PredicateSQL = isPage ? query.walking ?? query : query
                // A test that must fail, as `isEmpty` is, usually does for few, and is made of each, as is one whose list is read
                // from every relationship, which counting it would read too.
                let isListed: Bool = try walking.choices.contains { (choice: (listed: String, list: String, tested: String, isWhole: Bool)) throws -> Bool in
                    try !choice.isWhole && !walking.condition.contains("(NOT " + choice.listed) && count(choice.list, walking, limit: most + 1) <= most
                }
                if isPage, isListed { return indexed(walking) }
                if !isListed { predicate = walking.testingEach }
            }
            if isPage {
                // Every value is one of the page, so there are none to go past.
                if predicate == nil { return indexed(nil) }
                // Drafts and settled rows are read whole before the first, which says nothing of how far the walk went.
                // Testing a relationship of each takes more.
                var steps: Double = all * (predicate?.choices.isEmpty ?? true ? 1 : 40)
                // Those of the page itself are no sign of a long way: each takes about 15, and 45 where it may have a draft.
                steps += min(Double(limit), all) * (drafts.changed.contains(table) || drafts.settled.contains(table) ? 60 : 20)
                if drafts.changed.contains(table) { steps += try rows(#"main."\#(table)""#) * 40 }
                if drafts.settled.contains(table) { steps += try rows(#"temp."\#(table).settled""#) * 40 }
                return indexed(predicate, steps: Int32(clamping: Int64(steps) + 1_000), most: selected?.walking == nil || drafts.changed.contains(table) || drafts.settled.contains(table) ? nil : most)
            }
        }
        // Everything, or all from one value on, in an index's order: sorting them instead is quicker only in a large table.
        if limit == nil, let first: String = Database.indexColumns(sortedBy: order).first, predicate?.orderings.contains(first) ?? true, try isIndexed([first], of: table, drafts: &drafts) { return indexed(predicate) }
        guard let predicate else { return Self.whole(table, where: nil) }

        // A search. An equality finds few, or finds them in the table's order.
        for column: String in predicate.equalities where try isIndexed([column], of: table, drafts: &drafts) { return indexed(predicate) }
        let range: String? = try predicate.orderings.first { (column: String) throws -> Bool in try isIndexed([column], of: table, drafts: &drafts) }
        if isServed || range != nil {
            if isCount || limit != nil && order.isEmpty { return indexed(predicate) }
            let found: String = isServed ? predicate.condition : Self.test(nil) + " AND " + (range.flatMap { (range: String) -> String? in predicate.ranges[range] } ?? predicate.condition)
            let few: Int64 = Int64(try rows(saved) / 5)
            if try count("SELECT 1 FROM \(shown) WHERE \(found)", predicate, limit: few + 1) <= few { return indexed(predicate) }
            // Values that follow the order they were added in, as dates do, are opened in the table's order: the first 200 lie in few
            // groups of 16 rows, about a page each, where scattered ones have a group each.
            return try !isServed && count("SELECT rowid AS row FROM \(shown) WHERE \(found)", predicate, limit: 200, selecting: "count(DISTINCT row / 16)") < 50 ? indexed(predicate) : Self.whole(table, where: predicate)
        }
        // No index holds what an `||` tests of each side, or a test that reads no stored value or more than those.
        guard !predicate.testsValue, !predicate.values.isEmpty else { return Self.whole(table, where: predicate) }
        for name: String in try builtIndexes(on: table, drafts: &drafts) where predicate.values.values.allSatisfy({ (value: String) -> Bool in name.contains(value) }) {
            // Its columns, as it spells them: SQLite reads text from an index only where the test names the collation too.
            var test: String = predicate.condition
            var rest: String = test
            for value: String in predicate.values.values {
                let collated: String = value + " COLLATE SWIFT"
                rest = rest.replacingOccurrences(of: value, with: "")
                if name.contains(collated) {
                    test = test.replacingOccurrences(of: collated, with: value).replacingOccurrences(of: value, with: collated)
                } else if name.contains(value + " COLLATE") {
                    rest = Database.Connection.document
                }
            }
            if !rest.contains(Database.Connection.document) {
                return (predicate, shown + " INDEXED BY \"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"", PredicateSQL.isValue(Database.Connection.document) + " AND " + test, nil, nil)
            }
        }
        return Self.whole(table, where: predicate)
    }

    /// The way that reads all of `table` in its own order, testing each value.
    private static func whole(_ table: String, where predicate: PredicateSQL?) -> Way {
        (predicate, #"container."\#(table)" AS shown"#, test(predicate?.walking ?? predicate, isIndexed: false), nil, nil)
    }

    /// The `WITH` that gives `predicate` what it reads through relationships, each table and each relationship by its ``PredicateSQL/shown(_:)``
    /// name as the context shows it, or nothing for a predicate that reads none.
    ///
    /// A table is written into the query where it is used, so an index serves it as it would the table itself. What a test found is
    /// kept, as the condition can read it more than once.
    private static func related(to predicate: PredicateSQL?, drafts: inout Database.Connection) throws -> String {
        guard let predicate, !predicate.links.isEmpty else { return "" }
        let document: String = Database.Connection.document
        var tables: [String] = [Database.Relationship.table]
        for (related, _): (String, [String]) in predicate.related {
            if !tables.contains(related) { tables.append(related) }
        }
        let shown: [String] = try tables.map { (table: String) throws -> String in
            let isRelationship: Bool = table == Database.Relationship.table
            let isServed: Bool = try !isRelationship && predicate.related.contains { (related: String, columns: [String]) throws -> Bool in
                try related == table && !columns.isEmpty && isIndexed([columns[0]], of: table, drafts: &drafts)
            }
            // Only one with both ends, under a `UUID`, is a relationship.
            let columns: String = isRelationship ? #"id, "source.type", "source.id", property, "target.type", "target.id", timestamp"# : "id, ours, theirs"
            let test: String = isRelationship ? #"typeof("source.id") = 'text' AND typeof("target.id") = 'text' AND typeof(id) = 'blob' AND length(id) = 16"# : PredicateSQL.isValue(isServed ? document : "+" + document)
            var hiding: [String] = []
            var arms: [String] = []
            for source: String in [drafts.changed.contains(table) ? #"main."\#(table)""# : nil, drafts.settled.contains(table) && !isRelationship ? #"temp."\#(table).settled""# : nil, #"container."\#(table)""#].compactMap({ $0 }) {
                // A table not made yet holds nothing.
                guard try drafts.statement(ifTablesExist: "SELECT 1 FROM \(source)") != nil else { continue }
                arms.append("SELECT \(columns) FROM \(source) AS held WHERE " + (hiding.map { (source: String) -> String in "NOT EXISTS (SELECT 1 FROM \(source) AS other WHERE other.id = held.id)" } + [test]).joined(separator: " AND "))
                hiding.append(source)
            }
            if arms.isEmpty { arms = ["SELECT " + columns.split(separator: ", ").map { (_: Substring) -> String in "NULL" }.joined(separator: ", ") + " WHERE 0"] }
            return "\(PredicateSQL.shown(table))(\(columns)) AS NOT MATERIALIZED (\(arms.joined(separator: " UNION ALL ")))"
        }
        // Sorted, so that the same query is spelled the same, and its statement kept.
        let links: [String] = predicate.links.sorted { $0.key < $1.key }.map { (name: String, link: (side: Database.Relationship.Side, inverse: Database.Relationship.Side?)) -> String in
            "\(name)(near, far) AS NOT MATERIALIZED (\(Database.Relationship.pairs(of: link.side, inverse: link.inverse)))"
        }
        let found: [String] = predicate.found.enumerated().map { (index: Int, sql: String) -> String in "found\(index) AS MATERIALIZED (\(sql))" }
        return "WITH " + (shown + links + found).joined(separator: ", ") + " "
    }

    /// Runs `body` on each value of `type` a context shows in `table`, with its id, those `predicate` selects or all, sorted
    /// by `order` then by id, at most `limit`, as ``list(_:by:orderedBy:limit:selecting:drafts:)`` reads them. A value that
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
    @discardableResult static func forEachValue<T: Decodable & Identifiable>(
        of type: T.Type, in table: String, where predicate: PredicateSQL?, orderedBy order: [String] = [], limit: Int? = nil, drafts: inout Database.Connection, _ body: (Database.Row.ID, T) -> Void
    ) throws -> Bool where T.ID: Encodable {
        guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
        if limit == 0 { return false }
        // A sorted page lets SQLite keep only the first `limit` rows as it sorts. Unsorted, one pass reads rows until
        // enough decode, so it needs no limit.
        var bound: Int? = order.isEmpty ? nil : limit
        var skipped: Int = 0
        var count: Int = 0
        let decoder: JSONBDecoder = JSONBDecoder(assetsDirectory: drafts.assetsDirectory)
        // Told each row it reads, when the type has relationships.
        let scope: Database.Relationship.Scope? = Database.Relationship.Scope.current
        var way: Way = try way(through: table, where: predicate, orderedBy: order, limit: limit, drafts: &drafts)
        var isFar: Bool = false
        reading: while let statement: OpaquePointer = try list(table, by: way, orderedBy: order, limit: bound, selecting: Database.Connection.document + ", id", drafts: &drafts) {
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
                    let id: Database.Row.ID = try Database.Connection.rowID(statement, 1)
                    scope?.value?.id = id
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
    /// order and with the id's place, or on nil for one it does not show. `body` checks that a value has that id.
    ///
    ///     try drafts.forEachValue(of: Tag.self, ids: ["fiction", "classic"], in: "Tag") { (_: Int, tag: Tag?) in … }
    ///
    /// One statement, bound and stepped once for each: faster than one query for all of them, which would keep their order and
    /// find each again by its id.
    static func forEachValue<T: Decodable>(of type: T.Type, ids: [String], in table: String, drafts: inout Database.Connection, _ body: (Int, T?) -> Void) throws {
        let decoder: JSONBDecoder = JSONBDecoder(assetsDirectory: drafts.assetsDirectory)
        let scope: Database.Relationship.Scope? = Database.Relationship.Scope.current
        try forEachRow(ids: ids, in: table, selecting: Database.Connection.document, drafts: &drafts) { (index: Int, row: OpaquePointer?) -> Void in
            scope?.value?.id = ids[index]
            // As in `forEachValue(of:in:where:orderedBy:limit:_:)`.
            guard let row, let bytes: UnsafeRawPointer = UnsafeRawPointer(bitPattern: Int(bitPattern: sqlite3_column_blob(row, 0))) else { return body(index, nil) }
            body(index, try? decoder.decode(type, from: UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, 0)))))
        }
    }

    /// Runs `body` on the row of each of `ids`, as a relationship holds them, that a context shows in `table`, or on nil for none: the
    /// statement ``list(_:by:orderedBy:limit:selecting:drafts:)`` makes, on that row.
    private static func forEachRow(ids: [String], in table: String, selecting: String, drafts: inout Database.Connection, _ body: (Int, OpaquePointer?) -> Void) throws {
        guard let statement: OpaquePointer = try list(table, by: way(through: table, where: .id, drafts: &drafts), orderedBy: [], limit: nil, selecting: selecting, drafts: &drafts) else {
            for index: Int in ids.indices { body(index, nil) }
            return
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        for (index, id): (Int, String) in ids.enumerated() {
            sqlite3_reset(statement)
            try drafts.bind(id, to: statement, at: 1)
            body(index, try drafts.step(statement) ? statement : nil)
        }
    }

    /// How many values a context shows in `table`, those `predicate` selects or all, as
    /// ``list(_:by:orderedBy:limit:selecting:drafts:)`` counts them: SQLite counts, through an index where one serves, and
    /// nothing is decoded. One that would not decode is settled as no value: see ``settle(_:hidesUnreadable:drafts:)``.
    ///
    /// Beside drafts or settled rows, the container's rows are counted as if there were none, which an index does alone. Then
    /// each row one of those takes the place of is found by its id, and not counted, and they are counted themselves.
    ///
    ///     let open: Int = try drafts.count(in: "Note", where: query)
    static func count(in table: String, where predicate: PredicateSQL?, drafts: inout Database.Connection) throws -> Int {
        let drafted: String? = drafts.changed.contains(table) ? #"main."\#(table)""# : nil
        let settled: String? = drafts.settled.contains(table) ? #"temp."\#(table).settled""# : nil
        let saved: String = #"container."\#(table)""#
        let sources: [String] = [drafted, settled].compactMap { $0 }
        let statement: OpaquePointer
        if !sources.isEmpty, try drafts.statement(ifTablesExist: "SELECT 1 FROM \(saved)") != nil {
            let eachTest: String = Self.test(predicate?.testingEach)
            func count(_ rows: String, _ test: String) -> String { "(SELECT count(*) FROM \(rows) AS shown WHERE \(test))" }
            // `CROSS JOIN` keeps the order: from the few ids to their rows.
            let hidden: String = "(" + sources.map { (source: String) -> String in "SELECT id AS hidden FROM \(source)" }.joined(separator: " UNION ") + ") CROSS JOIN \(saved)"
            let way: Way = try way(through: table, where: predicate, isCount: true, drafts: &drafts)
            var sql: String = "SELECT (SELECT count(*) FROM \(way.source) WHERE \(way.test)) - \(count(hidden, "shown.id = hidden AND " + eachTest))"
            if let drafted { sql += " + " + count(drafted, eachTest) }
            // A draft takes the place of a settled row too.
            if let settled { sql += " + " + count(settled, (drafted.map { (drafted: String) -> String in "NOT EXISTS (SELECT 1 FROM \(drafted) AS draft WHERE draft.id = shown.id) AND " } ?? "") + eachTest) }
            statement = try drafts.statement(listing: related(to: predicate, drafts: &drafts) + sql)
            try drafts.bind(predicate?.arguments ?? [], to: statement)
        } else {
            guard let listed: OpaquePointer = try list(table, by: way(through: table, where: predicate, isCount: true, drafts: &drafts), orderedBy: [], limit: nil, selecting: "count(*)", drafts: &drafts) else { return 0 }
            statement = listed
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try drafts.step(statement)
        return Int(sqlite3_column_int64(statement, 0))
    }
}
