import Foundation
import Synchronization
import Versioning

extension Database {
    /// Merges `context`'s drafts into the database in one transaction, then clears them: the writer behind ``Context/save(isolation:)``.
    ///
    /// The types the context knows are borrowed for the call, and the database keeps none of it. First each merge that a
    /// server's change left waiting for one of those types is written, by ``Connection/reconcile(_:)``. Then each draft is merged
    /// over the stored row, from the version it was made from, by ``Connection/merge(_:over:into:using:)``.
    ///
    /// All or nothing: on any error nothing is written, the drafts stay, and the error is thrown. A ``Failure`` is stamped on the
    /// draft that has it too.
    ///
    /// `changed` gains what the context shows otherwise than before, also when this throws: its readers know its drafts already, so only
    /// what the save merged in from elsewhere, or deleted, and the draft that failed.
    func save(_ context: Context, timeout: Int32 = busyTimeoutMilliseconds, changing changed: inout Changes) throws {
        // The context's lock first, then the database's, as every save takes them.
        try context.drafts.connection.withLock { (drafts: inout Connection) throws -> Void in
            guard drafts.handle != nil else { throw DatabaseError.closed }
            // What nothing refers to any more goes too, now that the app has moved all it meant to. Before the transaction, as a
            // container in memory cannot be read beside one.
            changed.insert(try Context.deleteOrphans(drafts: &drafts), isCounted: true)
            // The draft that failed to merge, to stamp once the save has rolled back.
            var failed: (table: String, id: Row.ID)? = nil
            do {
                changed.insert(try transaction(for: context, timeout: timeout) { (connection: inout Connection) throws -> Changes in
                    for schema: Schema in drafts.types.values { try connection.reconcile(schema) }
                    var merged: Changes = Changes()
                    guard !drafts.changed.isEmpty else { return merged }
                    // What the relationships must follow once every value has merged.
                    var deleted: [(table: String, id: Row.ID)] = []
                    var added: [Row.ID] = []
                    for table: String in drafts.changed {
                        guard let schema: Schema = drafts.types[table] else { preconditionFailure("A context learns the type of each draft.") }
                        try drafts.forEachRow(in: table) { (draft: Row) throws -> Void in
                            failed = (table: table, id: draft.id)
                            let row: Row? = try connection.merge(draft, over: connection.fetch(id: draft.id, in: table), into: table, using: schema)
                            failed = nil
                            // The draft may still say why an earlier save failed.
                            let isFailed: Bool = draft.failure != row?.failure
                            if row?.value != draft.value || isFailed { merged.insert(draft.id, in: table, from: draft.value, to: row?.value, isCounted: isFailed) }
                            if table != Relationship.table {
                                if draft.value == nil { deleted.append((table: table, id: draft.id)) }
                            } else if draft.value != nil {
                                added.append(draft.id)
                            }
                        }
                    }
                    // What this ends, the context never showed.
                    if !deleted.isEmpty || !added.isEmpty { try connection.settleRelationships(deleted: deleted, added: added, using: drafts.types) }
                    return merged
                })
            } catch let failure as Failure {
                // Rolled back, every draft kept; the one that failed says why.
                if let failed, var draft: Row = try drafts.fetch(id: failed.id, in: failed.table) {
                    draft.failure = failure
                    try drafts.insert(draft, into: failed.table)
                    changed.insert(draft.id, in: failed.table, from: draft.value, to: draft.value)
                }
                throw failure
            }
            drafts.removeAll()
        }
    }

