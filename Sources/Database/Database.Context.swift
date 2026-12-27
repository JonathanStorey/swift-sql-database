#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Dispatch
public import Foundation
public import Observation
import Synchronization

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///     context.insert(note)
    ///     let read: Note? = context.fetch(Note.self, id: note.id)
    ///     try context.save()
    ///
    /// A context keeps its changes as drafts, rows of the same shape as the database's, one table per type, in a
    /// private database in memory, until ``save()`` merges them all into the container in one transaction. The
    /// container's last commit is read under them through its file, attached read-only to the drafts, so a context
    /// never writes the container before it saves and never waits on its writer to read, and one query reads both.
    ///
    /// An app's draft holds its value in `ours`, or ``Database/Row/tombstone`` for a deletion, and in `base` the
    /// container's value it was made from, read when the app first inserted or deleted that id here; nil when the
    /// container had none. A sync adapter receives the server's changes through a context of its own: each
    /// download, deletion, upload confirmation and refusal is written to the drafts as it arrives, with the
    /// server's `tag`, and the change token is kept beside them.
    ///
    ///     let inbox: Database.Context = Database.Context(database)
    ///     for record in page { try inbox.insert(json: record.json, id: record.id, tag: record.tag, type: record.type) }
    ///     inbox.insert(token: page.token)
    ///     try inbox.save()
    ///
    /// Keep the app's changes and the server's in separate contexts: both are kept by id, so a server's change to
    /// a record replaces an app's draft of it in the same context.
    ///
    /// Like `ModelContext`, a context made with ``init(_:)`` keeps its database alive, while the
    /// ``Database/mainContext`` does not: keep the database itself for as long as its main context is used.
    ///
    /// Every save that writes the database, from any context, a server's included, reaches the main context: on the main thread,
    /// its drafts merge with what was saved, as ``save()`` would merge them, and then its observers are told. The context is
    /// `Observable`, so a SwiftUI view that reads through it in its `body` shows the latest saved data with the app's own
    /// edits on top. An insert or delete alone tells no one, nor does another process's save.
    ///
    ///     @Environment(Database.Context.self) private var context
    ///
    ///     var body: some View {
    ///         let notes: [Note] = context.fetch(Note.self)
    ///         List(notes) { (note: Note) in Text(note.title) }
    ///     }
    ///
    /// Any other context's drafts hold still until it saves, which merges them, so background work is never changed midway,
    /// and it tells its observers nothing.
    public final class Context: Observable, Sendable {
        /// The database the context commits to.
        ///
        /// Unowned: a database owns its main context, so a strong reference back would be a cycle. A context made
        /// with ``init(_:)`` keeps its container alive through `owner` instead.
        unowned let container: Database
        /// The container, held strongly, for a context made with ``init(_:)``; nil for the main context.
        private let owner: Database?
        /// The changes waiting for ``save()``: rows of the same shape as the database's, one table per type, in a
        /// private database in memory, written the moment they arrive and read by ``Database/save(_:)``. The
        /// container's file is attached to it read-only, as `container`.
        ///
        /// An app's draft holds its value in `ours` and the container's value it was made from in `base`, with no
        /// `tag`. A server's change holds its version in `theirs`, nil for a deletion, with its `tag`, and any refusal
        /// in `failure`. The server's answer to an upload holds that ``Database/Row/upload``, with the new `tag` when
        /// it saved, a `failure` when it refused, and neither when the version it named was no longer live. A later
        /// change to a record replaces the earlier one.
        ///
        /// Its connection's `schemas` keep each type the app touched here, inferred once and never registered, so
        /// saving knows the type of each table of app drafts.
        let drafts: Database
        /// The change token waiting for ``save()``: nil for none waiting, `.some(nil)` to forget the saved one.
        let token: Mutex<Data??> = Mutex(nil)
        /// The observers of what is read through this context, told by ``update()``.
        let registrar: ObservationRegistrar = ObservationRegistrar()
        /// What the observers track, for its key path alone: all that is read here, as any of it may change in a save.
        var saved: Void { registrar.access(self, keyPath: \.saved) }

        /// A new, empty context for `container`, separate from its ``Database/mainContext``, as
        /// `ModelContext(container)` is: it keeps `container` alive for as long as the context lives.
        ///
        ///     let background: Database.Context = Database.Context(database)
        public convenience init(_ container: Database) {
            self.init(container, owner: container)
        }

        /// A context that `container` owns, its main one or its server's, so it does not keep `container` alive.
        convenience init(ownedBy container: Database) {
            self.init(container, owner: nil)
        }

        /// A context for `container`, holding it strongly through `owner` when the context is not its main one.
        private init(_ container: Database, owner: Database?) {
            self.container = container
            self.owner = owner
            do {
                drafts = try Database(path: ":memory:", readOnlyURI: "")
                try drafts.connection.withLock { (drafts: inout Connection) throws -> Void in
                    guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
                    drafts.isDrafts = true
                    drafts.assetsPath = container.assetsPath
                    // Drafts live only as long as the context, so they need no journal to roll back to: each write is
                    // one statement, and a save or rollback clears them whole. Only `main`: the container keeps its
                    // own. The rows a list fetch settles live in `temp`, kept in memory too.
                    sqlite3_exec(handle, "PRAGMA main.journal_mode=OFF; PRAGMA temp_store=MEMORY", nil, nil, nil)
                    // The container, read-only: each read sees its last commit, in a snapshot of the write-ahead log,
                    // so it never waits on the container's writer, and the drafts cannot write it by mistake. Every
                    // statement on the drafts names `main.`, `temp.` or `container.` for that reason.
                    let uri: String = container.readOnlyURI.replacingOccurrences(of: "'", with: "''")
                    let attached: Int32 = sqlite3_exec(handle, "ATTACH DATABASE '\(uri)' AS container", nil, nil, nil)
                    guard attached == SQLITE_OK else { throw DatabaseError(code: attached, handle: handle) }
                }
            } catch {
                preconditionFailure("A context could not open its drafts: \(error)")
            }
        }
    }

    /// The database's own context: the same context on every access, as `ModelContainer.mainContext` is.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// The database owns it, and it does not keep the database alive, so `try Database().mainContext` is a context
    /// whose database is already gone, and using it traps. Keep the database, as an app does for its whole launch;
    /// for a context that keeps its own database alive, such as in a test or background work, use
    /// ``Context/init(_:)``.
    public var mainContext: Context {
        main.withLock { (main: inout Context?) -> Context in
            if let main { return main }
            // Created on first use.
            let context: Context = Context(ownedBy: self)
            main = context
            return context
        }
    }
}

