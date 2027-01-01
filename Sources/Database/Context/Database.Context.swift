#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
public import Observation
import Synchronization
import Versioning

extension Database {
    /// An in-memory workspace where you read and change the values of a database.
    ///
    ///     let context: Database.Context = database.mainContext
    ///     context.insert(note)
    ///     let notes: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.title)])
    ///     try await context.save()
    ///
    /// Changes are kept in memory as drafts until you save, and everything you fetch from the context includes them. A save writes all
    /// of the drafts, or none if something fails. To discard them, call ``rollback()``.
    ///
    /// ## Use a context in views
    ///
    /// Put the ``Database/mainContext`` in the environment of your views. A context is `Observable`, so a view that reads through it in
    /// its `body` updates when something it read changes, including unsaved edits and changes from other contexts or a server:
    ///
    ///     @Environment(Database.Context.self) private var context
    ///
    ///     var body: some View {
    ///         List(context.fetch(Note.self)) { (note: Note) in Text(note.title) }
    ///     }
    ///
    /// When another context saves, the main context merges what was saved into its own drafts.
    ///
    /// ## Use a context for separate work
    ///
    /// Create another context for work with its own set of changes, such as a background import or a sheet that the user can cancel:
    ///
    ///     let background: Database.Context = Database.Context(database)
    ///
    /// Its drafts are private until it saves. A context that you create keeps its database open. The main context doesn't, so keep a
    /// reference to the ``Database`` itself.
    ///
    /// ## Handle errors
    ///
    /// Only ``save(isolation:)`` and ``sync()`` can throw. A mistake in code, such as a predicate that the database can't run, stops
    /// the app with an explanation.
    public final class Context: Observable, Sendable {
        /// The database that the context belongs to.
        ///
        /// Use it to create another context where you only have this one, such as in a view:
        ///
        ///     .sheet(isPresented: $isAdding) { NoteSheet(database: context.container) }
        public var container: Database {
            // Unowned, as a database owns its main context. A context made with `init(_:)` keeps it alive through `owner`.
            precondition(!isOutliving.load(ordering: .acquiring), "The database of this mainContext is gone. Keep the Database for as long as its mainContext is used, such as in a property of the app.")
            return unowned
        }
        private unowned let unowned: Database
        /// Whether the database is gone, which it says as it goes.
        let isOutliving: Atomic<Bool> = Atomic(false)
        /// The container, held strongly, for a context made with ``init(_:)``; nil for the main context.
        private let owner: Database?
        /// The changes waiting for ``save(isolation:)``: rows of the same shape as the database's, one table per type, in a
        /// private database in memory, written the moment they arrive and read by ``Database/save(_:)``. The
        /// container's file is attached to it read-only, as `container`.
        ///
        /// A draft holds its value in `ours` and the container's value it was made from in `base`. Its connection's `types`
        /// keep each type the app used here, learned once, under the one lock that guards the drafts.
        let drafts: Database
        /// What others saved that this context's readers are not told of yet: see ``Context/hear(_:)``.
        let unheard: Mutex<Database.Changes> = Mutex(Database.Changes())
        /// The observers of what is read through this context, told by ``Context/notify(_:)``.
        let registrar: ObservationRegistrar = ObservationRegistrar()
        /// What the observers track, for its key path alone: all that is read here, for a change too large to name.
        var saved: Void {
            // Before it reads, so a change that does not see this yet is one it sees.
            if !isShown.load(ordering: .sequentiallyConsistent), Self.isMainThread { isShown.store(true, ordering: .sequentiallyConsistent) }
            registrar.access(self, keyPath: \.saved)
        }
        /// Whether the main thread read anything here, as a view does: see ``Context/isReadMeanwhile``.
        let isShown: Atomic<Bool> = Atomic(false)
        /// Whether this runs on the main thread, or may: on Linux the main queue can run on any.
        private static var isMainThread: Bool {
            #if canImport(Darwin)
            Thread.isMainThread
            #else
            true
            #endif
        }
        /// As ``saved``, what a count of all track: how many values and relationships there are, whatever an edit makes of one.
        var count: Void { registrar.access(self, keyPath: \.count) }