    /// Saves what a server gave `batch`, in order and with its token, in one transaction: the writer behind
    /// ``Session/transaction(_:)``.
    ///
    /// No type is needed, nor asked for. A version is stored as the server sent it, as there is no use in checking what must be
    /// accepted: the app reads it as its type later. Where only one side changed a value, that side is the value. Where both did,
    /// the row keeps the change in `ours`, the server's version in `theirs`, and what both were made from in `base`, for the
    /// next save or sync of a context that knows the type to merge. Relationships are the library's own type, so they merge here.
    ///
    /// | Stored row | Outcome |
    /// |---|---|
    /// | None | The server's version, or nothing for a deletion. |
    /// | In sync, or deleted here and on the server | The server's version, in sync. |
    /// | Deleted here | The deletion, which uploads over the server's version. |
    /// | Edited here | Both, with the version the edit was made from, even when the two are equal, as both may have added one like. |
    /// | Edited here, its upload in flight | Both, until the answer: only that says whether the server's version holds what was sent. |
    ///
    /// An answer matches the row's upload in flight by its key, and one to an upload no longer in flight changes
    /// nothing, so an answer repeated after sending again, or arriving late, is harmless. A saved one makes what was sent
    /// the server's version, and never changes what the app sees: in sync, unless the app changed the row again while
    /// the upload ran, and then that change, made from what was sent, waits to upload, a deletion included. A version
    /// that arrived while it was in flight came after what was sent, so a change made since merges with it from what
    /// was sent. A conflict leaves such a version to merge from the version before it, as the server never took what
    /// was sent. A refusal is stamped only while the row still holds what was refused, with no newer version to merge; a
    /// new server version clears any failure. A row left with neither `ours` nor `theirs` is removed.
    /// - Returns: The relationships it wrote. Where one shares a property that refers to one value with another, only a context that
    ///   knows the types can tell which goes: see ``Context/reconcile(arrived:)``.
    /// - Throws: A ``DatabaseError``, also for a type whose name no table can have. What is wrong with one record is a ``Failure``
    ///   on its row.
    @discardableResult
    func save(_ batch: Batch) throws -> [Row.ID] {
        guard !batch.changes.isEmpty || batch.token != nil else { return [] }
        return try transaction { (connection: inout Connection) throws -> [Row.ID] in
            // What the relationships must follow once every value is written.
            var deleted: [(table: String, id: Row.ID)] = []
            var removed: [Data] = []
            var arrived: [Row.ID] = []

            /// Writes `row`, `stored` as a server's change left it, with the `refusal` the change came with, if any.
            func write(_ row: Row, over stored: Row?, in table: String, refusal: Failure? = nil) throws {
                var row: Row = row
                if row.needsMerge, let base: Data = row.base {
                    // Where one side changed nothing, or this one deleted the value, there is nothing to merge, whatever the type: a
                    // deletion made here stays one, and uploads over the server's edit.
                    let ancestor: Data? = base == Row.tombstone ? nil : base
                    if row.value == ancestor || (row.value == nil && row.theirs == nil) {
                        row.ours = nil
                        row.base = nil
                    } else if row.theirs == ancestor || (row.value == nil && table != Relationship.table) {
                        row.base = nil
                    }
                }
                // The schema described the value before.
                if row.value != stored?.value { row.schema = nil }
                if table == Relationship.table { row = row.resolved(using: Relationship.schema, in: nil) }
                // A file the app has not answered for stays in doubt, but says less than a merge that failed. What the server refused is not
                // what the app sees once a newer version waits to merge with it: what they come to is sent next.
                if let refusal, refusal == .missingFile ? row.failure == nil : !row.needsMerge { row.failure = refusal }
                try connection.persist(row, over: stored, in: table)
            }

            /// Saves `version`, the server's of the value with `id`, nil for its deletion, or why it cannot be read.
            func receive(_ version: Result<Data?, Failure>, id: Row.ID, in table: String, tag: Data, assets files: [String: URL] = [:]) throws {
                let stored: Row? = try connection.fetch(id: id, in: table)
                guard case .success(var theirs) = version else {
                    // Only its tag is taken, so what the app saves next replaces it. Any upload in flight came before it.
                    var row: Row = stored ?? Row(id: id, schema: nil, modified: Date())
                    row.theirs = row.theirs ?? Row.unreadable
                    row.tag = tag
                    row.upload = nil
                    if case .failure(let failure) = version { row.failure = failure }
                    return try connection.persist(row, over: stored, in: table)
                }
                if table == Relationship.table {
                    if theirs != nil { arrived.append(id) } else if let value: Data = stored?.value { removed.append(value) }
                } else if theirs == nil, stored != nil {
                    deleted.append((table: table, id: id))
                }
                // Asked before this version's files arrive: with all others here, the one missing is one the app saved, and
                // only the app answers for it.
                let isAppsFile: Bool = if let stored, stored.failure == .missingFile, let directory: URL = connection.assetsDirectory {
                    stored.missingAssets(in: directory).isEmpty
                } else {
                    false
                }
                if let document: Data = theirs, !files.isEmpty { theirs = try connection.adopt(files, for: document, of: id, in: table) }
                guard var row: Row = stored ?? theirs.map({ (_: Data) -> Row in Row(id: id, schema: nil, modified: Date()) }) else { return }
                if theirs != row.theirs || row.failure == .invalidData || row.failure == .missingFile { row.failure = nil }
                if row.upload != nil {
                    // Only the answer to the upload in flight says whether this version already holds what was sent: it waits
                    // beside the app's value, unmerged, from the version before it, as if the server had not saved the upload.
                    // A saved answer moves that ancestor to what was sent.
                    if theirs != row.theirs || tag != row.tag {
                        if row.ours == nil { row.ours = row.theirs ?? Row.tombstone }
                        if row.base == nil { row.base = row.theirs ?? Row.tombstone }
                    }
                } else if row.ours != nil, row.base == nil, theirs != row.theirs {
                    // An edit waits here, made from the server version before this one, or from nothing: the merge's ancestor.
                    row.base = row.theirs ?? Row.tombstone
                }
                row.theirs = theirs
                row.tag = tag
                try write(row, over: stored, in: table, refusal: isAppsFile ? .missingFile : nil)
            }

            for change: Batch.Change in batch.changes {
                switch change {
                case .download(let version, let type, let id, let tag, let files):
                    try Self.validate(type)
                    try receive(version, id: id, in: type, tag: tag, assets: files)

                case .replacement(let targets, let property, let source, let timestamp, let tag):
                    for (id, theirs): (Row.ID, Data?) in try connection.replacing(property, of: source, with: targets, timestamp: timestamp) {
                        try receive(.success(theirs), id: id, in: Relationship.table, tag: tag)
                    }

                case .answer(let answer, let upload):
                    let (id, sent): (Row.ID, Row.Upload) = upload.pending
                    guard let stored: Row = try connection.fetch(id: id, in: upload.type), stored.upload?.key == sent.key else { continue }
                    var row: Row = stored
                    // A deletion that arrived meanwhile waited for this answer, and may now take the value.
                    if upload.type != Relationship.table, row.tag != sent.tag, row.theirs == nil { deleted.append((table: upload.type, id: id)) }
                    row.upload = nil
                    let visible: Data = row.value ?? Row.tombstone
                    var refusal: Failure? = nil
                    if case .saved(let tag) = answer {
                        if row.tag == sent.tag {
                            // Nothing arrived since it was sent: what was sent is the server's version now. What the app sees never
                            // changes: a change made while the upload ran, an undo or a deletion included, was made from what was
                            // sent, so it waits to upload with nothing to merge.
                            row.ours = visible == sent.sent ? nil : visible
                            let (base, theirs): (Data?, Data?) = (row.base, row.theirs)
                            row.theirs = sent.sent == Row.tombstone ? nil : sent.sent
                            row.base = nil
                            if row.ours != nil, let base, let theirs, let sent: Data = row.theirs {
                                // A change made meanwhile waits to merge with a file the server had before, which what was
                                // sent names too: see `Row.merging(_:using:in:)`.
                                let (old, new): ([String: String], [String: String]) = (Row.assetPaths(in: base), Row.assetPaths(in: theirs))
                                row.base = try Row.replacing(Set(new.keys.filter { (name: String) -> Bool in old[name] != new[name] }), of: sent, with: base)
                            }
                            row.tag = tag
                            // The app still has to hear of a file that was gone when it saved again meanwhile.
                            if row.failure != .missingFile { row.failure = nil }
                        } else if visible == sent.sent {
                            // A newer server version arrived while it was in flight, made from what was sent, with nothing
                            // changed here since: that version is the value.
                            row.ours = nil
                            row.base = nil
                        } else {
                            // A newer version arrived, made from what was sent, as was the change made here since: they merge
                            // from what was sent.
                            row.base = (row.theirs ?? Row.tombstone) == sent.sent ? nil : sent.sent
                        }
                    } else if let failure: Failure = answer.failure, visible == sent.sent {
                        // The row still holds what was refused: it stops uploading until the app resolves it. A change made
                        // since was not refused, and uploads next.
                        refusal = failure
                    }
                    // A conflict keeps everything as it is: a version that arrived meanwhile merges from `base`, the version
                    // before it, and otherwise the next fetch brings one.
                    try write(row, over: stored, in: upload.type, refusal: refusal)

                case .removal(let value):
                    if let value { try Self.validate(value.type) }
                    try connection.removeTags(of: value)
                }
            }
            arrived += try connection.settleRelationships(deleted: deleted, removed: removed)
            // The token, with the changes it ends.
            if let token: Data? = batch.token { try connection.setServer("token", to: token) }
            return arrived
        }
    }
}
