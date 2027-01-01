import Foundation
import Versioning

extension Database.Row {
    /// How a row differs from its own ancestor, as `git status` describes a file from its working copy alone.
    enum Status: Hashable, Sendable {
        /// The value is still the ancestor's.
        case unmodified
        /// The ancestor had no value, and the row has one: created here and never uploaded, or a new draft.
        case inserted
        /// Both have a value, and they differ.
        case updated
        /// The ancestor had a value, and the row is a tombstone.
        case deleted

        /// How `value` differs from `ancestor`, nil for none: what one side of a merge did since that version.
        init(ancestor: Data?, value: Data?) {
            self = switch (ancestor, value) {
            case (let ancestor, let value) where ancestor == value: .unmodified
            case (nil, _): .inserted
            case (_, nil): .deleted
            default: .updated
            }
        }
    }

    /// What two sides' changes since one ancestor come to, before either merge's own rules apply: the one decision
    /// behind saving a draft, ``merging(_:using:in:)``, and settling a server's version, ``merge(using:)``. Each maps
    /// every case in its own exhaustive `switch`, so how an app's edit and a server's change differ stays in view
    /// where each is made.
    enum Outcome: Hashable, Sendable {
        /// Ours changed nothing, or both deleted: theirs stands.
        case theirs
        /// Theirs changed nothing: ours stands.
        case ours
        /// Both changed the value, or both created it: a merge.
        case merge
        /// Ours edited what theirs deleted.
        case editedOverDeletion
        /// Ours deleted what theirs edited.
        case deletedOverEdit

        /// The outcome of `ours` and `theirs`, each what that side did since the same ancestor.
        init(ours: Status, theirs: Status) {
            self = switch (ours, theirs) {
            case (.unmodified, _), (.deleted, .deleted): .theirs
            case (_, .unmodified): .ours
            case (.updated, .deleted): .editedOverDeletion
            case (.deleted, .updated): .deletedOverEdit
            case (.updated, .updated), (.inserted, .inserted): .merge
            case (.inserted, .updated), (.inserted, .deleted), (.updated, .inserted), (.deleted, .inserted):
                preconditionFailure("An inserted side had no ancestor, and an updated or deleted side had one.")
            }
        }
    }

