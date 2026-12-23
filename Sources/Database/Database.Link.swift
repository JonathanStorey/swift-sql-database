#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// What a type says of its relationships: by property, the table of the type each refers to, and the property there it
    /// names with `from:`, if any.
    typealias References = [String: (target: String, inverse: String?)]

    /// A relationship as its declaration states it: the table of the type it refers to, and what finds its `from:`, if any.
    typealias Declaration = (target: String, inverse: (() throws -> Inverse)?)

    /// The property a `from:` names: its name, the table it refers to, and whether it has a `from:` of its own.
    typealias Inverse = (property: String, target: String, isAnswer: Bool)

    /// A placeholder of `type`, and what each relationship property of it declares.
    static func declarations<T: Decodable>(of type: T.Type) throws -> (value: T, properties: [String: Declaration]) {
        let linking: Linking = Linking(value: (type: tableName(for: type), id: "", references: [:]), isDecoding: true, isLearning: true)
        // Swift runs every default, in the order declared, before it decodes, in the order of the coding keys.
        let value: T = try Linking.$current.withValue(linking) { () throws -> T in try JSONSchema.placeholder(for: type).value }
        let declared: [Declaration] = linking.declared ?? []
        let held: [any Relationship] = Mirror(reflecting: value).children.compactMap { (child: Mirror.Child) -> (any Relationship)? in child.value as? any Relationship }
        var properties: [String: Declaration] = [:]
        // Any heard after these are of structs nested in the value, whose references no context knows.
        for (index, relationship): (Int, any Relationship) in held.enumerated() {
            guard let property: String = relationship.property, index < declared.count, declared[index].target == relationship.target else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) must declare each @Reference where the property is, before any property whose default value has one.")
            }
            properties[property] = declared[index]
        }
        return (value: value, properties: properties)
    }

    /// The relationships of `type`, each `from:` found and checked.
    /// - Throws: A ``DatabaseError`` when a `from:` does not name the one plain property that refers back to it.
    static func references<T: Decodable>(of type: T.Type) throws -> References {
        let table: String = tableName(for: type)
        var references: References = [:]
        for (property, declaration): (String, Declaration) in try declarations(of: type).properties {
            guard let inverse: Inverse = try declaration.inverse?() else {
                references[property] = (target: declaration.target, inverse: nil)
                continue
            }
            let name: String = "\(table).\(property) is from: \(declaration.target).\(inverse.property)"
            guard inverse.target == table else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), which refers to \(inverse.target) and not to \(table).")
            }
            guard !inverse.isAnswer else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), which has a from: itself. Only one side names the other.")
            }
            guard !references.values.contains(where: { $0.target == declaration.target && $0.inverse == inverse.property }) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), as another property of \(table) is. Only one can be its other side.")
            }
            references[property] = (target: declaration.target, inverse: inverse.property)
        }
        return references
    }

    /// One link between two values, made through a `@Reference` property: a row of its own, saved and synced as any value is.
    ///
    ///     {"id": "6C0C…", "source": {"type": "Book", "id": "E621…", "property": "author", "isToOne": true},
    ///      "target": {"type": "Author", "id": "7", "isToOne": false}, "added": 788745600.5}
    ///
    /// The source is the side without `from:`. A link is only ever added or deleted, never edited, and its id is its own, so no
    /// two devices can change the same link in ways that conflict: whatever each adds or deletes, all of it holds. When two
    /// devices point one property at different values, both links arrive everywhere, and every device shows the one added last.
    struct Link: Codable, Identifiable, Sendable {
        /// A value a link touches, and the property that holds the link there, if any.
        struct End: Codable, Hashable, Sendable {
            /// The value's table: see ``Database/tableName(for:)``.
            let type: String
            /// The value's id as text: see ``Database/Row/ID/text``.
            let id: String
            /// The property's name in the value's JSON, or nil at the target of a relationship with one side.
            let property: String?
            /// Whether `property` refers to one value, so that only its newest link counts.
            let isToOne: Bool

            init(type: String, id: String, property: String? = nil) {
                self.type = type
                self.id = id
                self.property = property
                isToOne = property != nil
            }
        }

        /// A new `UUID` as text, which reads several times faster than a `UUID` does.
        let id: String
        let source: End
        let target: End
        /// When it was added, which decides between links two devices added to one property.
        let added: Date

        /// The table links are kept in, and the name they sync under.
        static let table: String = Database.tableName(for: Link.self)

        /// The SQL that makes an index for each end, made with the table. Each holds all a lookup from that end reads, so none
        /// opens a link's row.
        static let indexes: String = [("source", "target"), ("target", "source")].map { (near: String, far: String) -> String in
            let fields: [String] = ["\(near).id", "\(near).type", "source.property", "source.type", "added", "\(far).id"]
            // Each once, as the near end may be the source.
            var columns: [String] = []
            for field: String in fields where !columns.contains(field.sql) { columns.append(field.sql) }
            return #"CREATE INDEX main."\#(table).\#(near)" ON "\#(table)" (\#(columns.joined(separator: ", ")), id);"#
        }.joined()

        /// The queries behind ``Connection/links(of:inverse:)``, for links that start at a value and for those that end at one:
        /// a connection's own, the container's beside a context's drafts, and those of the container with no draft over them.
        static let queries: [(own: String, saved: String, undrafted: String)] = [("source", "target"), ("target", "source")].map { (near: String, far: String) -> (own: String, saved: String, undrafted: String) in
            let fields: [String] = ["\(near).id", "\(near).type", "source.property", "source.type", "added", "\(far).id"].map(\.sql)
            let columns: String = "SELECT id, \(fields[4]), \(fields[5])"
            let test: String = "WHERE \(fields[0]) = ?1 AND \(fields[1]) = ?2 AND \(fields[2]) = ?3 AND \(fields[3]) = ?4"
            let saved: String = #"\#(columns) FROM container."\#(table)" AS shown \#(test)"#
            let own: String = #"\#(columns) FROM main."\#(table)" \#(test)"#
            let undrafted: String = saved + #" AND NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
            return (own: own, saved: saved, undrafted: undrafted)
        }

        /// The query for every link that touches a value, from either end.
        static let touching: String = ["source", "target"].map { (end: String) -> String in
            #"SELECT \#(Connection.document) FROM main."\#(table)" WHERE \#("\(end).id".sql) = ?1 AND \#("\(end).type".sql) = ?2"#
        }.joined(separator: " UNION ALL ")
    }
}

