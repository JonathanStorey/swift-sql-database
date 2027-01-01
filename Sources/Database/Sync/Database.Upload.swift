public import Foundation

extension Database {
    /// A change for a server to save.
    ///
    ///     switch upload.change {
    ///     case .insert(let json):             // POST json
    ///     case .update(let json, let tag):    // PUT json, If-Match: tag
    ///     case .delete(let tag):              // DELETE, If-Match: tag
    ///     }
    ///
    /// Get uploads from ``Session/uploads(limit:)``, and answer each one with ``Batch/insert(_:for:)``.
    public struct Upload: Sendable {
        /// The action for the server to take.
        ///
        /// JSON is in the format that `JSONEncoder` writes by default, with dates as seconds since 2001. It includes every stored field, even
        /// those that this version of the app doesn't recognize.
        ///
        /// A tag identifies the version that was changed. If the server now has a different version, answer with ``Answer/conflict``.
        public enum Change: Hashable, Sendable {
            /// Save a value that the server doesn't have.
            case insert(json: String)
            /// Save a new version of a value that the server has.
            case update(json: String, tag: Data)
            /// Delete a value that the server has.
            case delete(tag: Data)
        }

        /// An identifier that stays the same when an upload is sent again.
        ///
        /// Store it with the value, so that your server can recognize a change it has already saved.
        public let key: UUID
        /// The name of the value's type, such as `"Book"`, or `"Order.Line"` for a nested type.
        public let type: String
        /// The value's id as text.
        ///
        /// A `String` is used as it is, a `UUID` as its `uuidString`, and any other id as JSON, such as `"7"`.
        public let id: String
        /// The action for the server to take.
        public let change: Change
        /// The files of the value's ``Asset`` properties that the server doesn't have yet, by property name.
        ///
        /// Read or copy each file before you answer the upload. The JSON contains the name of every file, such as
        /// `"<value>/<checksum>.asset.jpg"`. Files with the same name have the same contents, so you can skip one that the server already has.
        public let assets: [String: URL]
        /// The relationship that this upload saves or deletes, or nil if it's for one of your app's values.
        ///
        ///     if let relationship: Database.Relationship = upload.relationship {
        ///         // relationship.source, .property and .target describe the connection.
        ///     }
        ///
        /// Your server can store a relationship as a record like any other. Use this property to store it as a column instead.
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
            id = row.id
            assets = row.unsentAssets(in: assetsDirectory())
            pending = (id: row.id, upload: upload)
        }
    }
}
