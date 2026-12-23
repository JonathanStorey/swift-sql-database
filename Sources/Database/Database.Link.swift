#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// One link from a value's `@Reference` property to the value it refers to: a row of its own, saved and synced as any
    /// value is.
    ///
    ///     {"id": "6C0C…", "source": {"type": "Book", "id": "E621…", "property": "author"}, "target": {"type": "Author", "id": "7"}, "added": 788745600.5}
    ///
    /// A link is only ever added or deleted, never edited, and its id is its own, so no two devices can change the same
    /// link in ways that conflict: whatever each adds or deletes, all of it holds. When two devices point one property at
    /// different values, both links arrive everywhere, and every device shows the one added last.
    struct Link: Codable, Identifiable, Sendable {
        /// A value a link touches, and at its source the property it belongs to.
        struct End: Codable, Hashable, Sendable {
            /// The value's table: see ``Database/tableName(for:)``.
            let type: String
            /// The value's id as text: a `String` or `UUID` as it is, and any other id as its JSON, which no
            /// server can reorder inside a text. A type's ids are all of one kind, so an `Int` 7 and a `String` "7" never meet.
            let id: String
            /// The property's name in the value's JSON.
            let property: String?

            init(type: String, id: Row.ID, property: String? = nil) {
                self.type = type
                self.property = property
                if case .string(let text) = id { self.id = text } else { self.id = id.description }
            }

            /// The keys the value's row may have: what the id is the JSON of, when it is a number, an object or an array, and the id
            /// as text, which may look like one.
            var keys: [Row.ID] {
                guard Double(id) != nil || id.hasPrefix("{") || id.hasPrefix("["), let parsed: Row.ID = try? Row.ID(parsing: id) else { return [.string(id)] }
                return [parsed, .string(id)]
            }
        }

        /// A new `UUID` as text, which reads several times faster than a `UUID` does.
        let id: String
        let source: End
        let target: End
        /// When it was added, which decides between links two devices added to one property.
        let added: Date
        /// Whether `source`'s property refers to one value, so that only its newest link counts.
        let isToOne: Bool

        /// The table links are kept in, and the name they sync under.
        static let table: String = Database.tableName(for: Link.self)

        /// The queries behind ``Connection/links(at:from:)`` for the end `side` names, written once as each lookup runs one: a
        /// connection's own links, the container's beside a context's drafts, and those of the container with no draft over them.
        static let queries: [String: (own: String, saved: String, undrafted: String)] = {
            let document: String = Connection.document
            return Dictionary(uniqueKeysWithValues: ["source", "target"].map { (side: String) -> (String, (own: String, saved: String, undrafted: String)) in
                let test: String = "WHERE (\(document) ->> '$.\(side).id') = ?1 AND (\(document) ->> '$.\(side).type') = ?2 AND (?3 IS NULL OR (\(document) ->> '$.\(side).property') = ?3)"
                let saved: String = #"SELECT \#(document) FROM container."\#(table)" AS shown \#(test)"#
                return (side, (
                    own: #"SELECT \#(document) FROM main."\#(table)" \#(test)"#,
                    saved: saved,
                    undrafted: saved + #" AND NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
                ))
            })
        }()
    }
}

/// Which property of which value a relationship is, shared by every copy of that value: empty until a context inserts or
/// fetches it.
final class Origin: Sendable {
    private let state: Mutex<(source: Database.Link.End?, isAmbiguous: Bool)> = Mutex((source: nil, isAmbiguous: false))

    /// Takes `source` as the property this is, and returns whether it was not yet known. A copy inserted under another id
    /// makes it ambiguous, as the original shares it.
    @discardableResult
    func adopt(_ source: Database.Link.End) -> Bool {
        state.withLock { (state: inout (source: Database.Link.End?, isAmbiguous: Bool)) -> Bool in
            guard let known: Database.Link.End = state.source else {
                state.source = source
                return true
            }
            if known != source { state.isAmbiguous = true }
            return false
        }
    }

    /// The property this is.
    /// - Throws: A ``DatabaseError`` when no context has inserted or fetched its value, or a copy of it has another id.
    var source: Database.Link.End {
        get throws {
            let (source, isAmbiguous): (Database.Link.End?, Bool) = state.withLock { (state: inout (source: Database.Link.End?, isAmbiguous: Bool)) -> (Database.Link.End?, Bool) in state }
            guard let source else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "The @Reference belongs to a value this app has not inserted or fetched. Insert the value first.")
            }
            guard !isAmbiguous else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "The @Reference belongs to a \(source.type) that was copied under another id. Fetch the value again.")
            }
            return source
        }
    }
}