private extension String {
    /// The SQL that reads the field this names from a link, such as `source.id`, spelled the same in an index and a query so
    /// that one serves the other.
    var sql: String { "(\(Database.Connection.document) ->> '$.\(self)')" }
}

extension Database.Row.ID {
    /// The id as a link holds it: a `String` or `UUID` as it is, and any other id as its JSON, which no server can reorder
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

/// A relationship property of any type, for reading its name and the table it refers to off a value.
protocol Relationship {
    var property: String? { get }
    var target: String { get }
}

extension Reference: Relationship {
    var target: String { Database.tableName(for: Target.self) }
}

/// Which value a relationship belongs to, shared by every copy of that value: empty until a context inserts or fetches it.
final class Origin: Sendable {
    /// A value as its relationships know it: its table, its id as text, and what its type says of its relationships.
    typealias Value = (type: String, id: String, references: Database.References)
    /// Makes the link to the value a new one was given when it was made.
    typealias Link = @Sendable (Database.Context, Database.Link.End, Database.References) throws -> Void

    private typealias State = (value: Value?, property: String?, link: Link?, isAmbiguous: Bool)

    private let state: Mutex<State>

    init() {
        state = Mutex((value: nil, property: nil, link: nil, isAmbiguous: false))
    }

    /// The origin of a relationship to `target`, held until a context first inserts the value and links it.
    init<Target: Codable & Identifiable & SendableMetatype>(linking target: Target) where Target.ID: Codable {
        // Only a `Reference` whose target is `Sendable` is `Sendable`, so no other leaves the task it was made in.
        nonisolated(unsafe) let target: Target = target
        let link: Link = { (context: Database.Context, end: Database.Link.End, references: Database.References) throws -> Void in
            try context.link(end, of: references, to: target)
        }
        state = Mutex((value: nil, property: nil, link: link, isAmbiguous: false))
    }