    /// `ours` and `theirs`, both JSONB, merged as JSON by `strategy`, `ours` winning each conflict: three ways from
    /// `base`, or two ways when there is none, as when both sides created the id. The one merge behind saving a
    /// draft, ``merging(_:using:in:)``, and settling a server's version, ``resolve(as:using:in:)``.
    ///
    /// Merged as JSON by the type's own rules, so `Mergeable` values, identified arrays, sets and optionals merge as
    /// their types do.
    /// The content of an `@Asset` property that merges is read from the files of all versions, and what it comes to is a new file.
    /// - Throws: An error decoding a version as JSON, or merging or encoding the result.
    private func merge(_ ours: Data, _ theirs: Data, from base: Data?, using entry: Database.Schema, in directory: URL?) throws -> Data {
        let decoder: JSONBDecoder = JSONBDecoder()
        let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
        let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: theirs)
        let original: JSONRepresentation? = if let base { try decoder.decode(JSONRepresentation.self, from: base) } else { nil }
        guard let assets: Database.Assets = Database.Assets(of: entry, in: directory) else {
            let merged: JSONRepresentation = if let original { try entry.merge.merge(base: original, ours: mine, theirs: yours) } else { try entry.merge.merge(ours: mine, theirs: yours) }
            return try JSONBEncoder().encode(merged)
        }
        let merged: JSONRepresentation = if let original {
            try entry.merge.merge(base: assets.emptying(assets.resolving(original), where: mine, yours), ours: assets.resolving(mine), theirs: assets.resolving(yours))
        } else {
            try entry.merge.merge(ours: assets.resolving(mine), theirs: assets.resolving(yours))
        }
        let adopted: (document: JSONRepresentation, isMissing: Bool) = try assets.adopting(merged, of: id, in: entry.table, keeping: [yours] + (original.map { [$0] } ?? []) + [mine])
        guard !adopted.isMissing else { throw Database.Failure.missingFile }
        return try JSONBEncoder().encode(adopted.document)
    }

    /// How the row differs from its own ancestor, worked out from its fields alone.
    ///
    /// The ancestor is the version `ours` was made from: `base` when there is one, otherwise `theirs`, and none when
    /// `base` is a ``tombstone``. For a draft that is the version the app checked out, so `status` is what the app
    /// did; for a stored row it is the server's version, so `status` is what this device has not yet uploaded. A row
    /// with no `ours` is unmodified.
    var status: Status {
        guard ours != nil else { return .unmodified }
        return Status(ancestor: base == Self.tombstone ? nil : (base ?? theirs), value: value)
    }

    /// This stored row with `draft` saved over it, or nil when there is nothing to write.
    ///
    ///     let written: Database.Row? = try stored.merging(draft, using: schema)   // nil: nothing to write
    ///
    /// Ours is the draft's ``status``. Theirs is measured here against the version the app checked out, the draft's
    /// `base`, or its `theirs` when it has none, as a write of the stored row hands it over, because this row's own ``status`` is measured against the server's version instead. Each pair has
    /// one outcome:
    ///
    /// | Ours | Theirs | Outcome |
    /// |---|---|---|
    /// | unmodified | any | Nothing to write, unless a merge with the server failed, or it refused the value: then the draft as it is. |
    /// | any | unmodified | Fast-forward: the draft as it is, a value or a tombstone. |
    /// | deleted | deleted | Nothing to write, unless a merge with the server failed, or it refused the deletion: then the tombstone. |
    /// | updated | deleted | Restore: the draft as it is, so an edit is not lost to a delete. |
    /// | deleted | updated | The draft as it is: a deletion stays one. |
    /// | updated | updated | Three-way merge from the base, the draft winning each conflict; nothing if it equals this row. |
    /// | inserted | inserted | Two-way merge, as both created the id; the draft wins; nothing if it equals this row. |
    ///
    /// Every other pair cannot happen: an inserted side had no ancestor, and an updated or deleted side had one.
    ///
    /// A completed or merged value must decode as the app's type, and is stamped only when that type reads every key,
    /// including a field another device added after the checkout.
    ///
    /// The result keeps this row's server state, `theirs`, `base` and `tag`, and holds the written value in `ours`:
    /// nil when it is the server's version again, so the row is back in sync, and ``tombstone`` for a deletion. Its
    /// `failure` is clear, and so is `base` when this row had a failure: writing over a merge with the server that
    /// failed settles it as the app chose.
    /// `directory` is the folder of the files its `@Asset` properties name, nil for a type known to have none.
    /// - Throws: ``Database/Failure/schemaMismatch`` when the result does
    ///   not decode as the app's type; or an error decoding or encoding the JSONB being merged.
    ///
    /// `entry` is the draft's type, as its context learned it: its schema guides the merge, and it decodes the
    /// result.
    func merging(_ draft: Database.Row, using entry: Database.Schema, in directory: URL?) throws -> Database.Row? {
        // A stored row whose server version names another record stays failed: an app's save neither clears that nor
        // merges the other record's fields into this one.
        if isAnother(using: entry) {
            throw Database.Failure.schemaMismatch
        }
        // The version the app checked out.
        let ancestor: Data? = draft.base ?? draft.theirs
        let decoder: JSONBDecoder = JSONBDecoder()

        // A draft whose bytes differ from its checkout may still hold the same value, as the app's type writes it: the
        // server's own key order or number spelling, or a nil the type leaves out. Such a draft is no edit. Compared
        // with its own checkout only, as two devices' equal edits must still merge.
        if let ancestor, let edited: Data = draft.value, ancestor != edited {
            let unchanged: Bool = try { () throws -> Bool in
                // Most edits change one scalar under the same keys: found without decoding either version.
                let changed: Bool = try ancestor.withUnsafeBytes { (lhs: UnsafeRawBufferPointer) throws -> Bool in
                    try edited.withUnsafeBytes { (rhs: UnsafeRawBufferPointer) throws -> Bool in
                        let old: JSONBDecoding = JSONBDecoding(bytes: lhs.assumingMemoryBound(to: UInt8.self))
                        let new: JSONBDecoding = JSONBDecoding(bytes: rhs.assumingMemoryBound(to: UInt8.self))
                        return try old.changedScalar(old.element(at: 0, end: lhs.count, codingPath: []), comparedWith: new, new.element(at: 0, end: rhs.count, codingPath: []))
                    }
                }
                if changed { return false }
                // The checkout as the app's type reads it: its schema compares the two as the same value. One the type
                // cannot read is replaced by the edit.
                let checkout: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ancestor)
                guard entry.json.contains(checkout) else { return false }
                return try entry.json.reads(checkout, asTheSameAs: decoder.decode(JSONRepresentation.self, from: edited))
            }()
            // Saving it again still settles a merge with the server that failed, and sends what the server refused again.
            if unchanged, failure == nil || base == nil && (failure == .missingFile || failure == .schemaMismatch) { return nil }
        }

        // A draft of a type that may not read every field is completed from the checkout, never from a newer version,
        // so the merge tells a field the app left alone from one another device changed or removed.
        var draft: Database.Row = draft
        var carried: Bool = false
        if draft.schema != entry.id, let ancestor, let edited = draft.value, ancestor != edited,
           let completed: Data = try decoder.complete(edited, from: ancestor, using: entry) {
            draft.ours = completed
            carried = true
        }

        // What this row did since the app checked it out: the same four answers as `status`, against that version.
        let theirChange: Status = Status(ancestor: ancestor, value: self.value)
        // The value to write, and whether it is anything but the draft exactly as the app encoded it.
        let value: Data?
        var merged: Bool = false
        // What the server's version was before it changed a file that is not here yet, for the draft's own to merge with later.
        var awaiting: Data?
        switch Outcome(ours: draft.status, theirs: theirChange) {
        case .theirs:
            // Nothing new, unless a merge with the server failed under this row: the app writing its version again,
            // such as deleting a value whose merge failed, settles that merge as the app chose. So does writing it over a
            // server's version that could not be read, which it replaces, or over a value the server refused, which is sent again.
            guard failure != nil, failure != .missingFile, base != nil || failure != .schemaMismatch else { return nil }
            value = draft.value
        case .ours, .editedOverDeletion:
            // The app's edit over a deletion restores the value, so an edit is not lost to a delete.
            value = draft.value
        case .deletedOverEdit:
            // A relationship made again outlives a removal: see `merge(using:)`.
            if entry.table == Database.Relationship.table { return nil }
            value = nil
        case .merge:
            guard let ours: Data = draft.value, let stored: Data = self.value else {
                preconditionFailure("An inserted or updated row has a value.")
            }
            // Merged even when the two are equal: both sides making the same change to a `Mergeable` value, such as
            // adding one like each, adds up. A draft is never an echo of the row it saves over. Favoring ours settles
            // every conflict with the draft's side instead of throwing.
            value = try merge(ours, stored, from: ancestor, using: entry, in: directory)
            if let assets: Database.Assets = Database.Assets(of: entry, in: directory), let theirs, base == nil {
                let awaited: Set<String> = assets.awaited(ours, stored, from: ancestor).intersection(assets.awaited(ours, theirs, from: ancestor))
                if !awaited.isEmpty { awaiting = try Self.replacing(awaited, of: theirs, with: ancestor) }
            }
            if value == stored { return nil }
            merged = true
        }

        // A value written as the app encoded it is valid by construction, and its key was made from its own id. A merged
        // or completed one, now or as the draft last followed a save, must still read as the app's type, by its schema,
        // with this row's id, or the app would write data it cannot read back. Whether the schema models the value whole
        // decides the stamp.
        var describes: Bool = true
        let isMerged: Bool = merged || (draft.schema == Self.merged && !carried)
        if isMerged || carried, let value {
            let json: JSONRepresentation
            do { json = try decoder.decode(JSONRepresentation.self, from: value) } catch { throw Database.Failure.schemaMismatch }
            // The other side may have added or removed fields the type does not model.
            let read: (reads: Bool, readsEveryKey: Bool) = entry.json.reading(json)
            guard read.reads, entry.identity.matches(json, id: id) else { throw Database.Failure.schemaMismatch }
            // A completed draft holds the fields just carried, which the type does not read, so it is never stamped.
            describes = isMerged && read.readsEveryKey
        }
        // Stamped only once the value's own id is known to be this row's key: a stamped row is read without either check.
        var written: Database.Row = self
        written.schema = describes ? entry.id : nil

        written.modified = draft.modified
        written.failure = nil
        // Writing over a merge with the server that failed settles it as the app chose, or it would fail again.
        // One that waits for a file goes on waiting: the app may not know yet, and what the other device added would be lost.
        if failure != nil, failure != .missingFile { written.base = nil }
        // Ours only while it differs from the server's version; nothing of its own is in sync, and needs no base.
        // `theirs` is not its version now when that could not be read, so even an equal value is a change to upload.
        written.ours = value == theirs && failure != .invalidData ? nil : (value ?? Self.tombstone)
        if written.ours == nil { written.base = nil }
        if let awaiting, written.ours != nil {
            written.base = awaiting
            written.failure = .missingFile
        }
        return written
    }

    /// This draft made from `stored`, the container's row now, or nil when it no longer changes anything: what
    /// ``Context/refresh()`` leaves in its place.
    ///
    ///     let rebased: Database.Row? = try draft.rebased(onto: stored, using: schema)   // nil: drop the draft
    ///
    /// The value is the one saving the draft now would write, merged by ``merging(_:using:in:)``, and `base` becomes the
    /// value of `stored`, so the draft holds the same change against the newer version, and a deletion is still one. A merge that
    /// fails leaves the draft as it was made and stamps why.
    /// - Throws: An error decoding or encoding the JSONB being merged.
    func rebased(onto stored: Database.Row?, using entry: Database.Schema, in directory: URL?) throws -> Database.Row? {
        // A missing row merges as a deletion, as when saving.
        let current: Database.Row = stored ?? Database.Row(id: id, schema: nil, modified: modified)
        // A draft of the value as it was is kept only as the app's answer to why that is stuck, which its save gives.
        if current.failure != nil, value == base, value == current.value { return self }
        var draft: Database.Row = self
        do {
            guard let written: Database.Row = try current.merging(self, using: entry, in: directory) else { return nil }
            // Its save leaves the merge to wait for the server's file, which this would forget.
            guard written.failure != .missingFile else { return self }
            draft.ours = written.value ?? Self.tombstone
            draft.base = current.value
            draft.schema = written.value != nil && written.schema == nil ? Self.merged : (current.value == nil ? nil : current.schema)
            draft.failure = nil
        } catch let failure as Database.Failure {
            draft.failure = failure
        }
        return draft
    }
}

