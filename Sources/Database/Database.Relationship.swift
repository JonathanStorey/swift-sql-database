#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization
public import Versioning

extension Database {
    /// What a type says of its relationships: by property, the table of the type each refers to, whether it refers to one
    /// value or to many, the property there it names with `from:`, if any, and what deleting a value does to those it refers to.
    /// The type each refers to is known by its table alone, whose schema ``Database/schema(for:assetsDirectory:in:)`` infers with
    /// that of the type that refers to it.
    typealias RelationshipProperties = [String: (target: String, isToOne: Bool, inverse: String?, deleteRule: DeleteRule)]

    /// A relationship as its declaration states it: the type it refers to and its table, whether it refers to one value or to
    /// many, what finds its `from:`, if any, and its `deleteRule:`. Heard only while a type is inferred, where its type may be used.
    typealias Declaration = (target: String, type: any Codable.Type, isToOne: Bool, inverse: (() throws -> Inverse)?, deleteRule: DeleteRule)

    /// The property a `from:` names: its name, the table it refers to, and whether it has a `from:` of its own.
    typealias Inverse = (property: String, target: String, isAnswer: Bool)

    /// A placeholder of `type`, and what each relationship property of it declares.
    static func declarations<T: Decodable>(of type: T.Type) throws -> (value: T, properties: [String: Declaration]) {
        let scope: Database.Relationship.Scope = Database.Relationship.Scope(value: (type: tableName(for: type), id: "", types: [:]), isDecoding: true, isLearning: true)
        // Swift runs every default, in the order declared, before it decodes, in the order of the coding keys.
        let value: T = try Database.Relationship.Scope.$current.withValue(scope) { () throws -> T in try JSONSchema.placeholder(for: type).value }
        var declared: [Declaration] = scope.declared ?? []
        let held: [any Database.Relationship.Wrapper] = Mirror(reflecting: value).children.compactMap { (child: Mirror.Child) -> (any Database.Relationship.Wrapper)? in child.value as? any Database.Relationship.Wrapper }
        var properties: [String: Declaration] = [:]
        if !declared.contains(where: { $0.inverse != nil || $0.deleteRule != .nullify }) {
            // None has an argument, so each is what its wrapper says, wherever a nested one was heard.
            declared = held.map { (relationship: any Database.Relationship.Wrapper) -> Declaration in relationship.declaration }
        }
        // Any heard after these are of structs nested in the value, whose relationships no context knows.
        for (index, relationship): (Int, any Database.Relationship.Wrapper) in held.enumerated() {
            guard let property: String = relationship.property, index < declared.count, declared[index].target == relationship.declaration.target, declared[index].isToOne == relationship.declaration.isToOne else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) must declare its relationships before any property whose default value has one.")
            }
            properties[property] = declared[index]
        }
        return (value: value, properties: properties)
    }

    /// The relationships of `type`, each `from:` found and checked.
    /// - Throws: A ``DatabaseError`` when a `from:` does not name the one plain property that refers back to it, or when a
    ///   `.cascade` could delete a value that belongs to others too.
    static func relationships<T: Decodable>(of type: T.Type) throws -> RelationshipProperties {
        try relationshipsAndTargets(of: type).relationships
    }

    /// The relationships of `type`, as ``relationships(of:)`` finds them, and the type each refers to, so that their schemas
    /// are inferred with its own.
    static func relationshipsAndTargets<T: Decodable>(of type: T.Type) throws -> (relationships: RelationshipProperties, targets: [any Codable.Type]) {
        let table: String = tableName(for: type)
        var relationships: RelationshipProperties = [:]
        var targets: [any Codable.Type] = []
        for (property, declaration): (String, Declaration) in try declarations(of: type).properties {
            targets.append(declaration.type)
            guard let inverse: Inverse = try declaration.inverse?() else {
                if declaration.deleteRule == .cascade {
                    let isOwner: Bool = try declarations(of: declaration.type).properties.values.contains { (answer: Declaration) throws -> Bool in
                        guard answer.isToOne, answer.target == table, let inverse: Inverse = try answer.inverse?() else { return false }
                        return inverse.property == property
                    }
                    guard isOwner else {
                        throw DatabaseError(code: SQLITE_MISUSE, message: "\(table).\(property) cascades, so each \(declaration.target) must belong to one \(table): give it a @Reference(from: \\\(table).\(property)). Use .deleteOrphans for values others may refer to.")
                    }
                }
                relationships[property] = (target: declaration.target, isToOne: declaration.isToOne, inverse: nil, deleteRule: declaration.deleteRule)
                continue
            }
            let name: String = "\(table).\(property) is from: \(declaration.target).\(inverse.property)"
            guard inverse.target == table else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), which refers to \(inverse.target) and not to \(table).")
            }
            guard !inverse.isAnswer else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), which has a from: itself. Only one side names the other.")
            }
            guard !relationships.values.contains(where: { $0.target == declaration.target && $0.inverse == inverse.property }) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), as another property of \(table) is. Only one can be its other side.")
            }
            relationships[property] = (target: declaration.target, isToOne: declaration.isToOne, inverse: inverse.property, deleteRule: .nullify)
        }
        return (relationships: relationships, targets: targets)
    }

    /// The other side of a relationship: the property, the table of the type it is in, and whether it refers to one value.
    typealias Side = (type: String, property: String, isToOne: Bool)

    /// Where a lookup starts: a value's id as text, and the property of it that names the relationship.
    typealias Place = (id: String, side: Side)

    /// One relationship between two values, made through a `@Reference` or `@References` property: a row of its own, saved
    /// and synced as any value is.
    ///
    ///     {"id": "6C0C…", "source": {"type": "Book", "id": "E621…"}, "property": "author",
    ///      "target": {"type": "Author", "id": "7"}, "added": 788745600.5}
    ///
    /// The source is the value whose property has no `from:`, and the target the value it refers to. The id is the checksum of
    /// the source, its property and the target, so the same relationship is the same row on every device, and two devices that
    /// both make it collide on purpose, instead of leaving two. The date it was `added` is all that can differ, and the later
    /// one wins: see ``merging(with:from:)``. Whether a property refers to one value or to many is not stored: the types say it.
    ///
    /// When two devices point one `@Reference` at different values, those are two relationships. Both arrive everywhere, and
    /// every device keeps the one added last.
    ///
    /// An app never uses one: `context.fetch(book.author)` reads what it refers to. It is public for a server, which reads it
    /// from an ``Upload/relationship`` and makes it again for one it downloads.
    public struct Relationship: Codable, Identifiable, Sendable {
        /// A value at one end.
        public struct End: Codable, Hashable, Sendable {
            /// The name of the value's type: see ``Upload/type``.
            public let type: String
            /// The value's id as text: see ``Upload/id``.
            public let id: String

            /// The value of `type` with `id`, both as its ``Upload`` has them.
            public init(type: String, id: String) {
                self.type = type
                self.id = id
            }
        }

        /// The checksum of everything but `added`.
        public let id: UUID
        /// The value whose property refers to `target`.
        public let source: End
        /// The name of the source's property, in its JSON.
        public let property: String
        /// The value the property refers to.
        public let target: End
        /// When it was made, which orders a `@References` and decides between values two devices gave one `@Reference`.
        public let added: Date

        /// The relationship that the property `property` of `source` has with `target`. Its id follows from them, so a server
        /// that keeps only these makes the same relationship again.
        public init(source: End, property: String, target: End, added: Date = Date()) {
            // Each length is digested with its text, so no two relationships spell the same.
            var digester: Digester = Digester()
            for text: String in [source.type, source.id, property, target.type, target.id] { digester.combine(text) }
            id = digester.finalize().uuid
            self.source = source
            self.property = property
            self.target = target
            self.added = added
        }

        /// The table relationships are kept in, and the name they sync under.
        static let table: String = Database.tableName(for: Relationship.self)

        /// A relationship as a lookup from one end finds it: its id, when it was added, the id of the value at the other end,
        /// and whether none added later holds that value's side, where that was asked.
        typealias Found = (id: UUID, added: Double, other: String, isNewest: Bool)

        /// The fields a lookup from `near`, which is `source` or `target`, tests, then those it reads. The value at the other
        /// end comes before the date, so a lookup of one pair is a search too, however many a property holds.
        private static func fields(near: String, far: String) -> [String] {
            ["\(near).id", "\(near).type", "property", "source.type", "\(far).id", "added"]
        }

        /// The SQL of the columns that hold the fields a query reads, which SQLite fills from the JSON as it writes a row, so each
        /// is found there once and not again for every index and query. `ANY` keeps what a server wrote wrong, which is none.
        static let columns: String = ["source.type", "source.id", "property", "target.type", "target.id", "added"].map { (field: String) -> String in
            ", \(field.sql()) ANY GENERATED ALWAYS AS (\(Connection.document) ->> '$.\(field)') STORED"
        }.joined()

        /// The SQL that makes an index for each end, made with the table. Each holds all a lookup from that end reads, so none
        /// opens a relationship's row.
        static let indexes: String = [("source", "target"), ("target", "source")].map { (near: String, far: String) -> String in
            // Each once, as the near end may be the source.
            var columns: [String] = []
            for field: String in fields(near: near, far: far).map({ (field: String) -> String in field.sql() }) where !columns.contains(field) { columns.append(field) }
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
                // One of the same property added later to the other value, of type ?8. One made from the other side competes only until a
                // save settles it, and is not looked for here.
                let rival: String = #"""
                    NOT EXISTS (SELECT 1 \#(container) rival WHERE \#("\(far).id".sql(of: "rival")) = \#(fields[4]) AND \#("\(far).type".sql(of: "rival")) = ?8
                        AND \#("property".sql(of: "rival")) = \#(fields[2]) AND \#("source.type".sql(of: "rival")) = \#(fields[3])
                        AND (\#("added".sql(of: "rival")), rival.id) > (\#(fields[5]), shown.id))
                    """#
                return (own: #"\#(columns), 1 FROM main."\#(table)" AS shown \#(test)"#, saved: "\(columns), 1 \(container) shown \(test)", undrafted: undrafted,
                        newest: "\(columns), \(rival) AS isNewest \(container) shown \(test)")
            }
        }

        /// A relationship without its date, as a save reads it to settle it.
        typealias Undated = (id: UUID, source: End, property: String, target: End)

        /// What a query for ``Undated`` ones selects. Reading the five fields costs a fraction of decoding the relationship.
        private static let undated: String = "SELECT id, " + ["source.type", "source.id", "property", "target.type", "target.id"].map { (field: String) -> String in field.sql() }.joined(separator: ", ") + #" FROM main."\#(table)" WHERE "#

        /// The query for the relationship with an id.
        static let identified: String = undated + "id = ?1"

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

        /// The query for one relationship that refers to a value, and is not its own.
        static let referring: String = #"SELECT 1 FROM main."\#(table)" WHERE "target.id" = ?1 AND "target.type" = ?2 AND NOT ("source.id" = ?1 AND "source.type" = ?2) LIMIT 1"#

        /// The query for one relationship that a property, `?3`, of a value has with another.
        static let referred: String = #"SELECT 1 FROM main."\#(table)" WHERE "source.id" = ?1 AND "source.type" = ?2 AND property = ?3 AND NOT ("target.id" = ?1 AND "target.type" = ?2) LIMIT 1"#

        /// The query for those of a value, from either end, deleted here since `?3` and not yet on the server. It reads the whole
        /// table, as the columns of a deleted row hold nothing, which only a deletion in doubt needs.
        static let deleted: String = "SELECT id, " + ["source.type", "source.id", "property", "target.type", "target.id"].map { (field: String) -> String in "theirs ->> '$.\(field)'" }.joined(separator: ", ")
            + #" FROM main."\#(table)" WHERE ours = x'00' AND theirs IS NOT NULL AND modified >= ?3 AND (\#(["source", "target"].map { (end: String) -> String in "(theirs ->> '$.\(end).id' = ?1 AND theirs ->> '$.\(end).type' = ?2)" }.joined(separator: " OR ")))"#
    }
}

/// Two versions of one relationship differ only in when it was made, so the later one wins, as the last device to add it
/// meant it to be last. A version only one side changed is that side's.
extension Database.Relationship: Mergeable {
    public func merging(with theirs: Self, from base: Self) -> Self {
        if theirs.added == base.added { return self }
        if added == base.added { return theirs }
        return merging(with: theirs)
    }

    public func merging(with theirs: Self) -> Self {
        theirs.added > added ? theirs : self
    }
}

private extension String {
    /// The column that holds the field this names of a relationship, such as `source.id`, in the table or in `alias`.
    func sql(of alias: String? = nil) -> String {
        (alias.map { (alias: String) -> String in "\(alias)." } ?? "") + #""\#(self)""#
    }
}

extension Database.Row.ID {
    /// The id as a relationship holds it: a `String` or `UUID` as it is, and any other id as its JSON, which no server can reorder
    /// inside a text. A type's ids are all of one kind, so an `Int` 7 and a `String` "7" never meet.
    var text: String {
        if case .string(let text) = self { text } else { description }
    }

    /// The ids `text` may be of: what it is the JSON of, when it is a number, an object or an array, and the text itself, which
    /// may look like one.
    static func reading(_ text: String) -> [Database.Row.ID] {
        guard Double(text) != nil || text.hasPrefix("{") || text.hasPrefix("["), let parsed: Database.Row.ID = try? Database.Row.ID(parsing: text) else { return [.string(text)] }
        return [parsed, .string(text)]
    }
}

extension Database.Relationship {
    /// Which value a relationship belongs to, shared by every copy of that value: empty until a context inserts or fetches it.
    final class Owner: Sendable {
        /// A value as its relationships know it: its table, its id as text, and the types the context that read it knew, as another
        /// context may be asked for what it refers to.
        typealias Value = (type: String, id: String, types: [String: Database.Schema])

        private typealias State = (value: Value?, property: String?, isAmbiguous: Bool)

        private let state: Mutex<State>

        init() {
            state = Mutex((value: nil, property: nil, isAmbiguous: false))
        }

        /// The owner of every relationship of a value read from the database.
        init(_ value: Value) {
            state = Mutex((value: value, property: nil, isAmbiguous: false))
        }

        /// Takes `value` as the one this belongs to, as its property `property` when this is the owner of one alone.
        /// A copy inserted under another id makes it ambiguous, as the original shares it.
        func adopt(_ value: Value, property: String?) {
            state.withLock { (state: inout State) -> Void in
                if let known: Value = state.value {
                    if known.type != value.type || known.id != value.id { state.isAmbiguous = true }
                    return
                }
                state.value = value
                state.property = property
            }
        }

        /// Where the property `property` of the value is, or the one property this is the owner of, and the types the value
        /// brings, or nil when no context has inserted or fetched the value. Traps when a copy of it was inserted under
        /// another id, as the two share this and nothing tells which is meant.
        func place(at property: String?) -> (place: Database.Place, types: [String: Database.Schema])? {
            let state: State = state.withLock { (state: inout State) -> State in state }
            guard let value: Value = state.value, let name: String = property ?? state.property else { return nil }
            precondition(!state.isAmbiguous, "The relationship belongs to a \(value.type) that was copied under another id. Fetch the value again.")
            return (place: (id: value.id, side: (type: value.type, property: name, isToOne: value.types[value.type]?.relationships[name]?.isToOne ?? false)), types: value.types)
        }
    }

    /// What a context and the relationships of a value tell each other while the context encodes, decodes or names it.
    ///
    /// A wrapper cannot see the value it is in, nor a `Codable` container the context, so the context leaves this where both
    /// find it for the length of one synchronous call, as `withObservationTracking` learns what its closure reads.
    final class Scope: @unchecked Sendable {
        @TaskLocal static var current: Scope?

        /// The value being inserted or read.
        var value: Owner.Value? {
            didSet { shared = nil }
        }
        /// The owner the relationships of the value being read share, made for the first of them.
        var owner: Owner? {
            if shared == nil { shared = value.map { (value: Owner.Value) -> Owner in Owner(value) } }
            return shared
        }
        private var shared: Owner? = nil
        /// While a value is decoded, the owner of each default that a decoded relationship then replaces.
        let unused: Owner?
        /// What those defaults declare, in the order of the properties, or nil when the type is known already.
        var declared: [Database.Declaration]?
        /// The relationships an autoclosure read.
        var read: [(owner: Owner, property: String?)] = []

        /// For inserting `value`, for reading it when `isDecoding`, or for learning what a type declares when `isLearning` too.
        init(value: Owner.Value? = nil, isDecoding: Bool = false, isLearning: Bool = false) {
            self.value = value
            unused = isDecoding ? Owner() : nil
            declared = isLearning ? [] : nil
        }

        /// Notes that the relationship `property` of the value `owner` belongs to was read.
        func read(_ owner: Owner, _ property: String?) {
            read.append((owner: owner, property: property))
        }

        /// The relationship `property` reads, such as `book.author`, and the types its value brings, or nil
        /// when no context has inserted or fetched that value. Traps when it does not read exactly one relationship.
        static func place<Value>(of property: () -> Value) -> (place: Database.Place, types: [String: Database.Schema])? {
            let scope: Scope = Scope()
            _ = $current.withValue(scope) { () -> Value in property() }
            precondition(scope.read.count == 1, scope.read.isEmpty
                ? "The \(Value.self) given is not a @Reference or @References property of a value, such as book.author."
                : "The \(Value.self) given reads \(scope.read.count) relationships. Name one, such as book.author.")
            return scope.read[0].owner.place(at: scope.read[0].property)
        }
    }
}

extension Database {
    /// The other side of `side`, a property of a type with `relationships`: the one its `from:` names, or the one of the type it
    /// refers to whose `from:` names it. `target` is what that type says of its own.
    static func inverse(of side: Side, in relationships: RelationshipProperties, answeredBy target: RelationshipProperties) -> Side? {
        guard let declared: RelationshipProperties.Value = relationships[side.property] else { return nil }
        if let inverse: String = declared.inverse {
            return (type: declared.target, property: inverse, isToOne: target[inverse]?.isToOne ?? false)
        }
        for (answer, relationship): (String, RelationshipProperties.Value) in target
        where relationship.inverse == side.property && relationship.target == side.type {
            return (type: declared.target, property: answer, isToOne: relationship.isToOne)
        }
        return nil
    }
}

extension Database.Connection {
    /// The other side of `side`, on a context's drafts, which learn of `known` types that a value from another context brings.
    mutating func inverse(of side: Database.Side, learning known: [String: Database.Schema] = [:]) -> Database.Side? {
        if types[side.type] == nil {
            for (table, schema): (String, Database.Schema) in known where types[table] == nil {
                types[table] = schema
                // The other context may be of another database.
                if let assets: Database.Assets = schema.assets, let assetsDirectory { types[table]?.assets = Database.Assets(directory: assetsDirectory, properties: assets.properties) }
            }
        }
        guard let relationships: Database.RelationshipProperties = types[side.type]?.relationships, let target: String = relationships[side.property]?.target else { return nil }
        return Database.inverse(of: side, in: relationships, answeredBy: types[target]?.relationships ?? [:])
    }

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
    mutating func relationships(of place: Database.Place, with other: String? = nil, inverse: Database.Side?, isRanked: Bool = false) throws -> [Database.Relationship.Found] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let isDrafted: Bool = isDrafts && changed.contains(Database.Relationship.table)
        let isRanked: Bool = isRanked && inverse?.isToOne == true
        var found: [Database.Relationship.Found] = []
        var isMissing: Bool = false
        for (index, source): (Int, Database.Side?) in [place.side, inverse].enumerated() {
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
                    let code: Int32 = sqlite3_bind_text(statement, parameter, text, Int32(text.utf8.count), Self.transient)
                    guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                }
                var stepped: Int32 = sqlite3_step(statement)
                while stepped == SQLITE_ROW {
                    // One a server wrote with no other end, or under any id but a `UUID`, is none.
                    if let other: UnsafePointer<UInt8> = sqlite3_column_text(statement, 2), sqlite3_column_type(statement, 0) == SQLITE_BLOB, sqlite3_column_bytes(statement, 0) == 16 {
                        let id: UUID = UUID(uuid: UnsafeRawPointer(sqlite3_column_blob(statement, 0)!).loadUnaligned(as: uuid_t.self))
                        found.append((id: id, added: sqlite3_column_double(statement, 1), other: String(cString: other), isNewest: sqlite3_column_int(statement, 3) == 1))
                    }
                    stepped = sqlite3_step(statement)
                }
                guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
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
            found[left].added == found[right].added ? found[left].id > found[right].id : found[left].added > found[right].added
        }.map { (index: Int) -> Database.Relationship.Found in found[index] }
    }

    /// The ids of the values a property refers to: the newest when it refers to one, otherwise each once, in the order they were
    /// added.
    ///
    /// When the `inverse` refers to one value, a relationship counts only if it is also the newest there. Two devices can each
    /// give one passport to another person: the later one has it, seen from every side, and the other person has none.
    mutating func targets(of place: Database.Place, inverse: Database.Side?) throws -> [String] {
        let found: [Database.Relationship.Found] = try relationships(of: place, inverse: inverse, isRanked: true)
        var targets: [String] = []
        var seen: Set<String> = []
        for relationship: Database.Relationship.Found in place.side.isToOne ? Array(found.prefix(1)) : found.reversed()
        where relationship.isNewest && seen.insert(relationship.other).inserted {
            targets.append(relationship.other)
        }
        return targets
    }

    /// How many values in `table` a property that refers to many shows, as ``targets(of:inverse:)`` finds them. One whose value has not
    /// arrived does not count.
    ///
    /// SQLite counts them in one query, unless a draft changes the relationships, or the ids are not `isText`, as a `String` and a
    /// `UUID` are: then a relationship's text does not say which key it is of.
    mutating func count(of place: Database.Place, inverse: Database.Side?, in table: String, isText: Bool) throws -> Int {
        guard isText, isDrafts, !changed.contains(Database.Relationship.table) else { return try count(ids: targets(of: place, inverse: inverse), in: table) }
        guard try statement(ifTablesExist: Database.Relationship.queries[0].saved) != nil else { return 0 }
        let isRanked: Bool = inverse?.isToOne == true
        let found: String = Database.Relationship.queries.prefix(inverse == nil ? 1 : 2).map { (queries: Database.Relationship.Queries) -> String in
            "SELECT row_key(other) FROM (\(isRanked ? queries.newest : queries.saved)) WHERE typeof(id) = 'blob' AND length(id) = 16" + (isRanked ? " AND isNewest" : "")
        }.joined(separator: " UNION ALL ")
        var arguments: [String] = [place.id, place.side.type, place.side.property, place.side.type]
        if let inverse { arguments += [inverse.property, inverse.type] }
        if let inverse, isRanked { arguments += ["", inverse.type] }
        return try count(in: table, where: PredicateSQL(condition: "id IN (\(found))", arguments: arguments))
    }

    /// Keeps relationships true to the values, in the transaction of a server's changes, once every value is written.
    ///
    /// - Each relationship of a value in `deleted` is deleted with it, one another device has not heard of yet too, and those
    ///   deletions upload as any does. No delete rule runs, as the device that made the deletion ran them.
    /// - Relationships that ended with a value's deletion come back when that deletion is in doubt, so that the value has them if
    ///   the app keeps it: when another device deleted a value edited here, whose relationships are among those `removed`, or edited
    ///   one deleted here, which is `contested`.
    ///
    /// Where two devices gave a `@Reference` different values, both relationships stay, and reads show the newest: only the types say
    /// that a property refers to one value, so a context that knows them deletes the older.
    /// - Returns: The relationships that came back, which then compete as any that arrive do.
    mutating func settleRelationships(deleted: [(table: String, id: Database.Row.ID)], contested: [(table: String, id: Database.Row.ID)], removed: [Data]) throws -> [Database.Row.ID] {
        let table: String = Database.Relationship.table
        var returned: [Database.Row.ID] = []
        guard !deleted.isEmpty || !contested.isEmpty || !removed.isEmpty, try statement(ifTablesExist: Database.Relationship.touching) != nil else { return returned }
        for (type, id): (String, Database.Row.ID) in contested {
            // Edited elsewhere and deleted here: the app has yet to say which it is.
            guard let value: Database.Row = try fetch(id: id, in: type), value.value == nil, value.needsMerge else { continue }
            let text: String = id.text
            // Deleted with the value or after it, as one the app removed before did not end with it.
            let ended: [Database.Relationship.Undated] = try relationships(Database.Relationship.deleted) { (statement: OpaquePointer) -> Int32 in
                var code: Int32 = sqlite3_bind_text(statement, 1, text, Int32(text.utf8.count), Self.transient)
                if code == SQLITE_OK { code = sqlite3_bind_text(statement, 2, type, Int32(type.utf8.count), Self.transient) }
                return code == SQLITE_OK ? sqlite3_bind_int64(statement, 3, Int64((value.modified.timeIntervalSince1970 * 1000).rounded())) : code
            }
            for relationship: Database.Relationship.Undated in ended {
                guard let stored: Database.Row = try fetch(id: .string(relationship.id.text), in: table) else { continue }
                var kept: Database.Row = stored
                kept.ours = nil
                kept.base = nil
                kept.schema = nil
                try persist(kept.resolved(using: Database.Relationship.schema), over: stored, in: table, using: nil)
                returned.append(stored.id)
            }
        }
        for value: Data in removed {
            guard let relationship: Database.Relationship = try? JSONBDecoder().decode(Database.Relationship.self, from: value) else { continue }
            // Deleted elsewhere, and edited here: the app has yet to say which it is.
            let values: [Database.Row] = try [relationship.source, relationship.target].compactMap { (end: Database.Relationship.End) throws -> Database.Row? in
                for id: Database.Row.ID in Database.Row.ID.reading(end.id) {
                    if let row: Database.Row = try fetch(id: id, in: end.type), row.value != nil { return row }
                }
                return nil
            }
            guard values.count == 2, values.contains(where: { (row: Database.Row) -> Bool in row.theirs == nil && row.needsMerge }) else { continue }
            let id: Database.Row.ID = .string(relationship.id.text)
            try merge(Database.Row(id: id, schema: nil, modified: Date(), ours: JSONBEncoder().encode(relationship)), over: fetch(id: id, in: table), into: table, using: Database.Relationship.schema)
            returned.append(id)
        }
        // An edit made here since keeps a value the server deleted.
        for (type, id): (String, Database.Row.ID) in deleted where try hasValue(id: id, in: type) != true {
            for relationship: Database.Relationship.Undated in try relationships(touching: Database.Relationship.End(type: type, id: id.text)) {
                guard let stored: Database.Row = try fetch(id: .string(relationship.id.text), in: table), let value: Data = stored.value else { continue }
                try merge(Database.Row(id: stored.id, schema: nil, modified: Date(), ours: Database.Row.tombstone, base: value), over: stored, into: table, using: Database.Relationship.schema)
            }
        }
        return returned
    }

    /// Keeps relationships true to the values, in the transaction of a context's save, once every draft has merged, and runs delete rules.
    /// A sync calls it too, for those that `arrived` from the server.
    ///
    /// - Each relationship of a value in `deleted` is deleted with it, and the property's ``DeleteRule`` says what becomes of the
    ///   value at the other end.
    /// - Each value a `.deleteOrphans` property let go of, whose relationship is among those `removed`, is deleted if nothing
    ///   else refers to it.
    /// - Of those `added` here, one whose value was deleted before it is dropped. One that `arrived` may come before its values do.
    /// - Where any of either shares a property that refers to one value, only the newest stays.
    ///
    /// No rule deletes a value the app inserted or related after the deletion or removal that set it off, as `history` tells: with a save
    /// between, it would be a new one.
    ///
    /// `types` are those the context knows, by table.
    mutating func settleRelationships(deleted: [(table: String, id: Database.Row.ID)] = [], removed: [Data] = [], added: [Database.Row.ID] = [], arrived: [Database.Row.ID] = [], using types: [String: Database.Schema], history: Database.History = Database.History()) throws {
        typealias End = Database.Relationship.End
        let table: String = Database.Relationship.table
        guard try statement(ifTablesExist: Database.Relationship.touching) != nil else { return }
        /// What the type of `table` says of its relationships.
        func properties(of table: String) -> Database.RelationshipProperties { types[table]?.relationships ?? [:] }
        /// Every one at an end of `relationship` that refers to one value, newest first, after leaving out `gone`'s own end.
        func competing(with relationship: Database.Relationship.Undated, leaving gone: End? = nil) throws -> [[Database.Relationship.Found]] {
            guard let relationships: Database.RelationshipProperties = types[relationship.source.type]?.relationships, let declared: Database.RelationshipProperties.Value = relationships[relationship.property] else { return [] }
            let source: Database.Side = (type: relationship.source.type, property: relationship.property, isToOne: declared.isToOne)
            let target: Database.Side? = Database.inverse(of: source, in: relationships, answeredBy: properties(of: declared.target))
            var competing: [[Database.Relationship.Found]] = []
            if source.isToOne, relationship.source != gone { competing.append(try self.relationships(of: (id: relationship.source.id, side: source), inverse: target)) }
            if let target, target.isToOne, relationship.target != gone { competing.append(try self.relationships(of: (id: relationship.target.id, side: target), inverse: source)) }
            return competing
        }
        /// The value that the property of `holder` in `relationship` refers to, and the property's rule.
        func held(by holder: End, in relationship: Database.Relationship.Undated) -> (end: End, rule: DeleteRule)? {
            guard let declared: Database.RelationshipProperties.Value = types[relationship.source.type]?.relationships[relationship.property] else { return nil }
            if holder == relationship.source { return (end: relationship.target, rule: declared.deleteRule) }
            // One made before the app had both sides starts at the side that has a `from:` now.
            guard let inverse: String = declared.inverse, let answer: Database.RelationshipProperties.Value = properties(of: declared.target)[inverse] else { return nil }
            return (end: relationship.source, rule: answer.deleteRule)
        }
        /// The first row of the value at `end` that `isFound` accepts.
        func row(of end: End, where isFound: (Database.Row) -> Bool) throws -> Database.Row? {
            for id: Database.Row.ID in Database.Row.ID.reading(end.id) {
                if let row: Database.Row = try fetch(id: id, in: end.type), isFound(row) { return row }
            }
            return nil
        }
        /// Deletes the value `stored` holds, if any, as a save of its deletion does.
        func delete(_ stored: Database.Row, using schema: Database.Schema) throws {
            guard let value: Data = stored.value else { return }
            let deletion: Database.Row = Database.Row(id: stored.id, schema: nil, modified: Date(), ours: Database.Row.tombstone, base: value)
            try merge(deletion, over: stored, into: schema.table, using: schema)
        }
        var ended: Set<UUID> = []
        /// Deletes the relationships that `ended`.
        func deleteEnded() throws {
            guard !ended.isEmpty else { return }
            for id: UUID in ended {
                if let stored: Database.Row = try fetch(id: .string(id.text), in: table) { try delete(stored, using: Database.Relationship.schema) }
            }
            ended.removeAll()
        }

        let hasOrphans: Bool = types.values.contains { (schema: Database.Schema) -> Bool in schema.relationships.values.contains { $0.deleteRule == .deleteOrphans } }
        // Values that may be orphans, each of which nothing refers to unless it is found to.
        var released: [End: Int] = [:]
        for value: Data in removed where hasOrphans {
            guard let relationship: Database.Relationship = try? JSONBDecoder().decode(Database.Relationship.self, from: value) else { continue }
            let order: Int = history.changes[table]?[relationship.id.text]?.order ?? .max
            for end: End in [relationship.source, relationship.target] {
                if let held: (end: End, rule: DeleteRule) = held(by: end, in: (id: relationship.id, source: relationship.source, property: relationship.property, target: relationship.target)), held.rule == .deleteOrphans,
                   !history.isInserted(held.end, after: order) {
                    released[held.end] = max(order, released[held.end] ?? 0)
                }
            }
        }

        // Whether each end is a value here, asked once, as many relationships often share one, such as an author or a tag.
        var isHere: [End: Bool] = [:]
        for (index, id): (Int, Database.Row.ID) in (added + arrived).enumerated() {
            // One deleted here, or that a server wrote and does not read as a relationship, is none.
            guard let relationship: Database.Relationship.Undated = try relationships(Database.Relationship.identified, bind: { (statement: OpaquePointer) throws -> Int32 in try Self.bind(id, to: statement, at: 1) }).first else { continue }
            let isWhole: Bool = try index >= added.count || [relationship.source, relationship.target].allSatisfy { (end: End) throws -> Bool in
                if let isKnown: Bool = isHere[end] { return isKnown }
                let isValue: Bool = try Database.Row.ID.reading(end.id).contains { (key: Database.Row.ID) throws -> Bool in try hasValue(id: key, in: end.type) == true }
                isHere[end] = isValue
                return isValue
            }
            guard isWhole else {
                ended.insert(relationship.id)
                continue
            }
            for found: [Database.Relationship.Found] in try competing(with: relationship) { ended.formUnion(found.dropFirst().map(\.id)) }
        }

        // Every value deleted, in the order found, each followed by those its rules delete.
        var gone: [(end: End, order: Int)] = []
        for (type, id): (String, Database.Row.ID) in deleted where try hasValue(id: id, in: type) != true {
            gone.append((end: End(type: type, id: id.text), order: history.changes[type]?[id.text]?.order ?? .max))
        }
        /// Deletes the value at `end` for a rule set off at `order`, so that its own rules run next.
        func delete(_ end: End, at order: Int) throws {
            // Inferred with the type whose rule this is.
            guard let schema: Database.Schema = types[end.type] else { return }
            guard let stored: Database.Row = try row(of: end, where: { (row: Database.Row) -> Bool in row.value != nil }) else { return }
            // One a server sent under another record's name cannot be deleted. It stays, waiting for the app, rather than fail the save.
            do { try delete(stored, using: schema) } catch is Database.Failure { return }
            gone.append((end: end, order: order))
        }
        // Values let go of that something still refers to, unless that is deleted next.
        var kept: [End: Int] = [:]
        var next: Int = 0
        while next < gone.count || !released.isEmpty {
            while next < gone.count {
                let (end, order): (End, Int) = gone[next]
                next += 1
                for relationship: Database.Relationship.Undated in try relationships(touching: end) {
                    ended.insert(relationship.id)
                    let other: End = relationship.source == end ? relationship.target : relationship.source
                    if let order: Int = kept.removeValue(forKey: other) { released[other] = order }
                    let held: (end: End, rule: DeleteRule)? = held(by: end, in: relationship)
                    // An older one another device made of the same property would show in its place.
                    var isShown: Bool = true
                    for found: [Database.Relationship.Found] in try competing(with: relationship, leaving: held?.rule == .cascade ? nil : end) {
                        if let place: Int = found.firstIndex(where: { $0.id == relationship.id }) { ended.formUnion(found[place...].map(\.id)) }
                        if found.first?.id != relationship.id { isShown = false }
                    }
                    guard let held, !history.isInserted(held.end, after: order), !history.isInserted(relationship.id, after: order) else { continue }
                    switch held.rule {
                    case .nullify: break
                    // One given to another owner since is no longer this one's, though that is not settled yet.
                    case .cascade: if isShown { try delete(held.end, at: order) }
                    case .deleteOrphans: released[held.end] = max(order, released[held.end] ?? 0)
                    }
                }
            }
            // All that is left refers to a value that stays.
            try deleteEnded()
            for (end, order): (End, Int) in released {
                let relationships: Database.RelationshipProperties = properties(of: end.type)
                // What refers to it, and what it refers to that refers back. Its own one-sided relationships do not count.
                let sides: [String] = relationships.compactMap { (property: String, declared: Database.RelationshipProperties.Value) -> String? in
                    Database.inverse(of: (type: end.type, property: property, isToOne: declared.isToOne), in: relationships, answeredBy: properties(of: declared.target)) == nil ? nil : property
                }
                if try isReferred(to: end, from: sides) { kept[end] = order } else { try delete(end, at: order) }
            }
            released.removeAll()
        }
        try deleteEnded()
    }

    /// Whether any relationship refers to the value at `end`, or one of its own through a property in `sides` does to another.
    private mutating func isReferred(to end: Database.Relationship.End, from sides: [String]) throws -> Bool {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        for side: String? in [nil] + sides {
            let statement: OpaquePointer = try self.statement(side == nil ? Database.Relationship.referring : Database.Relationship.referred)
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            for (parameter, text): (Int32, String?) in [(1, end.id), (2, end.type), (3, side)] {
                guard let text else { continue }
                let code: Int32 = sqlite3_bind_text(statement, parameter, text, Int32(text.utf8.count), Self.transient)
                guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            }
            let stepped: Int32 = sqlite3_step(statement)
            guard stepped == SQLITE_ROW || stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            if stepped == SQLITE_ROW { return true }
        }
        return false
    }

    /// Every relationship that `property` of `source` has here, or had until it was deleted, if that has not been uploaded.
    mutating func relationships(of source: Database.Relationship.End, property: String) throws -> [Database.Relationship.Undated] {
        guard try statement(ifTablesExist: Database.Relationship.held) != nil else { return [] }
        return try relationships(Database.Relationship.held) { (statement: OpaquePointer) -> Int32 in
            var code: Int32 = SQLITE_OK
            for (index, text): (Int, String) in [source.id, source.type, property].enumerated() where code == SQLITE_OK {
                code = sqlite3_bind_text(statement, Int32(index + 1), text, Int32(text.utf8.count), Self.transient)
            }
            return code
        }
    }

    /// Whether the row with `id` in `table` of `database` holds a value, which is not read, or nil when there is no row.
    mutating func hasValue(id: Database.Row.ID, in table: String, of database: String = "main") throws -> Bool? {
        try withRow(id: id, in: table, of: database) { (row: OpaquePointer) -> Bool in
            // `ours`, then `theirs`. A tombstone is one byte, and no value's JSONB in `ours` is that byte.
            guard sqlite3_column_type(row, 3) != SQLITE_NULL else { return sqlite3_column_type(row, 4) != SQLITE_NULL }
            return sqlite3_column_bytes(row, 3) != 1 || sqlite3_column_blob(row, 3)?.load(as: UInt8.self) != Database.Row.tombstone[0]
        }
    }

    /// Every relationship of the value at `end`, from either end: on a context's drafts, those the context shows.
    mutating func relationships(touching end: Database.Relationship.End) throws -> [Database.Relationship.Undated] {
        var found: [Database.Relationship.Undated] = []
        let sources: [String] = !isDrafts ? [Database.Relationship.touching] : changed.contains(Database.Relationship.table)
            ? [Database.Relationship.touching, Database.Relationship.undraftedTouching] : [Database.Relationship.savedTouching]
        for sql: String in sources where try statement(ifTablesExist: sql) != nil {
            found += try relationships(sql) { (statement: OpaquePointer) -> Int32 in
                // As text, which a relationship holds, whatever the id's own column does.
                let code: Int32 = sqlite3_bind_text(statement, 1, end.id, Int32(end.id.utf8.count), Self.transient)
                return code == SQLITE_OK ? sqlite3_bind_text(statement, 2, end.type, Int32(end.type.utf8.count), Self.transient) : code
            }
        }
        return found
    }

    /// The relationships of this database that `sql`, one of the queries for ``Database/Relationship/Undated`` ones, selects
    /// once `bind` has given it what to look for.
    private mutating func relationships(_ sql: String, bind: (OpaquePointer) throws -> Int32) throws -> [Database.Relationship.Undated] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer = try self.statement(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try bind(statement)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
        var relationships: [Database.Relationship.Undated] = []
        var stepped: Int32 = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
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
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        return relationships
    }
}