    /// The origin of every relationship of a value read from the database.
    init(_ value: Value) {
        state = Mutex((value: value, property: nil, link: nil, isAmbiguous: false))
    }

    /// Takes `value` as the one this belongs to, as its property `property` when this is the origin of one alone, and returns
    /// the link to make the first time. A copy inserted under another id makes it ambiguous, as the original shares it.
    func adopt(_ value: Value, property: String?) -> Link? {
        state.withLock { (state: inout State) -> Link? in
            if let known: Value = state.value {
                if known.type != value.type || known.id != value.id { state.isAmbiguous = true }
                return nil
            }
            state.value = value
            state.property = property
            // Let go, so a value kept for long does not keep the one it was made with.
            defer { state.link = nil }
            return state.link
        }
    }

    /// The end the property `property` of the value is, or the one property this is the origin of, and what the value's type
    /// says of its relationships.
    /// - Throws: A ``DatabaseError`` when no context has inserted or fetched the value, or a copy of it has another id.
    func end(at property: String?) throws -> (end: Database.Link.End, references: Database.References) {
        let state: State = state.withLock { (state: inout State) -> State in state }
        guard let value: Value = state.value else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "The @Reference belongs to a value this app has not inserted or fetched. Insert the value first.")
        }
        guard !state.isAmbiguous else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "The @Reference belongs to a \(value.type) that was copied under another id. Fetch the value again.")
        }
        return (end: Database.Link.End(type: value.type, id: value.id, property: property ?? state.property), references: value.references)
    }
}

/// What a context and the relationships of a value tell each other while the context encodes, decodes or names it.
///
/// A wrapper cannot see the value it is in, nor a `Codable` container the context, so the context leaves this where both
/// find it for the length of one synchronous call, as `withObservationTracking` learns what its closure reads.
final class Linking: @unchecked Sendable {
    @TaskLocal static var current: Linking?

    /// The value being inserted or read.
    var value: Origin.Value? {
        didSet { shared = nil }
    }
    /// The origin the relationships of the value being read share, made for the first of them.
    var origin: Origin? {
        if shared == nil { shared = value.map { (value: Origin.Value) -> Origin in Origin(value) } }
        return shared
    }
    private var shared: Origin? = nil
    /// While a value is decoded, the origin of each default that a decoded relationship then replaces.
    let unused: Origin?
    /// What those defaults declare, in the order of the properties, or nil when the type is known already.
    var declared: [Database.Declaration]?
    /// The relationships an autoclosure read.
    var read: [(origin: Origin, property: String?)] = []
    /// The links to make for values a new value was given when it was made.
    var links: [(Database.Context) throws -> Void] = []

    /// For inserting `value`, for reading it when `isDecoding`, or for learning what a type declares when `isLearning` too.
    init(value: Origin.Value? = nil, isDecoding: Bool = false, isLearning: Bool = false) {
        self.value = value
        unused = isDecoding ? Origin() : nil
        declared = isLearning ? [] : nil
    }

    /// The relationship `property` reads, such as `book.author`, and what the type of its value says of its relationships.
    /// - Throws: What `property` throws, or a ``DatabaseError`` when it does not read exactly one relationship, or reads one of
    ///   a value no context knows.
    static func end<Value>(of property: () throws -> Value) throws -> (end: Database.Link.End, references: Database.References) {
        let linking: Linking = Linking()
        _ = try $current.withValue(linking) { () throws -> Value in try property() }
        guard linking.read.count == 1 else {
            throw DatabaseError(code: SQLITE_MISUSE, message: linking.read.isEmpty
                ? "The \(Value.self) given is not a @Reference property of a value, such as book.author."
                : "The \(Value.self) given reads \(linking.read.count) @Reference properties. Name one, such as book.author.")
        }
        return try linking.read[0].origin.end(at: linking.read[0].property)
    }
}