/// What a context and the relationships of a value tell each other while the context encodes, decodes or names it.
///
/// A wrapper cannot see the value it is in, nor a `Codable` container the context, so the context leaves this where both
/// find it for the length of one synchronous call, as `withObservationTracking` learns what its closure reads.
final class Linking: @unchecked Sendable {
    @TaskLocal static var current: Linking?

    /// The value being inserted or read: its table and id.
    var source: (type: String, id: Database.Row.ID)?
    /// The relationships an autoclosure read.
    var read: [Origin] = []
    /// The links to make for values a new value was given when it was made.
    var links: [(Database.Context) throws -> Void] = []
    /// Whether the type decoded has a relationship.
    var hasReferences: Bool = false

    init(source: (type: String, id: Database.Row.ID)? = nil) {
        self.source = source
    }

    /// The relationship `property` reads, such as `book.author`.
    /// - Throws: What `property` throws, or a ``DatabaseError`` when it does not read exactly one relationship, or reads one of
    ///   a value no context knows.
    static func source<Value>(of property: () throws -> Value) throws -> Database.Link.End {
        let linking: Linking = Linking()
        _ = try $current.withValue(linking) { () throws -> Value in try property() }
        guard linking.read.count == 1 else {
            throw DatabaseError(code: SQLITE_MISUSE, message: linking.read.isEmpty
                ? "The \(Value.self) given is not a @Reference property of a value, such as book.author."
                : "The \(Value.self) given reads \(linking.read.count) @Reference properties. Name one, such as book.author.")
        }
        return try linking.read[0].source
    }
}

