#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Database.Relationship {
    /// A relationship as a lookup from one end finds it: its id, its timestamp, the id of the value at the other end,
    /// and whether none made later holds that value's side, where that was asked.
    typealias Found = (id: UUID, timestamp: UUID, other: String, isNewest: Bool)

    /// The fields a lookup from `near`, which is `source` or `target`, tests, then those it reads. The value at the other
    /// end comes before the timestamp, so a lookup of one pair is a search too, however many a property holds.
    private static func fields(near: String, far: String) -> [String] {
        ["\(near).id", "\(near).type", "property", "source.type", "\(far).id", "timestamp"]
    }

    /// The query for every pair that `side` makes among the values a context shows: `near`, the id of the value whose property it is, and `far`,
    /// the id of one it refers to. Whatever reads through a relationship joins it, by the name ``PredicateSQL/shown(_:)``.
    ///
    ///     // Book.author, whose other side is Author.books:
    ///     // SELECT link."source.id", link."target.id" FROM "Database.Relationship shown" AS link
    ///     // WHERE link.property = 'author' AND link."source.type" = 'Book' AND NOT EXISTS (… AS rival …)
    ///
    /// It has the rules ``Connection/targets(of:inverse:)`` follows. Of those of a side that refers to one value, only the newest counts. And one
    /// made before the app had both sides starts at the side it knew, so with an `inverse` both directions are read, and a pair can come twice.
    static func pairs(of side: Side, inverse: Side?) -> String {
        let links: String = PredicateSQL.shown(table)
        func query(from near: String, to far: String, source: Side) -> String {
            // The other end's type tells nothing the property does not.
            func isOfProperty(_ name: String) -> String { #"\#(name).property = '\#(source.property)' AND \#(name)."source.type" = '\#(source.type)'"# }
            let single: [String] = (side.isToOne ? [near] : []) + (inverse?.isToOne == true ? [far] : [])
            let tests: [String] = [isOfProperty("link")] + single.map { (end: String) -> String in
                #"NOT EXISTS (SELECT 1 FROM \#(links) AS rival WHERE rival."\#(end).id" = link."\#(end).id" AND \#(isOfProperty("rival")) AND (rival.timestamp, rival.id) > (link.timestamp, link.id))"#
            }
            return #"SELECT link."\#(near).id", link."\#(far).id" FROM \#(links) AS link WHERE "# + tests.joined(separator: " AND ")
        }
        let answers: String? = inverse.map { (inverse: Side) -> String in query(from: "target", to: "source", source: inverse) }
        return [query(from: "source", to: "target", source: side), answers].compactMap { $0 }.joined(separator: " UNION ALL ")
    }

    /// The SQL of the columns that hold the fields a query reads, which SQLite fills from the JSON as it writes a row, so each
    /// is found there once and not again for every index and query. `ANY` keeps what a server wrote wrong, which is none. The timestamp is
    /// kept as the 16 bytes its text spells, as a row's id is, which order as it does.
    static let columns: String = ["source.type", "source.id", "property", "target.type", "target.id", "timestamp"].map { (field: String) -> String in
        let value: String = "\(Database.Connection.document) ->> '$.\(field)'"
        return ", \(field.sql()) ANY GENERATED ALWAYS AS (\(field == "timestamp" ? "unhex(\(value), '-')" : value)) STORED"
    }.joined()

    /// The SQL that makes an index for each end, made with the table. Each holds all a lookup from that end reads, so none
    /// opens a relationship's row. The property comes right after the end's id, which tells the end's type, so that a query of a
    /// property searches both without naming a type its source does not.
    static let indexes: String = [("source", "target"), ("target", "source")].map { (near: String, far: String) -> String in
        // Each once, as the near end may be the source.
        var columns: [String] = []
        for field: String in ["\(near).id", "property", "source.type", "\(far).id", "timestamp", "\(near).type"].map({ (field: String) -> String in field.sql() }) where !columns.contains(field) { columns.append(field) }
        return #"CREATE INDEX main."\#(table).\#(near)" ON "\#(table)" (\#(columns.joined(separator: ", ")), id);"#
    }.joined()

    /// The queries behind ``Connection/relationships(of:with:inverse:)``, for those a value is the source of and those it
    /// is the target of: a connection's own, the container's beside a context's drafts, those of the container with no
    /// draft over them, and the container's again, each with whether it is the newest at its other end.
    ///
    /// Those a value is the source of bind the source's property and type to `?3` and `?4`, and those it is the target of to `?5`
    /// and `?6`, so that one statement can hold both. Each binds the value's id and type, `?1` and `?2`, the other value's id, `?7`,
    /// and its type, `?8`, where it spells them.
    typealias Queries = (own: String, saved: String, undrafted: String, newest: String)

    static let queries: [Queries] = queries(isPair: false)

    /// As ``queries``, for those between two values.
    static let pairs: [Queries] = queries(isPair: true)

    private static func queries(isPair: Bool) -> [Queries] {
        [("source", "target", 3), ("target", "source", 5)].map { (near: String, far: String, first: Int) -> Queries in
            let fields: [String] = fields(near: near, far: far).map { (field: String) -> String in field.sql(of: "shown") }
            let columns: String = "SELECT shown.id, \(fields[5]), \(fields[4]) AS other"
            let test: String = "WHERE \(fields[0]) = ?1 AND \(fields[1]) = ?2 AND \(fields[2]) = ?\(first) AND \(fields[3]) = ?\(first + 1)" + (isPair ? " AND \(fields[4]) = ?7" : "")
            let container: String = #"FROM container."\#(table)" AS"#
            let undrafted: String = #"\#(columns), 1 \#(container) shown \#(test) AND NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
            // One of the same property made later to the other value, of type ?8. One made from the other side competes only until a
            // save settles it, and is not looked for here.
            let rival: String = #"""
                NOT EXISTS (SELECT 1 \#(container) rival WHERE \#("\(far).id".sql(of: "rival")) = \#(fields[4]) AND \#("\(far).type".sql(of: "rival")) = ?8
                    AND \#("property".sql(of: "rival")) = \#(fields[2]) AND \#("source.type".sql(of: "rival")) = \#(fields[3])
                    AND (\#("timestamp".sql(of: "rival")), rival.id) > (\#(fields[5]), shown.id))
                """#
            return (own: #"\#(columns), 1 FROM main."\#(table)" AS shown \#(test)"#, saved: "\(columns), 1 \(container) shown \(test)", undrafted: undrafted,
                    newest: "\(columns), \(rival) AS isNewest \(container) shown \(test)")
        }
    }

    /// A relationship without its timestamp, as a save reads it to settle it.
    typealias Undated = (id: UUID, source: End, property: String, target: End)

    /// What a query for ``Undated`` ones selects. Reading the five fields costs a fraction of decoding the relationship.
    private static let undated: String = "SELECT id, " + ["source.type", "source.id", "property", "target.type", "target.id"].map { (field: String) -> String in field.sql() }.joined(separator: ", ") + #" FROM main."\#(table)" WHERE "#

    /// The query for the relationship with an id.
    static let identified: String = undated + "id = row_key(?1)"

    /// The query for every relationship that touches a value, from either end.
    static let touching: String = touching(undated)

    /// As ``touching``, for the container's beside a context's drafts: all of them, and those with no draft over them.
    static let savedTouching: String = touching(undated.replacingOccurrences(of: "FROM main.", with: "FROM container."))
    static let undraftedTouching: String = touching(undated.replacingOccurrences(of: "FROM main.", with: "FROM container.") + #"id NOT IN (SELECT id FROM main."\#(table)") AND "#)

    private static func touching(_ query: String) -> String {
        ["source", "target"].map { (end: String) -> String in query + #"\#("\(end).id".sql()) = ?1 AND \#("\(end).type".sql()) = ?2"# }.joined(separator: " UNION ALL ")
    }

    /// The query for every relationship that a property, `?3`, of a value has, or had until it was deleted here, which the server
    /// does not know yet. Those are few, and the index of what waits to upload has them all.
    static let held: String = undated + #""source.id" = ?1 AND "source.type" = ?2 AND property = ?3 UNION ALL SELECT id, "#
        + ["source.type", "source.id", "property", "target.type", "target.id"].map { (field: String) -> String in "theirs ->> '$.\(field)'" }.joined(separator: ", ")
        + #" FROM main."\#(table)" INDEXED BY "\#(table).ready" WHERE ours = x'00' AND failure IS NULL AND base IS NULL AND theirs ->> '$.source.id' = ?1 AND theirs ->> '$.source.type' = ?2 AND theirs ->> '$.property' = ?3"#

    /// The queries for one relationship that refers to a value, and is not its own: a context's draft, and one of the container's with
    /// no draft over it.
    static let referring: [String] = drafted(#""target.id" = ?1 AND "target.type" = ?2 AND NOT ("source.id" = ?1 AND "source.type" = ?2)"#)

    /// As ``referring``, for one relationship that a property, `?3`, of a value has with another.
    static let referred: [String] = drafted(#""source.id" = ?1 AND "source.type" = ?2 AND property = ?3 AND NOT ("target.id" = ?1 AND "target.type" = ?2)"#)

    private static func drafted(_ test: String) -> [String] {
        [#"SELECT 1 FROM main."\#(table)" WHERE \#(test) LIMIT 1"#, #"SELECT 1 FROM container."\#(table)" WHERE id NOT IN (SELECT id FROM main."\#(table)") AND \#(test) LIMIT 1"#]
    }
}

private extension String {
    /// The column that holds the field this names of a relationship, such as `source.id`, in the table or in `alias`.
    func sql(of alias: String? = nil) -> String {
        (alias.map { (alias: String) -> String in "\(alias)." } ?? "") + #""\#(self)""#
    }
}

extension Database.Connection {
    /// The relationships a property holds, newest first, or only those with the value whose id is `other`.
    ///
    ///     let newest: String? = try drafts.relationships(of: place, inverse: (type: "Passport", property: "owner", isToOne: true)).first?.other
    ///
    /// The source is the side without `from:`, but one made before the app had both sides starts at the side it knew. So with an
    /// `inverse`, the property that is the other side, both directions are read. On a context's drafts, they are the ones the
    /// context shows, its own drafts in place of the container's rows.
    ///
    /// When the `inverse` refers to one value, each found is the newest there or not, which costs a search for each. Unless
    /// `isRanked` asks for that, all are said to be.
    mutating func relationships(of place: Database.Relationship.Place, with other: String? = nil, inverse: Database.Relationship.Side?, isRanked: Bool = false) throws -> [Database.Relationship.Found] {
        let isDrafted: Bool = isDrafts && changed.contains(Database.Relationship.table)
        let isRanked: Bool = isRanked && inverse?.isToOne == true
        var found: [Database.Relationship.Found] = []
        var isMissing: Bool = false
        for (index, source): (Int, Database.Relationship.Side?) in [place.side, inverse].enumerated() {
            guard let source else { continue }
            let queries: Database.Relationship.Queries = other == nil ? Database.Relationship.queries[index] : Database.Relationship.pairs[index]
            // A database's own connection has no container, and a table not made yet holds none.
            let sources: [String] = !isDrafts ? [queries.own] : isDrafted ? [queries.own, queries.undrafted] : [isRanked ? queries.newest : queries.saved]
            for sql: String in sources {
                // Both sides read one table, so a missing one is asked for once: SQLite compiles the query anew each time.
                if isMissing && sql != queries.own { continue }
                guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { isMissing = true; continue }
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                for (parameter, text): (Int32, String?) in [(1, place.id), (2, place.side.type), (index == 0 ? 3 : 5, source.property), (index == 0 ? 4 : 6, source.type), (7, other), (8, sql == queries.newest ? inverse?.type : nil)] {
                    guard let text else { continue }
                    try bind(text: text, to: statement, at: parameter)
                }
                while try step(statement) {
                    // One a server wrote with no other end, or with any id or timestamp but a `UUID`, is none.
                    if let other: UnsafePointer<UInt8> = sqlite3_column_text(statement, 2), let id: UUID = Self.uuid(statement, 0), let timestamp: UUID = Self.uuid(statement, 1) {
                        found.append((id: id, timestamp: timestamp, other: String(cString: other), isNewest: sqlite3_column_int(statement, 3) == 1))
                    }
                }
            }
        }
        if isRanked, isDrafted, let inverse {
            // Drafts and the container's rows compete, so each is looked up from its other end.
            for index: Int in found.indices {
                found[index].isNewest = try relationships(of: (id: found[index].other, side: inverse), inverse: place.side).first?.id == found[index].id
            }
        }
        guard found.count > 1 else { return found }
        // The places are sorted rather than what was found, which costs more to move. The id breaks a tie the same way on every
        // device.
        return found.indices.sorted { (left: Int, right: Int) -> Bool in
            found[left].timestamp == found[right].timestamp ? found[left].id > found[right].id : found[left].timestamp > found[right].timestamp
        }.map { (index: Int) -> Database.Relationship.Found in found[index] }
    }

    /// The ids of the values a property refers to: the newest when it refers to one, otherwise each once, in the order they were
    /// added.
    ///
    /// When the `inverse` refers to one value, a relationship counts only if it is also the newest there. Two devices can each
    /// give one passport to another person: the later one has it, seen from every side, and the other person has none. `body` runs with
    /// the id of each value lost so, which comes back once the other lets go of it.
    mutating func targets(of place: Database.Relationship.Place, inverse: Database.Relationship.Side?, forEachLost body: (String) -> Void = { (_: String) -> Void in }) throws -> [String] {
        let found: [Database.Relationship.Found] = try relationships(of: place, inverse: inverse, isRanked: true)
        var targets: [String] = []
        var seen: Set<String> = []
        for relationship: Database.Relationship.Found in place.side.isToOne ? Array(found.prefix(1)) : found.reversed() {
            if !relationship.isNewest { body(relationship.other) } else if seen.insert(relationship.other).inserted { targets.append(relationship.other) }
        }
        return targets
    }

    /// Keeps relationships true to the values, in the transaction of a server's changes, once every value is written.
    ///
    /// - Each relationship of a value in `deleted` is deleted with it, one another device has not heard of yet too, and those
    ///   deletions upload as any does. No delete rule runs, as the device that made the deletion ran them.
    /// - Relationships that ended with a value's deletion elsewhere, which are among those `removed`, come back when that value was
    ///   edited here, so that it has them if the app keeps it.
    ///
    /// Where two devices gave a `@Reference` different values, both relationships stay, and reads show the newest: only the types say
    /// that a property refers to one value, so a context that knows them deletes the older.
    /// - Returns: The relationships that came back, which then compete as any that arrive do.
    mutating func settleRelationships(deleted: [(table: String, id: Database.Row.ID)], removed: [Data]) throws -> [Database.Row.ID] {
        let table: String = Database.Relationship.table
        var returned: [Database.Row.ID] = []
        guard !deleted.isEmpty || !removed.isEmpty, try statement(ifTablesExist: Database.Relationship.touching) != nil else { return returned }
        for value: Data in removed {
            guard let relationship: Database.Relationship = try? JSONBDecoder().decode(Database.Relationship.self, from: value) else { continue }
            // Deleted elsewhere, and edited here: the app has yet to say which it is.
            let values: [Database.Row] = try [relationship.source, relationship.target].compactMap { (end: Database.Relationship.End) throws -> Database.Row? in
                try fetch(id: end.id, in: end.type).flatMap { (row: Database.Row) -> Database.Row? in row.value == nil ? nil : row }
            }
            guard values.count == 2, values.contains(where: { (row: Database.Row) -> Bool in row.theirs == nil && row.needsMerge }) else { continue }
            let id: Database.Row.ID = relationship.id.text
            try merge(Database.Row(id: id, schema: nil, modified: Date(), ours: JSONBEncoder().encode(relationship)), over: fetch(id: id, in: table), into: table, using: Database.Relationship.schema)
            returned.append(id)
        }
        try settleRelationships(deleted: deleted, using: [:])
        return returned
    }

    /// Keeps relationships true to the values, in the transaction of a save or a sync, once every value is written.
    ///
    /// - Each relationship of a value in `deleted` is deleted with it, unless an edit kept the value. A context's drafts did that already for
    ///   those it knew, so what is left came from elsewhere since. No rule runs for those: a book given to the author meanwhile stays.
    /// - Of those `added` here, one whose value is gone is dropped. One that `arrived` may come before its values do.
    /// - Where any of either shares a property that refers to one value, only the newest stays.
    ///
    /// `types` are those the context knows, by table.
    mutating func settleRelationships(deleted: [(table: String, id: Database.Row.ID)] = [], added: [Database.Row.ID] = [], arrived: [Database.Row.ID] = [], using types: [String: Database.Schema]) throws {
        typealias End = Database.Relationship.End
        let table: String = Database.Relationship.table
        guard try statement(ifTablesExist: Database.Relationship.touching) != nil else { return }
        var ended: Set<UUID> = []
        // Whether each end is a value here, asked once, as many relationships often share one, such as an author or a tag.
        var isHere: [End: Bool] = [:]
        for (index, id): (Int, Database.Row.ID) in (added + arrived).enumerated() {
            // One deleted here, or that a server wrote and does not read as a relationship, is none.
            guard let relationship: Database.Relationship.Undated = try relationships(Database.Relationship.identified, [id]).first else { continue }
            let isWhole: Bool = try index >= added.count || [relationship.source, relationship.target].allSatisfy { (end: End) throws -> Bool in
                if let isKnown: Bool = isHere[end] { return isKnown }
                let isValue: Bool = try hasValue(id: end.id, in: end.type) == true
                isHere[end] = isValue
                return isValue
            }
            guard isWhole else {
                ended.insert(relationship.id)
                continue
            }
            for found: [Database.Relationship.Found] in try competing(with: relationship, using: types) { ended.formUnion(found.dropFirst().map(\.id)) }
        }
        for (type, id): (String, Database.Row.ID) in deleted where try hasValue(id: id, in: type) != true {
            let end: End = End(type: type, id: id)
            for relationship: Database.Relationship.Undated in try relationships(touching: end) {
                ended.insert(relationship.id)
                ended.formUnion(try older(than: relationship, leaving: end, using: types))
            }
        }
        for id: UUID in ended {
            guard let stored: Database.Row = try fetch(id: id.text, in: table), let value: Data = stored.value else { continue }
            try merge(Database.Row(id: stored.id, schema: nil, modified: Date(), ours: Database.Row.tombstone, base: value), over: stored, into: table, using: Database.Relationship.schema)
        }
    }

    /// Every relationship at an end of `relationship` that refers to one value, by end, newest first, leaving out the end `gone`.
    private mutating func competing(with relationship: Database.Relationship.Undated, leaving gone: Database.Relationship.End? = nil, using types: [String: Database.Schema]) throws -> [[Database.Relationship.Found]] {
        guard let declared: Database.Relationship.Properties.Value = types[relationship.source.type]?.relationships[relationship.property] else { return [] }
        let source: Database.Relationship.Side = (type: relationship.source.type, property: relationship.property, isToOne: declared.isToOne)
        let target: Database.Relationship.Side? = types.inverse(of: source)
        var competing: [[Database.Relationship.Found]] = []
        if source.isToOne, relationship.source != gone { competing.append(try self.relationships(of: (id: relationship.source.id, side: source), inverse: target)) }
        if let target, target.isToOne, relationship.target != gone { competing.append(try self.relationships(of: (id: relationship.target.id, side: target), inverse: source)) }
        return competing
    }

    /// Those that would show in the place of `relationship` once it ends with the value at `gone`, as two devices can each give one book
    /// an author. They end with it.
    mutating func older(than relationship: Database.Relationship.Undated, leaving gone: Database.Relationship.End, using types: [String: Database.Schema]) throws -> [UUID] {
        try competing(with: relationship, leaving: gone, using: types).flatMap { (found: [Database.Relationship.Found]) -> [UUID] in
            found.drop { (other: Database.Relationship.Found) -> Bool in other.id != relationship.id }.dropFirst().map(\.id)
        }
    }

    /// Whether any relationship a context shows refers to the value at `end`, or one of its own, through a property whose other side refers
    /// back, does to another. Its own one-sided relationships do not count.
    mutating func isReferred(to end: Database.Relationship.End) throws -> Bool {
        let sides: [String] = (types[end.type]?.relationships ?? [:]).compactMap { (property: String, declared: Database.Relationship.Properties.Value) -> String? in
            types.inverse(of: (type: end.type, property: property, isToOne: declared.isToOne)) == nil ? nil : property
        }
        for side: String? in [nil] + sides {
            for sql: String in side == nil ? Database.Relationship.referring : Database.Relationship.referred {
                guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { continue }
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                for (parameter, text): (Int32, String?) in [(1, end.id), (2, end.type), (3, side)] {
                    guard let text else { continue }
                    try bind(text: text, to: statement, at: parameter)
                }
                if try step(statement) { return true }
            }
        }
        return false
    }

    /// Every relationship that `property` of `source` has here, or had until it was deleted, if that has not been uploaded.
    mutating func relationships(of source: Database.Relationship.End, property: String) throws -> [Database.Relationship.Undated] {
        guard try statement(ifTablesExist: Database.Relationship.held) != nil else { return [] }
        return try relationships(Database.Relationship.held, [source.id, source.type, property])
    }

    /// Every relationship of the value at `end`, from either end: on a context's drafts, those the context shows.
    mutating func relationships(touching end: Database.Relationship.End) throws -> [Database.Relationship.Undated] {
        var found: [Database.Relationship.Undated] = []
        let sources: [String] = !isDrafts ? [Database.Relationship.touching] : changed.contains(Database.Relationship.table)
            ? [Database.Relationship.touching, Database.Relationship.undraftedTouching] : [Database.Relationship.savedTouching]
        for sql: String in sources where try statement(ifTablesExist: sql) != nil {
            found += try relationships(sql, [end.id, end.type])
        }
        return found
    }

    /// The relationships of this database that `sql`, one of the queries for ``Database/Relationship/Undated`` ones, selects
    /// with `arguments`, each bound as text, as a relationship holds the ids of its ends.
    private mutating func relationships(_ sql: String, _ arguments: [String]) throws -> [Database.Relationship.Undated] {
        let statement: OpaquePointer = try self.statement(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        for (index, text): (Int, String) in arguments.enumerated() { try bind(text: text, to: statement, at: Int32(index + 1)) }
        var relationships: [Database.Relationship.Undated] = []
        while try step(statement) {
            // One deleted here, or that a server wrote without a field or under any id but a `UUID`, is none.
            if sqlite3_column_type(statement, 0) == SQLITE_BLOB, sqlite3_column_bytes(statement, 0) == 16,
               let sourceType: UnsafePointer<UInt8> = sqlite3_column_text(statement, 1), let sourceID: UnsafePointer<UInt8> = sqlite3_column_text(statement, 2),
               let property: UnsafePointer<UInt8> = sqlite3_column_text(statement, 3),
               let targetType: UnsafePointer<UInt8> = sqlite3_column_text(statement, 4), let targetID: UnsafePointer<UInt8> = sqlite3_column_text(statement, 5) {
                let id: UUID = UUID(uuid: UnsafeRawPointer(sqlite3_column_blob(statement, 0)!).loadUnaligned(as: uuid_t.self))
                let source: Database.Relationship.End = Database.Relationship.End(type: String(cString: sourceType), id: String(cString: sourceID))
                let target: Database.Relationship.End = Database.Relationship.End(type: String(cString: targetType), id: String(cString: targetID))
                relationships.append((id: id, source: source, property: String(cString: property), target: target))
            }
        }
        return relationships
    }
}