extension Database.Connection {
    /// The links a property holds, newest first: each link's id, when it was added, and the id of the value at its other end.
    ///
    ///     let newest: String? = try drafts.links(of: end, inverse: "owner").first?.other
    ///
    /// A link starts at the side without `from:`, but one made before the app had both sides starts at the side it knew. So
    /// with an `inverse`, the property of `other` that is the other side, both directions are read. On a context's drafts,
    /// they are the links the context shows, its own drafts in place of the container's rows.
    mutating func links(of end: Database.Link.End, inverse: (type: String, property: String)?) throws -> [(id: Database.Row.ID, added: Double, other: String)] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let property: String = end.property else { return [] }
        var links: [(id: Database.Row.ID, added: Double, other: String)] = []
        var isMissing: Bool = false
        for (side, source): (Int, (type: String, property: String)?) in [(type: end.type, property: property), inverse].enumerated() {
            guard let source else { continue }
            let queries: (own: String, saved: String, undrafted: String) = Database.Link.queries[side]
            // A database's own connection has no container, and a table not made yet holds none.
            let sources: [String] = !isDrafts ? [queries.own] : changed.contains(Database.Link.table) ? [queries.own, queries.undrafted] : [queries.saved]
            for sql: String in sources {
                // Both sides read one table, so a missing one is asked for once: SQLite compiles the query anew each time.
                if isMissing && sql != queries.own { continue }
                guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { isMissing = true; continue }
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                for (index, text): (Int, String) in [end.id, end.type, source.property, source.type].enumerated() {
                    let code: Int32 = sqlite3_bind_text(statement, Int32(index + 1), text, Int32(text.utf8.count), Self.transient)
                    guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                }
                var stepped: Int32 = sqlite3_step(statement)
                while stepped == SQLITE_ROW {
                    // One a server wrote with no other end is none.
                    if let other: UnsafePointer<UInt8> = sqlite3_column_text(statement, 2) {
                        links.append((id: try Self.rowID(statement, 0), added: sqlite3_column_double(statement, 1), other: String(cString: other)))
                    }
                    stepped = sqlite3_step(statement)
                }
                guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            }
        }
        if links.count > 1 {
            // The id breaks a tie the same way on every device.
            links.sort { (left: (id: Database.Row.ID, added: Double, other: String), right: (id: Database.Row.ID, added: Double, other: String)) -> Bool in
                left.added == right.added ? left.id.text > right.id.text : left.added > right.added
            }
        }
        return links
    }

    /// The id of the value a property refers to, that of its newest link.
    ///
    /// With an `inverse`, only when the link is also the newest at its other end. Two devices can each give one passport to
    /// another person: the later one has it, seen from every side, and the other person has none.
    mutating func target(of end: Database.Link.End, inverse: (type: String, property: String)?) throws -> String? {
        guard let newest: (id: Database.Row.ID, added: Double, other: String) = try links(of: end, inverse: inverse).first else { return nil }
        guard let inverse, let property: String = end.property else { return newest.other }
        let other: Database.Link.End = Database.Link.End(type: inverse.type, id: newest.other, property: inverse.property)
        return try links(of: other, inverse: (type: end.type, property: property)).first?.id == newest.id ? newest.other : nil
    }

    /// Keeps the links true to the values, in the transaction of a save, once every value has merged: each link of a value
    /// in `deleted` is deleted with it, and one in `added`, made by this save, whose value was deleted before it is dropped.
    ///
    /// A deletion that arrives from the server counts as one made here, so a link another device has not heard of yet goes
    /// too, and the deletions of links upload as any deletion does.
    mutating func settleLinks(deleted: [(table: String, id: Database.Row.ID)], added: [Database.Row.ID]) throws {
        let table: String = Database.Link.table
        guard try statement(ifTablesExist: Database.Link.touching) != nil else { return }
        var ended: Set<Database.Row.ID> = []
        for (type, id): (String, Database.Row.ID) in deleted where type != table {
            // An edit made here since keeps a value the server deleted.
            guard try fetch(id: id, in: type)?.value == nil else { continue }
            for link: Database.Link in try links(touching: id.text, of: type) {
                ended.insert(.string(link.id))
                // An older link another device made to the same property would show in its place.
                for (gone, left): (Database.Link.End, Database.Link.End) in [(link.source, link.target), (link.target, link.source)]
                where gone.type == type && gone.id == id.text && left.isToOne {
                    let inverse: (type: String, property: String)? = gone.property.map { (property: String) -> (type: String, property: String) in (type: gone.type, property: property) }
                    let held: [(id: Database.Row.ID, added: Double, other: String)] = try links(of: left, inverse: inverse)
                    if let place: Int = held.firstIndex(where: { $0.id == .string(link.id) }) { ended.formUnion(held[place...].map(\.id)) }
                }
            }
        }
        for id: Database.Row.ID in added {
            guard let link: Database.Link = try fetch(id: id, in: table)?.decode() else { continue }
            let isWhole: Bool = try [link.source, link.target].allSatisfy { (end: Database.Link.End) throws -> Bool in
                try Database.Row.ID.reading(end.id).contains { (key: Database.Row.ID) throws -> Bool in try fetch(id: key, in: end.type)?.value != nil }
            }
            if !isWhole { ended.insert(id) }
        }
        guard !ended.isEmpty else { return }
        let schema: Database.Schema = schema(for: Database.Link.self)
        try register(schema)
        for id: Database.Row.ID in ended {
            guard let stored: Database.Row = try fetch(id: id, in: table), let value: Data = stored.value else { continue }
            let deletion: Database.Row = Database.Row(id: stored.id, schema: nil, modified: Date(), ours: Database.Row.tombstone, base: value)
            try merge(deletion, over: stored, into: table, using: schema)
        }
    }

    /// Every link of this database that touches the value of `type` with `id`, whichever property holds it.
    private mutating func links(touching id: String, of type: String) throws -> [Database.Link] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer = try self.statement(Database.Link.touching)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        for (index, text): (Int, String) in [id, type].enumerated() {
            let code: Int32 = sqlite3_bind_text(statement, Int32(index + 1), text, Int32(text.utf8.count), Self.transient)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
        var links: [Database.Link] = []
        var stepped: Int32 = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
            if let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, 0) {
                let document: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                // One a server wrote that does not read as a link is none.
                if let link: Database.Link = try? JSONBDecoder().decode(Database.Link.self, from: document) { links.append(link) }
            }
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        return links
    }
}