extension Database.Row {
    /// Whether `model`, a value decoded from a row, is that row's own: its `id`, read through its type, so computed ids
    /// and coding keys count, is the row's key `id`. A type that is not `Identifiable` has no id to check.
    static func matches(_ model: Any, id: ID) -> Bool {
        guard let record: any Identifiable = model as? any Identifiable else { return true }
        guard let key: any Encodable = record.id as? any Encodable else { return false }
        return (try? ID(id: key)) == id
    }

    /// Whether `bytes` hold an id other than this row's key where `entry`'s type writes it, as a server's version naming
    /// another record does. Bytes that are not JSON, or a type whose id has no path, are not a mismatch of ids.
    private func mismatches(_ bytes: Data, using entry: Database.Schema) -> Bool {
        guard let json: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: bytes) else { return false }
        return !entry.identity.matches(json, id: id)
    }

    /// Whether the server's version names another record, which no save changes until the server sends the right one.
    func isAnother(using entry: Database.Schema) -> Bool {
        guard failure == .schemaMismatch, let theirs else { return false }
        return mismatches(theirs, using: entry)
    }

    /// Whether the row must be settled before `entry`'s type reads it: stamped with another schema or none, waiting
    /// to merge, or failed. Any other row is read without a check.
    private func needsResolution(using entry: Database.Schema) -> Bool {
        schema != entry.id || needsMerge || failure != nil
    }

    /// The stored row's value as `type`, settled in memory without writing anything, or nil when deleted, unreadable,
    /// or another record's. A draft keeps its checkout in `base`, so a context decodes drafts directly instead.
    func read<T: Codable>(_ type: T.Type, using entry: Database.Schema, in directory: URL?) -> T? {
        guard needsResolution(using: entry) else { return try? decode(type, assetsDirectory: directory) }
        return resolve(as: type, using: entry, in: directory).value
    }

    /// The row settled as `type` reads it, and its value: a merge the server left waiting is made, and the value is
    /// checked to decode as `type` with the row's own id, then stamped when the type reads every field. A failure is
    /// stamped on the row instead, keeping the edit made here and its ancestor. Nothing is written: the caller does.
    ///
    /// The type has the last word: a stamped row is checked too, as the schema that stamped it knows neither what the type's
    /// own `init(from:)` refuses nor an id that no field is.
    func resolve<T: Codable>(
        as type: T.Type, using entry: Database.Schema, in directory: URL?
    ) -> (row: Self, value: T?) {
        resolve(using: entry, in: directory, reading: { (bytes: Data, counts: Bool) throws -> (value: T, readsEveryKey: Bool) in
            let decoder: JSONBDecoder = JSONBDecoder(assetsDirectory: directory)
            return counts ? try decoder.decode(type, checking: bytes) : (value: try decoder.decode(type, from: bytes), readsEveryKey: true)
        }, matches: { (value: T) -> Bool in Self.matches(value, id: id) }, unsettled: { () -> T? in try? decode(type, assetsDirectory: directory) })
    }

    /// The row settled as ``resolve(as:using:in:)`` settles it, for a writer or a checkout that needs only its bytes: a
    /// row already settled is returned as it is. The value is checked by `entry`'s schema and identity, so neither
    /// needs the type, and whatever runs this, such as a session's download, need not be where the type may be used.
    func resolved(using entry: Database.Schema, in directory: URL?) -> Self {
        guard needsResolution(using: entry) else { return self }
        return resolve(using: entry, in: directory, reading: { (bytes: Data, counts: Bool) throws -> (value: JSONRepresentation, readsEveryKey: Bool) in
            let json: JSONRepresentation = try JSONBDecoder().decode(JSONRepresentation.self, from: bytes)
            let read: (reads: Bool, readsEveryKey: Bool) = entry.json.reading(json)
            guard read.reads else { throw Database.Failure.schemaMismatch }
            return (value: json, readsEveryKey: !counts || read.readsEveryKey)
        }, matches: { (json: JSONRepresentation) -> Bool in entry.identity.matches(json, id: id) }, unsettled: { () -> JSONRepresentation? in nil }).row
    }

    /// The row settled, and its value as `read` reads it: `read` is given the bytes and whether to count the keys it
    /// reads, `matches` tells whether what it read has the row's own id, and `unsettled` reads the row as it was, for a
    /// merge that cannot be made.
    private func resolve<Value>(
        using entry: Database.Schema,
        in directory: URL?,
        reading read: (Data, Bool) throws -> (value: Value, readsEveryKey: Bool),
        matches: (Value) -> Bool,
        unsettled: () -> Value?
    ) -> (row: Self, value: Value?) {
        var row: Database.Row = self
        if needsMerge {
            // A version naming another record would merge its fields into this one under this id.
            if [theirs, base].contains(where: { (bytes: Data?) -> Bool in
                guard let bytes, bytes != Self.tombstone else { return false }
                return mismatches(bytes, using: entry)
            }) {
                row.failure = .schemaMismatch
                return (row, unsettled())
            }
            do throws(Database.Failure) { try row.merge(using: entry, in: directory) }
            catch { row.failure = error }
        }
        guard let bytes: Data = row.value else { return (row, nil) }
        do {
            // An unknown field requires preserving the original document on the next edit.
            let isStamped: Bool = row.schema == entry.id
            let checked: (value: Value, readsEveryKey: Bool) = try read(bytes, !isStamped)
            guard matches(checked.value) else { throw Database.Failure.schemaMismatch }
            // Stamped only once the value's own id is this row's key: a stamped row is read without either check.
            if isStamped || checked.readsEveryKey { row.schema = entry.id }
            if !row.needsMerge, row.failure == .schemaMismatch { row.failure = nil }
            return (row, checked.value)
        } catch {
            // An unreadable merge must never replace a readable local edit or lose its ancestor.
            if needsMerge, row.value != value {
                row = self
                row.failure = .schemaMismatch
                return (row, unsettled())
            }
            row.schema = nil
            // Broken whatever the type is what the row says already.
            if row.failure != .invalidData { row.failure = .schemaMismatch }
            return (row, nil)
        }
    }

    /// Settles a merge the server left waiting, ``needsMerge``: merges `ours` with `theirs` from `base` as `entry`'s type does,
    /// this device winning each conflict, so the row is ready to upload.
    ///
    ///     try merge(using: entry)
    ///
    /// Only ``resolve(as:using:in:)`` merges, as a download, which has no type, cannot: the merge waits for a
    /// context that knows it. Each side's change is measured against `base`, the server's
    /// version `ours` was made from:
    ///
    /// | Here | On the server | Outcome |
    /// |---|---|---|
    /// | unmodified | any | The server's version: `ours` clears. |
    /// | any | unmodified | `ours` as it is. |
    /// | deleted | deleted | Both deleted: `ours` clears. |
    /// | updated | deleted | ``Database/Failure/deletedOnServer``, so an edit is not lost to a delete. |
    /// | deleted | updated | `ours` as it is: a deletion stays one. |
    /// | updated | updated | Three-way merge from `base`. |
    /// | inserted | inserted | Two-way merge, as both created the id: `base` is a ``tombstone``. |
    ///
    /// A relationship is the exception: one made again on either side outlives the other's removal.
    ///
    /// The resolver validates the candidate before accepting it. Failure leaves the versions intact.
    private mutating func merge(using entry: Database.Schema, in directory: URL?) throws(Database.Failure) {
        guard let base else { return }
        let isRelationship: Bool = entry.table == Database.Relationship.table
        let ancestor: Data? = base == Self.tombstone ? nil : base
        let previous: Data? = value
        // What the server did since `ours` was made: the same four answers as `status`, against the same ancestor.
        let theirChange: Status = Status(ancestor: ancestor, value: theirs)

        let merged: Data?
        switch Outcome(ours: status, theirs: theirChange) {
        case .theirs:
            merged = theirs
        case .ours:
            merged = value
        case .editedOverDeletion:
            // A server's deletion stops an edit made here, for the app to restore it or let it go.
            // A relationship made again there or here outlives a removal, as there is nothing in it for the app to settle.
            guard isRelationship else { throw .deletedOnServer }
            merged = value
        case .deletedOverEdit:
            merged = isRelationship ? theirs : nil
        case .merge:
            guard let ours: Data = value, let theirs: Data = theirs else {
                preconditionFailure("An inserted or updated side has a value.")
            }
            // Merging without a file would lose what the server's side added to it, so the versions wait for it.
            guard Database.Assets(of: entry, in: directory)?.awaited(ours, theirs, from: ancestor).isEmpty ?? true else { throw .missingFile }
            guard let encoded: Data = try? merge(ours, theirs, from: ancestor, using: entry, in: directory) else { throw .serverMergeConflict }
            merged = encoded
        }

        // Ours only while it differs from the server's version; nothing of its own is in sync.
        ours = merged == theirs ? nil : (merged ?? Self.tombstone)
        self.base = nil
        // A file that was gone when the app saved is still the app's to answer for.
        if failure != .missingFile { failure = nil }
        // The schema described the value before; a new one is checked when it is read or saved.
        if value != previous { schema = nil }
    }
}