        /// Creates a context with its own drafts.
        ///
        ///     let background: Database.Context = Database.Context(database)
        ///
        /// The context keeps the database open for as long as the context exists.
        ///
        /// - Parameter container: The database to read from and save to.
        public convenience init(_ container: Database) {
            self.init(container, owner: container)
        }

        /// A context that `container` owns, its main one, so it does not keep `container` alive.
        convenience init(ownedBy container: Database) {
            self.init(container, owner: nil)
        }

        /// A context for `container`, holding it strongly through `owner` when the context is not its main one.
        private init(_ container: Database, owner: Database?) {
            unowned = container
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
            container.contexts.withLock { (contexts: inout [@Sendable () -> Database.Context?]) -> Void in
                contexts.removeAll { (context: @Sendable () -> Database.Context?) -> Bool in context() == nil }
                contexts.append { [weak self] () -> Database.Context? in self }
            }
        }
    }

    /// The context for your app's views.
    ///
    ///     NoteList().environment(database.mainContext)
    ///
    /// This is the same context each time. It doesn't keep the database open, so keep a reference to the database for as long as you
    /// use its main context. For background work or tests, create a context with ``Context/init(_:)``.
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

    // MARK: Saving

    /// Whether the context has unsaved changes.
    ///
    ///     Button("Save") { context.save() }.disabled(!context.hasChanges)
    ///
    /// An edit that restores the saved value doesn't count as a change.
    public var hasChanges: Bool {
        saved
        registrar.access(self, keyPath: \.hasChanges)
        return drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in !drafts.changed.isEmpty }
    }

    /// Saves every draft in the context.
    ///
    ///     try await context.save()
    ///
    /// Each draft is merged with what was saved since you started editing, so changes made elsewhere are kept. Where both changed the
    /// same property, this context's change wins. If nothing needs saving, this method does nothing.
    ///
    /// If another save is in progress, this method waits for it without blocking the thread. The save itself runs on the current actor,
    /// so give a large import its own context away from the main actor.
    ///
    /// If the save fails, nothing is written and every draft is kept, so you can try again.
    ///
    /// - Throws: A ``Database/Failure`` if a value can't be saved. Find the value with ``failures(of:)``, then insert or delete it to
    ///   resolve the failure. A ``DatabaseError`` if the database can't be written. `CancellationError` if the task is canceled while it
    ///   waits.
    public func save(isolation: isolated (any Actor)? = #isolation) async throws {
        while true {
            do { return try save(timeout: 0) } catch let error as DatabaseError where error.code & 0xFF == SQLITE_BUSY {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Saves every draft in the context, from code that isn't `async`.
    ///
    ///     Button("Save") { context.save() }
    ///
    ///     context.save { (result: Result<Void, any Error>) in
    ///         if case .failure = result { isShowingError = true }
    ///     }
    ///
    /// If no other save is in progress, the save is complete when this method returns. Otherwise, it finishes later. If it fails, every
    /// draft is kept and ``hasChanges`` stays `true`.
    ///
    /// - Parameter onCompletion: A closure that receives the result of the save.
    @MainActor public func save(onCompletion: (@MainActor (Result<Void, any Error>) -> Void)? = nil) {
        Task.immediate {
            do {
                try await save()
                onCompletion?(.success(()))
            } catch {
                onCompletion?(.failure(error))
            }
        }
    }

    /// Saves at once, holding up this thread for another save under way. For tests alone, as in an app it could freeze a view.
    func save() throws { try save(timeout: 1_000) }

    /// Saves, waiting `timeout` milliseconds for another process's save. With none, one under way in this process throws too.
    private func save(timeout: Int32) throws {
        try requireOpen()
        let isWaiting: Bool = hasChanges
        var changed: Database.Changes = Database.Changes()
        // Told at once, so a `withAnimation` around the save applies. When it throws, the draft that failed now tells why, and orphans may
        // be gone.
        defer { notify(changed, hadChanges: isWaiting) }
        try container.save(self, timeout: timeout, changing: &changed)
    }

    /// Discards every unsaved change, including deletions.
    public func rollback() {
        let (changed, hadChanges): (Database.Changes, Bool) = drafts.connection.withLock { (drafts: inout Database.Connection) -> (Database.Changes, Bool) in
            var changed: Database.Changes = Database.Changes()
            for table: String in drafts.changed {
                do {
                    // Counted always: the container may have lost or gained the value since, and is not read, as it may be closed.
                    try drafts.forEachRow(in: table) { (draft: Database.Row) -> Void in changed.insert(draft.id, in: table, from: draft.value, to: draft.base, isCounted: true) }
                } catch {
                    changed.insertAll()
                }
            }
            let hadChanges: Bool = !drafts.changed.isEmpty
            drafts.removeAll()
            return (changed, hadChanges)
        }
        notify(changed, hadChanges: hadChanges)
    }

    // MARK: Following saves

    /// Takes in what another context, or a server, `changed`, on the next turn of the main thread, so no draft changes between two lines of
    /// the code that edits it.
    func hear(_ changed: Database.Changes) {
        let isFirst: Bool = unheard.withLock { (unheard: inout Database.Changes) -> Bool in
            defer { unheard.insert(changed) }
            return unheard.isEmpty
        }
        guard isFirst else { return }
        // The main context does not keep its database.
        DispatchQueue.main.async { [weak self, weak container] in withExtendedLifetime(container) { (container: Database?) -> Void in if container != nil { self?.update() } } }
    }

    /// Tells the observers what others saved since the last time, on the main thread. The main context first merges it into every draft,
    /// keeping the app's edits. Any other's drafts hold still until it saves.
    func update() {
        var changed: Database.Changes = unheard.withLock { (unheard: inout Database.Changes) -> Database.Changes in
            defer { unheard = Database.Changes() }
            return unheard
        }
        guard !changed.isEmpty else { return }
        guard container.main.withLock({ (main: inout Database.Context?) -> Bool in main === self }) else {
            // One at work on another thread may hold its drafts for long, as while it saves, and the main thread never waits for that.
            guard drafts.connection.withLockIfAvailable({ (_: inout Database.Connection) -> Void in }) != nil else {
                unheard.withLock { (unheard: inout Database.Changes) -> Void in unheard.insert(changed) }
                return DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in self?.update() }
            }
            return notify(changed)
        }
        let hadChanges: Bool = drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in !drafts.changed.isEmpty }
        // A draft that cannot be read or merged now stays as it was, and its own save throws the reason.
        if let merged: Database.Changes = try? refresh() { changed.insert(merged) }
        notify(changed, hadChanges: hadChanges)
    }

    /// Brings every draft in the context up to date with the container's last commit, keeping the app's edits: every
    /// field the app changed keeps its value, every other field takes the saved one, and the draft is made from the
    /// saved value from then on. Nothing is written to the container, and this never waits on a save of another context.
    ///
    /// The rules are those of ``save(isolation:)``. Where both changed the same field, the app's change wins. An edit of a value
    /// deleted since stays, and saving restores the value. A deletion of a value edited since stays a deletion. A merge that
    /// fails is stamped with the ``Database/Failure`` that ``failures(of:)`` lists, rather than thrown. A draft that no longer
    /// changes anything is dropped.
    /// - Returns: What the drafts show otherwise than before.
    /// - Throws: A database error, or an error decoding a version being merged. No draft is changed then.
    @discardableResult
    func refresh() throws -> Database.Changes {
        try requireOpen()
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Database.Changes in
            var merged: Database.Changes = Database.Changes()
            let changed: Set<String> = drafts.changed
            guard !changed.isEmpty else { return merged }
            // Every merge is made before any draft is written, so an error leaves them all as they were: the drafts keep
            // no journal to roll back to.
            var rebased: [(table: String, draft: Database.Row, result: Database.Row?, shown: Database.Row?)] = []
            // One snapshot, so every draft is made from the same commit.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                for schema: Database.Schema in drafts.types.values where changed.contains(schema.table) {
                    var found: [Database.Row] = []
                    try drafts.forEachRow(in: schema.table) { (draft: Database.Row) -> Void in found.append(draft) }
                    for draft: Database.Row in found {
                        let stored: Database.Row? = try drafts.fetch(id: draft.id, in: schema)
                        let result: Database.Row? = try draft.rebased(onto: stored, using: schema, in: drafts.assetsDirectory)
                        // Without a draft, the container's shows again, and why that is stuck.
                        rebased.append((table: schema.table, draft: draft, result: result, shown: result ?? stored))
                    }
                }
            }
            for (table, draft, result, shown): (String, Database.Row, Database.Row?, Database.Row?) in rebased where result != draft {
                if let result { try drafts.insert(result, into: table) } else { try drafts.remove(id: draft.id, from: table) }
                let isFailed: Bool = draft.failure != shown?.failure
                if isFailed || draft.value != shown?.value { merged.insert(draft.id, in: table, from: draft.value, to: shown?.value, isCounted: isFailed) }
            }
            // A table left empty holds no draft, so the context has no changes there.
            for table: String in Set(rebased.map(\.table)) where try !drafts.hasRow(in: table) { drafts.changed.remove(table) }
            return merged
        }
    }

    // MARK: The app's changes

    /// Inserts a value, or replaces the value that has the same id.
    ///
    ///     context.insert(note)
    ///
    /// The value is a draft until you save. Inserting replaces every property, so fetch the latest version before you edit a value
    /// you've kept for a while.
    ///
    /// Inserting a value that you deleted creates it again, without its previous relationships. To undo the deletion instead, call
    /// ``rollback()``.
    public func insert<T: Codable & Identifiable>(_ value: T) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        let (id, ours): Encoded = encode(value, using: learn(T.self))
        edit { (drafts: inout Database.Connection) -> (values: [Database.Relationship.End], isCounted: Bool) in
            let schema: Database.Schema = drafts.types[T.self]
            return (values: [Database.Relationship.End(type: schema.table, id: id)], isCounted: Self.insert(ours: ours, id: id, using: schema, drafts: &drafts))
        }
    }

    /// Inserts several values, or replaces those that have the same ids.
    ///
    ///     context.insert(notes)
    ///
    /// This is faster than inserting the values one at a time.
    public func insert<T: Codable & Identifiable>(_ values: [T]) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        guard !values.isEmpty else { return }
        // Encoded first, as a value's own `encode(to:)` may use the context.
        let schema: Database.Schema = learn(T.self)
        let encoded: [Encoded] = values.map { (value: T) -> Encoded in encode(value, using: schema) }
        edit { (drafts: inout Database.Connection) throws -> (values: [Database.Relationship.End], isCounted: Bool) in
            var isCounted: Bool = false
            // One transaction for all they read and write. Nothing throws once it writes, as `snapshot(_:)` asks.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                for (id, ours): Encoded in encoded where Self.insert(ours: ours, id: id, using: schema, drafts: &drafts) { isCounted = true }
            }
            return (values: encoded.map { (value: Encoded) -> Database.Relationship.End in Database.Relationship.End(type: schema.table, id: value.id) }, isCounted: isCounted)
        }
    }

    /// A value as its draft keeps it: its id and its JSONB.
    typealias Encoded = (id: Database.Row.ID, ours: Data)

    /// The schema of `type`, learned the first time it is used.
    func learn<T: Codable>(_ type: T.Type) -> Database.Schema {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Database.Schema in drafts.types[type] }
    }

    /// `value`, of the type `schema` is of, as its draft keeps it.
    func encode<T: Codable & Identifiable>(_ value: T, using schema: Database.Schema) -> Encoded where T.ID: Encodable {
        let id: Database.Row.ID = Database.Row.ID(key: value.id, of: T.self)
        // Built only for a type with files.
        let directory: URL? = schema.assets.isEmpty ? nil : container.assetsDirectory
        do {
            guard !schema.relationships.isEmpty else { return (id: id, ours: try JSONBEncoder(assetsDirectory: directory).encode(value)) }
            // Encoding tells each relationship which value it belongs to.
            let scope: Database.Relationship.Scope = Database.Relationship.Scope(value: (type: schema.table, id: id, relationships: schema.relationships))
            let ours: Data = try Database.Relationship.Scope.$current.withValue(scope) { () throws -> Data in try JSONBEncoder(assetsDirectory: directory).encode(value) }
            return (id: id, ours: ours)
        } catch {
            preconditionFailure("A \(T.self) cannot be stored: \(error)")
        }
    }

    /// Deletes a value.
    ///
    ///     context.delete(note)
    ///
    /// Only the value's id matters, so you can pass an older copy. The value and its relationships disappear from this context right away,
    /// and from the database when you save. Depending on the ``DeleteRule`` of its relationships, related values are deleted too. Until you
    /// save, ``rollback()`` restores all of them.
    public func delete<T: Codable & Identifiable>(_ value: T) where T.ID: Encodable { delete(T.self, ids: CollectionOfOne(value.id)) }

    /// Deletes several values.
    ///
    ///     context.delete(notes)
    ///
    /// This is faster than deleting the values one at a time.
    public func delete<T: Codable & Identifiable>(_ values: [T]) where T.ID: Encodable { delete(T.self, ids: values.lazy.map(\.id)) }

    /// Deletes the value with an id.
    ///
    ///     context.delete(Note.self, id: note.id)
    ///
    /// The value and its relationships disappear from this context right away, and from the database when you save. Depending on the
    /// ``DeleteRule`` of its relationships, related values are deleted too. Until you save, ``rollback()`` restores all of them.
    ///
    /// If there's no value with this id, this method does nothing.
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Encodable { delete(type, ids: CollectionOfOne(id)) }

    /// Drafts the deletion of the value of `type` with each of `ids`, all written together.
    private func delete<T: Codable & Identifiable>(_ type: T.Type, ids: some Collection<T.ID>) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        guard !ids.isEmpty else { return }
        // Encoded first, as an id's own `encode(to:)` may use the context.
        let keys: [Database.Row.ID] = ids.map { (id: T.ID) -> Database.Row.ID in Database.Row.ID(key: id, of: type) }
        let schema: Database.Schema = learn(type)
        edit { (drafts: inout Database.Connection) throws -> (values: [Database.Relationship.End], isCounted: Bool) in
            // One transaction, as in `insert(_:)` of several.
            let deleted: [Database.Relationship.End] = try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Database.Relationship.End] in
                try keys.flatMap { (key: Database.Row.ID) throws -> [Database.Relationship.End] in
                    try Self.delete(Database.Relationship.End(type: schema.table, id: key), drafts: &drafts)
                }
            }
            return (values: deleted, isCounted: true)
        }
    }

    /// Returns the value with an id, or nil if there isn't one.
    ///
    ///     let note: Note? = context.fetch(Note.self, id: id)
    ///
    /// The result includes unsaved changes made in this context. It's also nil if the value was deleted or can't be decoded as `type`.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) -> T? where T.ID: Encodable {
        read { () throws -> T? in
            let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
            register(Database.Relationship.End(type: Database.tableName(for: type), id: key))
            let decoded: T? = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in try value(of: type, key: key, drafts: &drafts) }
            // A mismatched server envelope must never return another ID.
            return decoded?.id == id ? decoded : nil
        }
    }

    /// The value of `type` with `key`, its relationships told which value they belong to: the one read behind
    /// ``fetch(_:id:)`` and ``fetch(_:including:)``, whose callers check its id.
    func value<T: Codable>(of type: T.Type, key: Database.Row.ID, drafts: inout Database.Connection) throws -> sending T? {
        let schema: Database.Schema = drafts.types[type]
        // Only committed rows can have a pending server merge. Settle a copy without taking
        // the writer lock or checking the result out as an edit.
        let draft: Database.Row? = drafts.changed.contains(schema.table) ? try drafts.fetch(id: key, in: schema.table) : nil
        guard let row: Database.Row = try draft ?? drafts.fetch(id: key, in: schema.table, of: "container") else { return nil }
        let directory: URL? = drafts.assetsDirectory
        guard !schema.relationships.isEmpty else {
            // Decoded here from the row's bytes alone, so nothing else holds it, though the compiler counts it with `type`.
            nonisolated(unsafe) let value: T? = draft == nil ? row.read(type, using: schema, in: directory) : try? row.decode(type, assetsDirectory: directory)
            return value
        }
        // Decoded here from the row's bytes alone, so nothing else holds it, which the compiler cannot see through a closure.
        nonisolated(unsafe) let value: T? = Database.Relationship.Scope.$current.withValue(Database.Relationship.Scope(value: (type: schema.table, id: key, relationships: schema.relationships), isDecoding: true)) { () -> T? in
            draft == nil ? row.read(type, using: schema, in: directory) : try? row.decode(type, assetsDirectory: directory)
        }
        return value
    }

    /// Returns the reason that a value can't be saved or synced, or nil if there's no problem.
    ///
    ///     if let failure: Database.Failure = context.failure(of: Note.self, id: note.id) {
    ///         // Show a message beside the note.
    ///     }
    ///
    /// To resolve a failure, insert the value again, changed or as it is, or delete it. If a server refused the value, it's sent again
    /// after you save.
    public func failure<T: Codable & Identifiable>(of type: T.Type, id: T.ID) -> Database.Failure? where T.ID: Encodable {
        read { () throws -> Database.Failure? in
            let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
            register(Database.Relationship.End(type: Database.tableName(for: type), id: key))
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Database.Failure? in try failure(of: type, key: key, drafts: &drafts) }
        }
    }

    /// Why the value of `type` with `key` is stuck: what its draft says when it has one, as that is the app's answer to the container's.
    func failure<T: Codable>(of type: T.Type, key: Database.Row.ID, drafts: inout Database.Connection) throws -> Database.Failure? {
        let schema: Database.Schema = drafts.types[type]
        if drafts.changed.contains(schema.table), let draft: Database.Row = try drafts.fetch(id: key, in: schema.table) { return draft.failure }
        return try drafts.fetch(id: key, in: schema.table, of: "container")?.resolve(as: type, using: schema, in: drafts.assetsDirectory).row.failure
    }

    /// Returns the values of a type that can't be saved or synced, with the reason for each.
    ///
    ///     for (id, failure): (Note.ID, Database.Failure) in context.failures(of: Note.self) {
    ///         // List the note with its failure.
    ///     }
    ///
    /// This method checks every value of the type. To show the failure of a single value, use ``failure(of:id:)``.
    public func failures<T: Codable & Identifiable>(of type: T.Type) -> [T.ID: Database.Failure] where T.ID: Codable {
        read { () throws -> [T.ID: Database.Failure] in
            let found: [Database.Row.ID: Database.Failure] = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [Database.Row.ID: Database.Failure] in
                let followed: Failures<T> = register(Query(Database.tableName(for: type), as: Failures<T>.self), drafts: &drafts) { () -> Failures<T> in Failures() }
                // One snapshot, so every failure is from the same commit.
                return try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Database.Row.ID: Database.Failure] in
                    let schema: Database.Schema = drafts.types[type]
                    var found: [Database.Row.ID: Database.Failure] = [:]
                    let directory: URL? = drafts.assetsDirectory
                    try drafts.forEachRow(in: schema.table, of: "container") { (row: Database.Row) -> Void in
                        if let failure: Database.Failure = row.resolve(as: type, using: schema, in: directory).row.failure { found[row.id] = failure }
                    }
                    // Read last, as what a draft says is what the app sees.
                    if drafts.changed.contains(schema.table) { try drafts.forEachRow(in: schema.table) { (draft: Database.Row) -> Void in found[draft.id] = draft.failure } }
                    followed.failures = found
                    return found
                }
            }
            var failures: [T.ID: Database.Failure] = [:]
            for (key, failure): (Database.Row.ID, Database.Failure) in found {
                // Text for a type whose id is, and otherwise the JSON it spells.
                for json: JSONRepresentation in [.string(key), try? JSONRepresentation(parsing: key)].compactMap(\.self) {
                    guard let id: T.ID = try? JSONBDecoder().decode(T.ID.self, from: JSONBEncoder().encode(json)) else { continue }
                    failures[id] = failure
                    break
                }
            }
            return failures
        }
    }

    /// Keeps `ours`, a value of `type` or a ``Database/Row/tombstone``, as the draft for `id`: the one write behind
    /// ``insert(_:)`` and ``delete(_:id:)``. The first touch of `id` keeps the container's value as `base`. Returns whether it changes how
    /// many values there are, rather than only one of them.
    @discardableResult
    static func insert<T: Codable>(ours: Data, id: Database.Row.ID, as type: T.Type, drafts: inout Database.Connection) -> Bool {
        // As in `fetch(_:id:)`.
        insert(ours: ours, id: id, using: drafts.types[type], drafts: &drafts)
    }

    /// As ``insert(ours:id:as:drafts:)``, for the type of `schema`.
    @discardableResult
    static func insert(ours: Data, id: Database.Row.ID, using schema: Database.Schema, drafts: inout Database.Connection) -> Bool {
        do {
            let now: Date = Date()
            // The app keeps it, whatever let go of it before.
            if !drafts.released.isEmpty, ours != Database.Row.tombstone { drafts.released.remove(Database.Relationship.End(type: schema.table, id: id)) }
            // A draft already kept: only its value changes, in one statement. A table with no drafts holds none.
            let isDrafted: Bool = drafts.changed.contains(schema.table)
            if isDrafted {
                if try drafts.update(ours: ours, modified: now, id: id, in: schema.table) { return ours == Database.Row.tombstone }
                // One that failed is made afresh below.
                if var draft: Database.Row = try drafts.fetch(id: id, in: schema.table), draft.failure == nil {
                    let hadValue: Bool = draft.value != nil
                    // Over one that is stuck, even the value it has is the app's answer.
                    let stored: Database.Row? = draft.base == ours ? try drafts.fetch(id: id, in: schema) : nil
                    guard draft.base == ours, stored?.failure == nil else {
                        (draft.ours, draft.modified) = (ours, now)
                        try drafts.insert(draft, into: schema.table)
                        return hadValue == (ours == Database.Row.tombstone)
                    }
                    // What it was made from again: nothing to save, so it follows the container again.
                    try drafts.drop(id: id, from: schema.table)
                    return !hadValue || stored?.value == nil
                }
            }
            // Capture resolved bytes, including any fields the app's decoder did not consume.
            let stored: Database.Row? = try drafts.fetch(id: id, in: schema)
            if let stored, stored.value == ours, stored.failure == nil {
                // As the container has it. A draft that failed is answered by that.
                if isDrafted { try drafts.drop(id: id, from: schema.table) }
                return isDrafted
            }
            let draft: Database.Row = Database.Row(id: id, schema: stored?.value == nil ? nil : stored?.schema, modified: now, ours: ours, base: stored?.value)
            try drafts.insert(draft, into: schema.table)
            // Lists leave out one that failed to decode, so an answer to that adds it.
            return ours == Database.Row.tombstone ? draft.base != nil : draft.base == nil || stored?.failure != nil
        } catch {
            // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
            // failing database, or running out of memory, fails them.
            preconditionFailure("A context could not keep a draft: \(error)")
        }
    }
}