extension Database.Context {
    // MARK: Relationships

    /// The value `reference` refers to, as the app sees it through this context, or nil when it refers to none.
    ///
    ///     let author: Author? = try context.fetch(book.author)
    ///
    /// The property is named, not read: it runs once, to learn which property of which value it is.
    /// - Throws: A ``DatabaseError`` when `reference` is not one `@Reference` property, or its value was never inserted or
    ///   fetched; or a database error reading.
    public func fetch<Target: Codable & Identifiable & SendableMetatype>(_ reference: @autoclosure () throws -> Target?) throws -> Target? where Target.ID: Codable {
        saved
        try requireOpen()
        let (end, references): (Database.Link.End, Database.References) = try Linking.end(of: reference)
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> sending Target? in
            let inverse: (type: String, property: String)? = Self.inverse(of: end, in: references, answeredBy: drafts.draftSchema(for: Target.self))
            guard let id: String = try drafts.target(of: end, inverse: inverse) else { return nil }
            for key: Database.Row.ID in Database.Row.ID.reading(id) {
                if let value: Target = try value(of: Target.self, key: key, drafts: &drafts), Database.Row.matches(value, id: key) { return value }
            }
            return nil
        }
    }

    /// Makes `reference` refer to `target`, in place of any value it refers to now, as a draft until ``save()``.
    ///
    ///     try context.insert(ann, into: book.author)
    ///
    /// When `target` has a property that is the other side, it refers back from then on, and no longer to any other value.
    ///
    /// `target` is inserted too when the context shows no value with its id. One it does show is left as it is, so an older
    /// copy never undoes a later edit: insert an edited value yourself. The value `reference` belongs to never changes.
    /// - Throws: As ``fetch(_:)`` does.
    public func insert<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, into reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        try requireOpen()
        let (end, references): (Database.Link.End, Database.References) = try Linking.end(of: reference)
        try link(end, of: references, to: target)
    }

    /// Makes `reference` refer to nothing, as a draft until ``save()``, if it refers to `target` now. Neither value is
    /// deleted.
    ///
    ///     try context.remove(ann, from: book.author)
    /// - Throws: As ``fetch(_:)`` does.
    public func remove<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, from reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        try requireOpen()
        let (end, references): (Database.Link.End, Database.References) = try Linking.end(of: reference)
        let id: String = Database.Row.ID(key: target.id, of: Target.self).text
        let ended: Set<Database.Row.ID> = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Set<Database.Row.ID> in
            let inverse: (type: String, property: String)? = Self.inverse(of: end, in: references, answeredBy: drafts.draftSchema(for: Target.self))
            let links: (isLinked: Bool, ids: Set<Database.Row.ID>) = try Self.links(of: end, to: id, inverse: inverse, drafts: &drafts)
            return links.isLinked ? links.ids : []
        }
        for id: Database.Row.ID in ended { delete(Database.Link.self, id: id.text) }
    }

    /// Links the property `end`, of a value whose type has `references`, to `target`, as ``insert(_:into:)`` does.
    func link<Target: Codable & Identifiable & SendableMetatype>(_ end: Database.Link.End, of references: Database.References, to target: Target) throws where Target.ID: Codable {
        let key: Database.Row.ID = Database.Row.ID(key: target.id, of: Target.self)
        // The links to end, or nil when the two are linked already.
        let (inverse, ended, isShown): ((type: String, property: String)?, Set<Database.Row.ID>?, Bool) = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> ((type: String, property: String)?, Set<Database.Row.ID>?, Bool) in
            let schema: Database.Schema = drafts.draftSchema(for: Target.self)
            let inverse: (type: String, property: String)? = Self.inverse(of: end, in: references, answeredBy: schema)
            let draft: Database.Row? = drafts.changed.contains(schema.table) ? try drafts.fetch(id: key, in: schema.table) : nil
            let shown: Database.Row? = try draft ?? drafts.fetch(id: key, in: schema.table, of: "container")
            let links: (isLinked: Bool, ids: Set<Database.Row.ID>) = try Self.links(of: end, to: key.text, inverse: inverse, drafts: &drafts)
            return (inverse, links.isLinked ? nil : links.ids, shown?.value != nil)
        }
        if !isShown { insert(target) }
        guard let ended else { return }
        for id: Database.Row.ID in ended { delete(Database.Link.self, id: id.text) }
        let other: Database.Link.End = Database.Link.End(type: Database.tableName(for: Target.self), id: key.text, property: inverse?.property)
        // A link starts at the side without `from:`.
        let isAnswer: Bool = end.property.flatMap { (property: String) -> String? in references[property]?.inverse } != nil
        insert(Database.Link(id: UUID().uuidString, source: isAnswer ? other : end, target: isAnswer ? end : other, added: Date()))
    }

    /// The other side of the property `end`, of a value whose type has `references`: the one its `from:` names, or the one of
    /// the type it refers to whose `from:` names it.
    private static func inverse(of end: Database.Link.End, in references: Database.References, answeredBy target: Database.Schema) -> (type: String, property: String)? {
        guard let property: String = end.property else { return nil }
        if let inverse: String = references[property]?.inverse { return (type: target.table, property: inverse) }
        for (answer, reference): (String, (target: String, inverse: String?)) in target.references where reference.inverse == property && reference.target == end.type {
            return (type: target.table, property: answer)
        }
        return nil
    }

    /// Whether the property `end` refers to the value with `id`, and every link that ends when it changes: all it holds, older
    /// ones two devices can leave included, as one would show in the newest's place, and all its other side holds on that value.
    private static func links(of end: Database.Link.End, to id: String, inverse: (type: String, property: String)?, drafts: inout Database.Connection) throws -> (isLinked: Bool, ids: Set<Database.Row.ID>) {
        let held: [(id: Database.Row.ID, added: Double, other: String)] = try drafts.links(of: end, inverse: inverse)
        let ids: Set<Database.Row.ID> = Set(held.map(\.id))
        guard let inverse, let property: String = end.property else { return (isLinked: held.first?.other == id, ids: ids) }
        let other: Database.Link.End = Database.Link.End(type: inverse.type, id: id, property: inverse.property)
        let others: [(id: Database.Row.ID, added: Double, other: String)] = try drafts.links(of: other, inverse: (type: end.type, property: property))
        // Only the newest at both ends counts, as in ``Database/Connection/target(of:inverse:)``.
        return (isLinked: held.first != nil && held.first?.id == others.first?.id, ids: ids.union(others.map(\.id)))
    }
}