extension Database.Context {
    /// Throws ``DatabaseError/closed`` once the container is closed, checked before every operation that reads it.
    func requireOpen() throws {
        guard container.isOpen else { throw DatabaseError.closed }
    }

    /// What `body` reads, for the app or a view, which observes the context by it. An app cannot answer a failure to read, such as a
    /// closed database, a file SQLite cannot read, or a predicate it cannot run, so each traps, with its reason.
    func read<R>(_ body: () throws -> R) -> R {
        saved
        precondition(container.isOpen, "The database is closed.")
        do {
            return try body()
        } catch {
            preconditionFailure("A context could not read: \(error)")
        }
    }

    /// Throws unless `table` is safe to write between double quotes in SQL and is not one SQLite or this database
    /// reserves (`sqlite_…` and `_…`), for a name that comes from outside the app, such as from a server.
    func validate(_ table: String) throws {
        // Byte by byte, as this runs for every record a server sends.
        let bytes: String.UTF8View = table.utf8
        // "sqlite_" in any case: each letter matches itself or, with the 0x20 bit cleared, its capital.
        let reserved: Bool = bytes.count >= 7 && zip(bytes, "sqlite_".utf8).allSatisfy { (pair: (byte: UInt8, lower: UInt8)) -> Bool in
            pair.byte == pair.lower || (pair.lower >= 0x61 && pair.byte == pair.lower & ~0x20)
        }
        guard let first: UInt8 = bytes.first, first != 0x5F, !reserved, !bytes.contains(0x22), !bytes.contains(0) else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\"\(table)\" is not a valid table name.")
        }
    }

    // MARK: Saving

    /// Whether anything waits in the context for ``save()``, as `ModelContext.hasChanges` is.
    ///
    ///     if context.hasChanges { try context.save() }
    ///
    /// Every insert or delete counts until ``save()`` or ``rollback()``, even one that leaves the value as it was, and a
    /// save that throws keeps them all. While another thread saves this context, this waits for it.
    public var hasChanges: Bool {
        saved
        return drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in
            !drafts.changed.isEmpty || token.withLock { (token: inout Data??) -> Bool in token != nil }
        }
    }

    /// Merges every draft and token waiting in the context into its container in one transaction, then clears them.
    /// Saving a context with nothing waiting does nothing.
    ///
    ///     try context.save()
    ///
    /// An app's draft is merged over the container's row from its `base`, the draft winning each conflict, so an edit
    /// made here and a change that reached the container since, such as a download, both survive; a draft that
    /// changes nothing writes nothing. Its type is registered on the container first. The server's changes merge as
    /// ``Database/save(_:)`` describes. What was written then merges into the main context's drafts, and its views update.
    ///
    /// The save is all or nothing: if any draft fails, nothing is written, the error is thrown, and every draft still
    /// waits, so the caller can retry or drop the context. An app's draft whose merge fails, such as a deletion here
    /// of a value changed since, is stamped with the ``Database/Failure``, for the app to resolve by inserting or
    /// deleting again.
    public func save() throws {
        try requireOpen()
        let isWaiting: Bool = hasChanges
        let isWritten: Bool = try container.save(self)
        // One not made yet has no drafts to merge, and no one to tell.
        guard let main: Database.Context = container.main.withLock({ (main: inout Database.Context?) -> Database.Context? in main }) else { return }
        guard isWritten || (isWaiting && main === self) else { return }
        // Its own save, at once, so a `withAnimation` around it applies. Any other waits for the main thread to finish what
        // it is doing, so no draft changes between two lines of the code that edits it.
        if main === self, Thread.isMainThread { return update() }
        // The database may be gone by then, and is not kept for this, but its main context needs it until done.
        DispatchQueue.main.async { [weak container] in
            guard let container else { return }
            withExtendedLifetime(container) { container.mainContext.update() }
        }
    }

    /// Drops every draft and token waiting in the context, as `ModelContext.rollback()` does: what a sync adapter
    /// calls when a batch fails partway, so the context can take the next one.
    ///
    /// The drafts are in memory, so this works on a closed database too.
    public func rollback() {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            drafts.removeAll()
            token.withLock { (token: inout Data??) -> Void in token = nil }
        }
    }

    // MARK: Following saves

    /// Merges the container's last commit into every draft, keeping the app's edits, and tells the observers: what every
    /// save does to the main context, on the main thread.
    func update() {
        // A draft that cannot be read or merged now stays as it was, and its own save throws the reason.
        try? refresh()
        registrar.withMutation(of: self, keyPath: \.saved) {}
    }

    /// Brings every draft in the context up to date with the container's last commit, keeping the app's edits: every
    /// field the app changed keeps its value, every other field takes the saved one, and the draft is made from the
    /// saved value from then on. Nothing is written to the container, and this never waits on a save of another context.
    ///
    /// The rules are those of ``save()``. Where both changed the same field, the app's change wins. An edit of a value
    /// deleted since stays, and saving restores the value. A deletion of a value edited since stays too, stamped with
    /// the ``Database/Failure`` that ``failures(of:)`` lists, rather than thrown. A draft that no longer changes
    /// anything is dropped.
    /// - Throws: A database error, or an error decoding a version being merged. No draft is changed then.
    func refresh() throws {
        try requireOpen()
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            let changed: Set<String> = drafts.changed
            guard !changed.isEmpty else { return }
            // Every merge is made before any draft is written, so an error leaves them all as they were: the drafts keep
            // no journal to roll back to.
            var rebased: [(table: String, draft: Database.Row, result: Database.Row?)] = []
            // One snapshot, so every draft is made from the same commit.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                for schema: Database.Schema in drafts.schemas.values where changed.contains(schema.table) {
                    var found: [Database.Row] = []
                    // Only the app's: the server's changes are left as they arrived.
                    try drafts.forEachRow(in: schema.table, where: Database.Connection.localDraft) { (draft: Database.Row) -> Void in found.append(draft) }
                    for draft: Database.Row in found {
                        let stored: Database.Row? = try drafts.fetch(id: draft.id, in: schema.table, of: "container")?.resolved(using: schema)
                        rebased.append((table: schema.table, draft: draft, result: try draft.rebased(onto: stored, using: schema)))
                    }
                }
            }
            for (table, draft, result): (String, Database.Row, Database.Row?) in rebased where result != draft {
                if let result { try drafts.insert(result, into: table) } else { try drafts.remove(id: draft.id, from: table) }
            }
            // A table left empty holds no draft, so the context has no changes there.
            for table: String in Set(rebased.map(\.table)) where try !drafts.hasRow(in: table) { drafts.changed.remove(table) }
        }
    }

    // MARK: The app's changes

    /// Keeps `value` as a draft, to merge into the container on ``save()``, replacing any draft with its id.
    ///
    ///     context.insert(note)
    ///
    /// The first insert or delete of an id here reads the container's value for it and keeps it as the draft's
    /// `base`, so saving knows what the app changed. That read only reads, from the container's last commit through
    /// its file attached read-only, so it never writes and never waits on a sync's transaction on another thread; a
    /// merge the server left waiting there is settled in memory first, so the draft starts from what ``fetch(_:id:)``
    /// shows. Later inserts change only the draft's value. Over a failure a save stamped on the draft, an insert is
    /// the app's answer to it: the draft is made from the container's value again, so the app's choice saves.
    ///
    /// Inserting a value deleted here makes it anew, as if the deletion had been saved first: its relationships end, by the
    /// ``DeleteRule`` of each. What the app inserted or related after the deletion stays. To take a deletion back instead, use ``rollback()``.
    ///
    /// A value fetched before the first insert carries no revision. Inserting it replaces all its
    /// encoded fields, including changes another context committed between that fetch and insert.
    ///
    /// It never throws, as SwiftData's does not: it writes only the drafts, in memory. A value or id that cannot
    /// encode, a type with no schema, or a closed or failing container is a programmer error and traps.
    public func insert<T: Codable & Identifiable>(_ value: T) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        let schema: Database.Schema = drafts.connection.withLock { (drafts: inout Database.Connection) -> Database.Schema in drafts.draftSchema(for: T.self) }
        let (id, ours): Encoded = encode(value, using: schema)
        insert(ours: ours, id: id, as: T.self)
    }

    /// Keeps each of `values` as a draft, in order, as ``insert(_:)`` keeps one, but faster: they are written together.
    ///
    ///     context.insert(notes)
    public func insert<T: Codable & Identifiable>(_ values: [T]) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        guard !values.isEmpty else { return }
        let schema: Database.Schema = drafts.connection.withLock { (drafts: inout Database.Connection) -> Database.Schema in drafts.draftSchema(for: T.self) }
        // Encoded first, as a value's own `encode(to:)` may use the context.
        let encoded: [Encoded] = values.map { (value: T) -> Encoded in encode(value, using: schema) }
        do {
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
                // One transaction for all they read and write. Nothing throws once it writes, as `snapshot(_:)` asks.
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                    for (id, ours): Encoded in encoded { Self.insert(ours: ours, id: id, as: T.self, drafts: &drafts) }
                }
            }
        } catch {
            preconditionFailure("A context could not keep drafts: \(error)")
        }
    }

    /// A value as its draft keeps it: its id and its JSONB.
    typealias Encoded = (id: Database.Row.ID, ours: Data)

    /// `value`, of the type of `schema`, as its draft keeps it.
    func encode<T: Codable & Identifiable>(_ value: T, using schema: Database.Schema) -> Encoded where T.ID: Encodable {
        let id: Database.Row.ID = Database.Row.ID(key: value.id, of: T.self)
        do {
            guard !schema.relationships.isEmpty else { return (id: id, ours: try JSONBEncoder(assets: schema.assets).encode(value)) }
            // Encoding tells each relationship which value it belongs to.
            let scope: Database.Relationship.Scope = Database.Relationship.Scope(value: (type: schema.table, id: id.text, relationships: schema.relationships))
            let ours: Data = try Database.Relationship.Scope.$current.withValue(scope) { () throws -> Data in try JSONBEncoder(assets: schema.assets).encode(value) }
            return (id: id, ours: ours)
        } catch {
            preconditionFailure("A \(T.self) cannot be stored: \(error)")
        }
    }

    /// Keeps the deletion of the value of `type` with `id` as a draft, a ``Database/Row/tombstone``, to merge into the
    /// container on ``save()``, as ``insert(_:)`` keeps a value.
    ///
    ///     context.delete(Note.self, id: note.id)
    ///
    /// The save ends the value's relationships too, and deletes what the ``DeleteRule`` of each says.
    ///
    /// Deleting what the container does not have saves as nothing, as does deleting a value inserted here and never
    /// saved. It never throws, as ``insert(_:)`` does not, and traps as it does.
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
        insert(ours: Database.Row.tombstone, id: key, as: type)
    }

    /// The value of `type` with `id` as the app sees it through this context: its draft when it has one, otherwise
    /// the container's, or nil when absent, deleted, undecodable, or decoded with a different ID.
    ///
    ///     let note: Note? = context.fetch(Note.self, id: id)
    ///
    /// The container's row is read as ``insert(_:)`` reads it, from its last commit without waiting or writing, and
    /// settled as `type` in memory.
    ///
    /// Fetching never checks out a record. Once inserted or deleted, that ID shows only its draft
    /// until save or rollback. Other IDs continue to follow the container's latest commit.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps. So does a closed database, or a file
    /// that cannot be read, as they do for ``insert(_:)``.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) -> T? where T.ID: Encodable {
        read { () throws -> T? in
            let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
            let decoded: T? = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in try value(of: type, key: key, drafts: &drafts) }
            // A mismatched server envelope must never return another ID.
            return decoded?.id == id ? decoded : nil
        }
    }

    /// The value of `type` with `key`, its relationships told which value they belong to: the one read behind
    /// ``fetch(_:id:)`` and ``fetch(_:)``, whose callers check its id.
    func value<T: Codable>(of type: T.Type, key: Database.Row.ID, drafts: inout Database.Connection) throws -> sending T? {
        let schema: Database.Schema = drafts.draftSchema(for: type)
        // Only committed rows can have a pending server merge. Settle a copy without taking
        // the writer lock or checking the result out as an edit.
        let draft: Database.Row? = drafts.changed.contains(schema.table) ? try drafts.fetch(id: key, in: schema.table) : nil
        guard let row: Database.Row = try draft ?? drafts.fetch(id: key, in: schema.table, of: "container") else { return nil }
        guard !schema.relationships.isEmpty else {
            // Decoded here from the row's bytes alone, so nothing else holds it, though the compiler counts it with `type`.
            nonisolated(unsafe) let value: T? = draft == nil ? row.read(type, using: schema) : try? row.decode(type, assets: schema.assets)
            return value
        }
        // Decoded here from the row's bytes alone, so nothing else holds it, which the compiler cannot see through a closure.
        nonisolated(unsafe) let value: T? = Database.Relationship.Scope.$current.withValue(Database.Relationship.Scope(value: (type: schema.table, id: key.text, relationships: schema.relationships), isDecoding: true)) { () -> T? in
            draft == nil ? row.read(type, using: schema) : try? row.decode(type, assets: schema.assets)
        }
        return value
    }

    /// Why the value of `type` with `id` is stuck, as the app sees it through this context, or nil when it is not: the
    /// failure a save stamped on its draft, otherwise the container's, such as ``Database/Failure/deletedOnServer``
    /// after the server deleted a value edited here, or a refusal of its upload.
    ///
    ///     if let failure: Database.Failure = context.failure(of: Note.self, id: note.id) { /* show it beside the note */ }
    ///
    /// The app resolves one by inserting or deleting the value again, which saves its choice. The container's row is
    /// read as ``fetch(_:id:)`` reads it, from its last commit, with a merge the server left waiting settled in
    /// memory, so a merge that would fail shows its failure before anything saves it.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps. So does a closed database, or a file
    /// that cannot be read, as they do for ``insert(_:)``.
    public func failure<T: Codable & Identifiable>(of type: T.Type, id: T.ID) -> Database.Failure? where T.ID: Encodable {
        read { () throws -> Database.Failure? in
            let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Database.Failure? in
                let schema: Database.Schema = drafts.draftSchema(for: type)
                if drafts.changed.contains(schema.table), let failure: Database.Failure = try drafts.fetch(id: key, in: schema.table)?.failure {
                    return failure
                }
                return try drafts.fetch(id: key, in: schema.table, of: "container")?.resolve(as: type, using: schema).row.failure
            }
        }
    }

    /// Why each stuck value of `type` is stuck, keyed by its id, as ``failure(of:id:)`` tells of one: empty when none is.
    ///
    ///     for (id, failure): (Note.ID, Database.Failure) in context.failures(of: Note.self) { /* list it */ }
    ///
    /// After ``save()`` throws a ``Database/Failure``, this names the draft that failed. It also holds what is stuck in
    /// the container, such as a refused upload. A value with an id that is not a `T.ID`, as only a server can send, is
    /// left out, since no fetch could name it.
    ///
    /// It reads the container's last commit, without waiting on a save, and decodes every value of `type`, as only the type
    /// tells what its own `init(from:)` refuses. So call it to show what is stuck rather than beside every value.
    ///
    /// It traps as ``failure(of:id:)`` does.
    public func failures<T: Codable & Identifiable>(of type: T.Type) -> [T.ID: Database.Failure] where T.ID: Codable {
        read { () throws -> [T.ID: Database.Failure] in
            let found: [Database.Row.ID: Database.Failure] = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [Database.Row.ID: Database.Failure] in
                // One snapshot, so every failure is from the same commit.
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Database.Row.ID: Database.Failure] in
                    let schema: Database.Schema = drafts.draftSchema(for: type)
                    var found: [Database.Row.ID: Database.Failure] = [:]
                    try drafts.forEachRow(in: schema.table, of: "container") { (row: Database.Row) -> Void in
                        if let failure: Database.Failure = row.resolve(as: type, using: schema).row.failure { found[row.id] = failure }
                    }
                    // Read last, as a draft's failure is the one the app sees.
                    try drafts.forEachRow(in: schema.table, where: "failure IS NOT NULL") { (draft: Database.Row) -> Void in
                        if let failure: Database.Failure = draft.failure { found[draft.id] = failure }
                    }
                    return found
                }
            }
            var failures: [T.ID: Database.Failure] = [:]
            for (key, failure): (Database.Row.ID, Database.Failure) in found {
                guard let id: T.ID = try? JSONBDecoder().decode(T.ID.self, from: JSONBEncoder().encode(key)) else { continue }
                failures[id] = failure
            }
            return failures
        }
    }

    /// The values of `type` the app sees through this context, those `predicate` selects or all, sorted by `sort`,
    /// at most `limit`: each draft's value where it has one, otherwise the container's, as ``fetch(_:id:)`` reads one.
    /// A deletion, or a value that does not decode, is never returned.
    ///
    ///     let firstPage: [Note] = context.fetch(Note.self, where: #Predicate { $0.rank > 2 }, sortedBy: [SortDescriptor(\.title)], limit: 50)
    ///
    /// The database filters and sorts drafts together with the last commit. Unreadable rows
    /// are skipped and do not consume the limit. Values that sort the same come in the order
    /// the database keeps their ids: numbers by value, a `UUID` by its bytes, other text by its UTF-8 bytes, which is not
    /// always `String`'s order for text beyond ASCII; without `sort`, in no set order. The container is read in one snapshot, through its file attached
    /// read-only, so the query never waits on its writer, as ``fetch(_:id:)`` does not.
    ///
    /// Lists and counts reuse pending server merges in memory until the container commits. Drafts take priority.
    ///
    /// `predicate` can read through a relationship, as `$0.author?.name == "Ann"` or `$0.tags.contains(fiction)`, where it finds
    /// what ``fetch(_:)`` of the relationship shows. A value compared with one there is compared by its id alone. What it tests of the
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
    /// It traps as ``fetch(_:id:)`` does. It also traps, with the reason, when the database cannot run `predicate` or a descriptor
    /// of `sort` exactly as Swift does, such as one that reads a computed property or sorts by an enum, or when `limit` is
    /// negative. Those are programmer errors, so the first run of the fetch shows them, not a list that is quietly wrong.
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<Fields<T>>? = nil, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Translation in { (isPage: Bool) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document, isPage: isPage) } }, sortedBy: sort, limit: limit)
    }

    /// As ``fetch(_:where:sortedBy:limit:)``, for a predicate of Foundation's own, such as `#Predicate<Note> { … }`, whose type is not
    /// isolated to an actor.
    @_disfavoredOverload
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil
    ) -> [T] where T.ID: Encodable {
        fetch(type, where: predicate.map { (predicate: Predicate<T>) -> Translation in { (isPage: Bool) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document, isPage: isPage) } }, sortedBy: sort, limit: limit)
    }

    /// A predicate as SQL, for a query that is sorted and limited or not.
    private typealias Translation = (_ isPage: Bool) throws -> PredicateSQL

    private func fetch<T: Codable & Identifiable>(_ type: T.Type, where predicate: Translation?, sortedBy sort: [SortDescriptor<T>], limit: Int?) -> [T] where T.ID: Encodable {
        read { () throws -> [T] in
            // SQLite reads a negative limit as none, where `prefix(_:)` traps: neither is what a caller meant.
            if let limit, limit < 0 {
                throw DatabaseError(code: SQLITE_MISUSE, message: "A fetch of \(T.self) asked for a negative limit, \(limit).")
            }
            let isPage: Bool = !sort.isEmpty && limit != nil
            // Translated before the drafts' lock, so a predicate SQLite cannot run throws without waiting.
            let condition: PredicateSQL? = try predicate?(isPage)
            let order: [String] = try sort.map { (descriptor: SortDescriptor<T>) throws -> String in
                guard let term: String = descriptor.sql(on: Database.Connection.document) else {
                    throw DatabaseError(code: SQLITE_MISUSE, message: "A SortDescriptor<\(T.self)> sorts by a value the database cannot order as Swift does, such as a computed property or an enum.")
                }
                return term
            }
            // The index this shape reads through: the values it tests for equality, then its sort and the id that breaks
            // its ties, so SQLite reads the page in order and stops at its limit, or without a sort the first value it
            // orders. Asked for on the second fetch of the shape and built by the next commit, before the drafts' lock, as the container's
            // lock is never taken under it.
            var columns: [String] = condition?.equalities ?? []
            if !order.isEmpty {
                columns += Database.indexColumns(sortedBy: order)
            } else if let ordering: String = condition?.orderings.first {
                columns.append(ordering)
            }
            let table: String = Database.tableName(for: type)
            for columns: [String] in [columns] + (isPage ? [] : condition?.alternatives ?? []) { container.index(columns, on: table) }
            for (related, columns): (any Codable.Type, [String]) in condition?.related ?? [] { container.index(columns, on: Database.tableName(for: related)) }
            let (values, isFar): ([T], Bool) = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> ([T], Bool) in
                // One snapshot of the container for server merges and the query, so both read the same commit.
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> ([T], Bool) in
                    let schema: Database.Schema = try update(type, drafts: &drafts)
                    for (related, _): (any Codable.Type, [String]) in condition?.related ?? [] { _ = try update(related, drafts: &drafts) }
                    let scope: Database.Relationship.Scope? = schema.relationships.isEmpty ? nil : Database.Relationship.Scope(value: (type: schema.table, id: "", relationships: schema.relationships), isDecoding: true)
                    // Nothing else holds the values, as in `value(of:key:drafts:)`.
                    nonisolated(unsafe) var values: [T] = []
                    let isFar: Bool = try Database.Relationship.Scope.$current.withValue(scope) { () throws -> Bool in
                        try drafts.forEachValue(of: type, in: schema.table, where: condition, orderedBy: order, limit: limit) { (_: Database.Row.ID, value: T) -> Void in values.append(value) }
                    }
                    return (values, isFar)
                }
            }
            if isFar { for columns: [String] in condition?.alternatives ?? [] { container.index(columns, on: table) } }
            return values
        }
    }

    /// Counts matching values without decoding them. Unreadable ones count,
    /// so this can exceed the number of values returned by an unlimited fetch.
    ///
    ///     let open: Int = context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
    ///
    /// The second count of a shape in a launch asks for the index it reads through, as a list fetch does: the values it
    /// tests for equality, then the first value it orders. A list fetch's index that begins with those serves it.
    ///
    /// It traps as ``fetch(_:where:sortedBy:limit:)`` does.
    public func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<Fields<T>>? = nil) -> Int where T.ID: Encodable {
        fetchCount(type, where: predicate.map { (predicate: Predicate<Fields<T>>) -> Translation in { (_: Bool) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document) } })
    }

    /// As ``fetchCount(_:where:)``, for a predicate of Foundation's own, such as `#Predicate<Note> { … }`, whose type is not isolated to
    /// an actor.
    @_disfavoredOverload
    public func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>?) -> Int where T.ID: Encodable {
        fetchCount(type, where: predicate.map { (predicate: Predicate<T>) -> Translation in { (_: Bool) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document) } })
    }

    private func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Translation?) -> Int where T.ID: Encodable {
        read { () throws -> Int in
            // As in `fetch(_:where:sortedBy:limit:)`.
            let condition: PredicateSQL? = try predicate?(false)
            let table: String = Database.tableName(for: type)
            for columns: [String] in [(condition?.equalities ?? []) + (condition?.orderings.prefix(1) ?? [])] + (condition?.alternatives ?? []) { container.index(columns, on: table) }
            for (related, columns): (any Codable.Type, [String]) in condition?.related ?? [] { container.index(columns, on: Database.tableName(for: related)) }
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                    for (related, _): (any Codable.Type, [String]) in condition?.related ?? [] { _ = try update(related, drafts: &drafts) }
                    return try drafts.count(in: update(type, drafts: &drafts).table, where: condition)
                }
            }
        }
    }

    /// The schema of `type`, with the container's rows waiting to merge settled for a list fetch, again only when the
    /// container committed since: the drafts are read by the query itself, so they never call for settling.
    func update<T: Codable>(_ type: T.Type, drafts: inout Database.Connection) throws -> Database.Schema {
        let schema: Database.Schema = drafts.draftSchema(for: type)
        let table: String = schema.table
        let version: Int64 = try drafts.dataVersion(of: "container")
        if drafts.checked[table] != version {
            try drafts.settle(schema)
            drafts.checked[table] = version
            drafts.built[table] = nil
        }
        return schema
    }

    /// Keeps `ours`, a value of `type` or a ``Database/Row/tombstone``, as the draft for `id`: the one write behind
    /// ``insert(_:)`` and ``delete(_:id:)``. The first touch of `id` keeps the container's value as `base`.
    private func insert<T: Codable>(ours: Data, id: Database.Row.ID, as type: T.Type) {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in Self.insert(ours: ours, id: id, as: type, drafts: &drafts) }
    }

    /// As ``insert(ours:id:as:)``, for a caller that holds the drafts already. A deletion that follows from another happened with it,
    /// at `order`.
    static func insert<T: Codable>(ours: Data, id: Database.Row.ID, as type: T.Type, at order: Int? = nil, drafts: inout Database.Connection) {
        // As in `fetch(_:id:)`.
        insert(ours: ours, id: id, using: drafts.draftSchema(for: type), at: order, drafts: &drafts)
    }

    /// As ``insert(ours:id:as:at:drafts:)``, for the type of `schema`.
    static func insert(ours: Data, id: Database.Row.ID, using schema: Database.Schema, at order: Int? = nil, drafts: inout Database.Connection) {
        do {
            let now: Date = Date()
            let change: Database.History.Change? = drafts.history.record(isDeletion: ours == Database.Row.tombstone, of: id, in: schema.table, at: order)
            // A draft already kept: only its value changes, in one statement. A table with no drafts holds none.
            if drafts.changed.contains(schema.table), try drafts.update(ours: ours, modified: now, id: id, in: schema.table) {
                // Deleted here and not saved since. A deletion a save refused is made afresh below, as the insert is the app's answer
                // to keep the value.
                if let change, change.isDeletion, ours != Database.Row.tombstone, schema.table != Database.Relationship.table {
                    try endRelationships(of: Database.Relationship.End(type: schema.table, id: id.text), as: schema.relationships, deletedAt: change.order, drafts: &drafts)
                }
                return
            }
            // Capture resolved bytes, including any fields the app's decoder did not consume.
            let stored: Database.Row? = try drafts.fetch(id: id, in: schema.table, of: "container")?.resolved(using: schema)
            let draft: Database.Row = Database.Row(id: id, schema: stored?.value == nil ? nil : stored?.schema, modified: now, ours: ours, base: stored?.value)
            try drafts.insert(draft, into: schema.table)
        } catch {
            // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
            // failing database, or running out of memory, fails them.
            preconditionFailure("A context could not keep a draft: \(error)")
        }
    }

    // MARK: Receiving from a server

    /// Receives the server's version of the record with `id` in `type`'s table, as JSON, with the server's `tag`,
    /// such as an ETag or `CKRecord` system fields, sent back with the next upload. It is written to the drafts now,
    /// as JSONB converted without a type so no field is dropped, in `theirs`. On save it merges with any edit made
    /// here, now if its type is registered, otherwise once it is.
    ///
    ///     try context.insert(json: text, id: .string(recordName), tag: systemFields, type: "Person")
    ///
    /// `type` is a type's name as ``Database/tableName(for:)`` writes it, and `id` the value's id as JSON, the form
    /// rows keep: `.number("42")` for an `Int`, `.string(…)` for a `UUID`.
    /// - Throws: `DecodingError` when `json` is not JSON, or a ``DatabaseError`` for a table name that is empty,
    ///   holds a double quote, or begins with `sqlite_` or `_`.
    func insert(json: String, id: Database.Row.ID, tag: Data, type: String) throws {
        try insert(theirs: try JSONBEncoder().encode(parsing: json), id: id, tag: tag, type: type)
    }

    /// As ``insert(json:id:tag:type:)`` for JSONB, or for nil as ``delete(id:tag:type:)``.
    func insert(theirs: Data?, id: Database.Row.ID, tag: Data, type: String, assets: [String: URL] = [:]) throws {
        try requireOpen()
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), theirs: theirs, tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            try drafts.insert(draft, into: type)
            // Those of a version this one replaces go with it.
            if !assets.isEmpty || drafts.received[type] != nil { drafts.received[type, default: [:]][id] = assets.isEmpty ? nil : assets }
        }
    }

    /// Receives a version of the record with `id` that cannot be read, for `failure`. On save the row keeps its value, stamped,
    /// and uploads nothing until the server sends another version or the app saves the value again, over this one.
    func insert(failure: Database.Failure, id: Database.Row.ID, tag: Data, type: String) throws {
        try requireOpen()
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), failure: failure, theirs: Database.Row.unreadable, tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's deletion of the record with `id` in `type`'s table, with the server's `tag`. On save a
    /// row with no edit here, or one deleted here too, is removed, and an edit made here merges against the deletion,
    /// which stamps ``Database/Failure/deletedOnServer`` so the app can restore it or let it go.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func delete(id: Database.Row.ID, tag: Data, type: String) throws {
        try insert(theirs: nil, id: id, tag: tag, type: type)
    }

    /// Receives the server's answer that it saved `row`'s upload, as ``fetchPending(type:limit:)`` handed it out,
    /// as the version `tag` names. On save the row is in sync, unless the app changed it again while the upload ran:
    /// that change was made from what was sent, so it waits to upload with nothing to merge. A server version that
    /// arrived while the upload was in flight came after what was sent, so it merges with that change from what was
    /// sent.
    ///
    /// An answer to an upload no longer in flight, such as the answer to a send repeated after a lost one, was
    /// already received, and changes nothing.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(uploaded row: Database.Row, tag: Data, type: String) throws {
        try answer(row, tag: tag, type: type)
    }

    /// Receives the server's refusal of `row`'s upload, as ``fetchPending(type:limit:)`` handed it out, as `failure`.
    /// On save the stored row is stamped, so it stops uploading until the app resolves it, unless the app changed it
    /// since it was sent: that change was not refused, and uploads next. A missing row is left alone.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(failure: Database.Failure, uploaded row: Database.Row, type: String) throws {
        try answer(row, failure: failure, type: type)
    }

    /// Receives the server's answer that it did not save `row`'s upload, as ``fetchPending(type:limit:)`` handed it
    /// out, because the version the upload named is no longer its live one. On save the upload is no longer in
    /// flight: a server version that arrived meanwhile merges with the change now, and otherwise the next pull
    /// brings the version to merge with, before the change uploads again.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(conflicted row: Database.Row, type: String) throws {
        try answer(row, type: type)
    }

    /// Keeps the server's answer to `row`'s upload as a draft holding the upload: saved under `tag`, refused with
    /// `failure`, or neither for a conflict. It replaces any change to the record already waiting in this context,
    /// so save a page of downloads before receiving answers in the same context.
    private func answer(_ row: Database.Row, tag: Data? = nil, failure: Database.Failure? = nil, type: String) throws {
        try requireOpen()
        try validate(type)
        guard let upload: Database.Row.Upload = row.upload else {
            preconditionFailure("Answer an upload that fetchPending(type:limit:) handed out.")
        }
        let draft: Database.Row = Database.Row(id: row.id, schema: nil, modified: Date(), failure: failure, tag: tag, upload: upload)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives `token`, the server's bookmark in its feed of changes, or its loss when nil, as when CloudKit answers
    /// `changeTokenExpired`. On save it is kept in the same transaction as the changes it ends. On a closed database
    /// it waits until the save throws.
    func insert(token: Data?) {
        // `.some`, so a nil token is kept as a forgetting rather than as nothing waiting.
        self.token.withLock { (waiting: inout Data??) -> Void in waiting = .some(token) }
    }
}