extension Database.Row {
    /// The stamp that tells how `entry`'s type reads the value: its id when it reads every field, otherwise ``Database/Schema/stamp(isRead:)``.
    /// What only the type can tell is not part of it: see ``resolve(as:using:in:)``.
    func stamp(using entry: Database.Schema) -> UUID {
        guard schema != entry.id, let value else { return entry.id }
        guard let json: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: value) else { return entry.stamp(isRead: false) }
        let read: (reads: Bool, readsEveryKey: Bool) = entry.json.reading(json)
        guard read.reads, entry.identity.matches(json, id: id) else { return entry.stamp(isRead: false) }
        return read.readsEveryKey ? entry.id : entry.stamp(isRead: true)
    }

    /// Whether a schema stamp on the row holds: unstamped by `entry`, deleted, or a value that decodes as its type,
    /// whose every field the type reads, and whose own id is the row's key. A stamped row is read without these
    /// checks, so debug builds assert this wherever a row is written. What only the type can tell is not among them: see
    /// ``resolve(as:using:in:)``.
    func stampHolds(using entry: Database.Schema) -> Bool {
        guard schema == entry.id, let value else { return true }
        guard let json: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: value) else { return false }
        let read: (reads: Bool, readsEveryKey: Bool) = entry.json.reading(json)
        return read.reads && read.readsEveryKey && entry.identity.matches(json, id: id)
    }
}