extension Database.Connection {
    /// The links at `end`, newest first: those from its property when it names one, otherwise those to its value. On a
    /// context's drafts, they are the links the context shows, its own drafts in place of the container's rows.
    ///
    ///     let link: Database.Link? = try drafts.links(at: source).first
    ///
    /// Each side is looked up by the value's id through an index, and the type and the property are tested on each link found.
    mutating func links(at end: Database.Link.End, from side: String) throws -> [Database.Link] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let queries: (own: String, saved: String, undrafted: String) = Database.Link.queries[side] else { preconditionFailure("A link has no \(side).") }
        // A database's own connection has no container, and a table not made yet holds none.
        let sources: [String] = !isDrafts ? [queries.own] : changed.contains(Database.Link.table) ? [queries.own, queries.undrafted] : [queries.saved]
        var links: [Database.Link] = []
        for sql: String in sources {
            guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { continue }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            var code: Int32 = sqlite3_bind_text(statement, 1, end.id, Int32(end.id.utf8.count), Self.transient)
            if code == SQLITE_OK { code = sqlite3_bind_text(statement, 2, end.type, Int32(end.type.utf8.count), Self.transient) }
            if code == SQLITE_OK, let property: String = end.property { code = sqlite3_bind_text(statement, 3, property, Int32(property.utf8.count), Self.transient) }
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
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
        }
        if links.count > 1 {
            // The id breaks a tie the same way on every device.
            links.sort { (left: Database.Link, right: Database.Link) -> Bool in
                left.added == right.added ? left.id > right.id : left.added > right.added
            }
        }
        return links
    }

    /// Keeps the links true to the values, in the transaction of a save, once every value has merged: each link of a value
    /// in `deleted` is deleted with it, and one in `added`, made by this save, whose value was deleted before it is dropped.
    ///
    /// A deletion that arrives from the server counts as one made here, so a link another device has not heard of yet goes
    /// too, and the deletions of links upload as any deletion does.
    mutating func settleLinks(deleted: [(table: String, id: Database.Row.ID)], added: [Database.Row.ID]) throws {
        let table: String = Database.Link.table
        guard try statement(ifTablesExist: #"SELECT 1 FROM main."\#(table)" LIMIT 0"#) != nil else { return }
        var ended: [String: Database.Link] = [:]
        for (type, id): (String, Database.Row.ID) in deleted where type != table {
            // An edit made here since keeps a value the server deleted.
            guard try fetch(id: id, in: type)?.value == nil else { continue }
            let end: Database.Link.End = Database.Link.End(type: type, id: id)
            for link: Database.Link in try links(at: end, from: "source") { ended[link.id] = link }
            for link: Database.Link in try links(at: end, from: "target") {
                ended[link.id] = link
                // An older link another device made to the same property would show in its place.
                guard link.isToOne else { continue }
                for other: Database.Link in try links(at: link.source, from: "source") where other.added < link.added { ended[other.id] = other }
            }
        }
        for id: Database.Row.ID in added {
            guard let link: Database.Link = try fetch(id: id, in: table)?.decode() else { continue }
            let isWhole: Bool = try [link.source, link.target].allSatisfy { (end: Database.Link.End) throws -> Bool in
                try end.keys.contains { (key: Database.Row.ID) throws -> Bool in try fetch(id: key, in: end.type)?.value != nil }
            }
            if !isWhole { ended[link.id] = link }
        }
        guard !ended.isEmpty else { return }
        let schema: Database.Schema = schema(for: Database.Link.self)
        try register(schema)
        for link: Database.Link in ended.values {
            guard let stored: Database.Row = try fetch(id: .string(link.id), in: table), let value: Data = stored.value else { continue }
            let deletion: Database.Row = Database.Row(id: stored.id, schema: nil, modified: Date(), ours: Database.Row.tombstone, base: value)
            try merge(deletion, over: stored, into: table, using: schema)
        }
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
        let source: Database.Link.End = try Linking.source(of: reference)
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> sending Target? in
            guard let target: Database.Link.End = try drafts.links(at: source, from: "source").first?.target else { return nil }
            for key: Database.Row.ID in target.keys {
                if let value: Target = try value(of: Target.self, key: key, drafts: &drafts), Database.Row.matches(value, id: key) { return value }
            }
            return nil
        }
    }

    /// Makes `reference` refer to `target`, in place of any value it refers to now, as a draft until ``save()``.
    ///
    ///     try context.insert(ann, into: book.author)
    ///
    /// `target` is inserted too when the context shows no value with its id. One it does show is left as it is, so an older
    /// copy never undoes a later edit: insert an edited value yourself. The value `reference` belongs to never changes.
    /// - Throws: As ``fetch(_:)`` does.
    public func insert<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, into reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        try requireOpen()
        try link(Linking.source(of: reference), to: target)
    }

    /// Makes `reference` refer to nothing, as a draft until ``save()``, if it refers to `target` now. Neither value is
    /// deleted.
    ///
    ///     try context.remove(ann, from: book.author)
    /// - Throws: As ``fetch(_:)`` does.
    public func remove<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, from reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        try requireOpen()
        let source: Database.Link.End = try Linking.source(of: reference)
        let links: [Database.Link] = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [Database.Link] in try drafts.links(at: source, from: "source") }
        guard links.first?.target == Database.Link.End(type: Database.tableName(for: Target.self), id: Database.Row.ID(key: target.id, of: Target.self)) else { return }
        // The older ones as well, which two devices can leave: one would show in its place.
        for link: Database.Link in links { delete(Database.Link.self, id: link.id) }
    }

    /// Links the property `source` to `target`, as ``insert(_:into:)`` does.
    func link<Target: Codable & Identifiable & SendableMetatype>(_ source: Database.Link.End, to target: Target) throws where Target.ID: Codable {
        let key: Database.Row.ID = Database.Row.ID(key: target.id, of: Target.self)
        let end: Database.Link.End = Database.Link.End(type: Database.tableName(for: Target.self), id: key)
        let (links, isShown): ([Database.Link], Bool) = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> ([Database.Link], Bool) in
            let draft: Database.Row? = drafts.changed.contains(end.type) ? try drafts.fetch(id: key, in: end.type) : nil
            let shown: Database.Row? = try draft ?? drafts.fetch(id: key, in: end.type, of: "container")
            return (try drafts.links(at: source, from: "source"), shown?.value != nil)
        }
        if !isShown { insert(target) }
        guard links.first?.target != end else { return }
        for link: Database.Link in links { delete(Database.Link.self, id: link.id) }
        insert(Database.Link(id: UUID().uuidString, source: source, target: end, added: Date(), isToOne: true))
    }
}
