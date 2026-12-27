public import Foundation

extension Database {
    /// One change for a server to save: a book, author or relationship made, edited or deleted on this device.
    ///
    ///     switch upload.change {
    ///     case .insert(let json):          // POST json
    ///     case .update(let json, let tag): // PUT json, If-Match: tag
    ///     case .delete(let tag):           // DELETE, If-Match: tag
    ///     }
    ///
    /// Only the database makes one. What a value refers to is an upload of its own: see ``relationship``.
    public struct Upload: Sendable {
        /// What the server is to do with the value.
        ///
        /// The JSON is as `JSONEncoder` writes it, a `Date` as the seconds since 2001. It holds every field, ones this version of
        /// the app does not know among them. The tag is what the server gave with the version that is changed, such as an ETag
        /// or a `CKRecord`'s system fields. When the server holds another version by now, the change is a conflict.
        public enum Change: Hashable, Sendable {
            /// Save a value the server does not have.
            case insert(json: String)
            /// Save a new version of a value the server has.
            case update(json: String, tag: Data)
            /// Delete a value the server has.
            case delete(tag: Data)
        }

        /// An id for the server to save with the value. When its answer is lost, the same upload is sent again with the same key,
        /// so the server sees it already saved it and does not save it twice.
        public let key: UUID
        /// The name of the value's type, without its module: `"Book"`, or `"Order.Line"` for a nested type.
        public let type: String
        /// The value's id as text: a `String` as it is, a `UUID` as its `uuidString`, and any other id as JSON, such as `"7"`.
        public let id: String
        /// What the server is to do.
        public let change: Change
        /// The files of the value's `@Asset` properties that the server does not have yet, by property. Read or copy them before you answer.
        ///
        /// The JSON holds the name of each file, `"<value>/<checksum>.asset"`, also of those left out here, as the server has them: keep
        /// a file under its name, or beside the record until another takes its place. The same name always means the same bytes, so a file sent
        /// again may be skipped.
        public let assets: [String: URL]
        /// The relationship this saves or deletes, or nil for a value of the app's.
        ///
        ///     if let relationship: Database.Relationship = upload.relationship {
        ///         // Book E621's "author" is now Author 7, or no longer is for a .delete.
        ///     }
        ///
        /// A `@Reference` or `@References` is saved apart from the value it belongs to, whose upload never mentions it. A server
        /// may keep each as a record like any other, and never ask.
        public let relationship: Relationship?
        /// What the server's answer is recorded against: the id of the row, and what it has in flight.
        let pending: (id: Row.ID, upload: Row.Upload)

        /// What `row`, of the table `type`, has in flight, as ``Database/fetchPending(limit:excluding:)`` hands it out: what was sent,
        /// which the row's value may have moved past since, with its files in `assetsDirectory`. Nil when there is nothing to send.
        /// - Throws: `DecodingError` when what is stored is not valid.
        init?(type: String, row: Row, assetsDirectory: @autoclosure () -> URL? = nil) throws {
            guard let upload: Row.Upload = row.upload else { return nil }
            switch (try upload.json, upload.expected) {
            case (let json?, nil): change = .insert(json: json)
            case (let json?, let tag?): change = .update(json: json, tag: tag)
            case (nil, let tag?): change = .delete(tag: tag)
            // Never handed out: a value deleted before the server has it leaves nothing to upload.
            case (nil, nil): return nil
            }
            // A deletion says nothing of its value, so the version it deletes tells which values a relationship was between:
            // `base` once the server moved on, and `theirs` until then.
            let document: Data? = upload.sent == Row.tombstone ? row.base ?? row.theirs : upload.sent
            relationship = type == Relationship.table ? document.flatMap { (document: Data) -> Relationship? in try? JSONBDecoder().decode(Relationship.self, from: document) } : nil
            key = upload.key
            self.type = type
            id = row.id.text
            assets = row.unsentAssets(in: assetsDirectory())
            pending = (id: row.id, upload: upload)
        }
    }
}
