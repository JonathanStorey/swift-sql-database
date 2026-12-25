public import Foundation
import Versioning

extension Database {
    /// One value as a server sends or receives it: the book, author or relationship to save, or that was saved elsewhere.
    ///
    /// A server turns each snapshot it uploads into what its service keeps, such as the body of a request or the fields of a
    /// record:
    ///
    ///     guard let json: String = snapshot.json else { return delete(snapshot.type, snapshot.id) }
    ///     request.httpBody = Data(json.utf8)
    ///
    /// and what it downloads into a snapshot:
    ///
    ///     Database.Snapshot(type: "Book", id: "7", json: #"{"id":7,"title":"Emma"}"#, tag: etag)
    ///
    /// What one value refers to is a snapshot of its own: see ``relationship``.
    public struct Snapshot: Sendable {
        /// The name of the value's type, without its module: `"Book"`, or `"Order.Line"` for a nested type.
        public let type: String
        /// The value's id as text: a `String` as it is, a `UUID` as its `uuidString`, and any other id as JSON, such as `"7"`.
        public let id: String
        /// The value as JSON, a `Date` in it as the seconds since 2001, as `JSONEncoder` writes both; nil when it was deleted.
        /// It holds every field, ones this version of the app does not know among them.
        public let json: String?
        /// For an upload, the JSON the server is known to have, such as to send only the fields that changed. Nil when it has
        /// none, and for a download.
        public let serverJSON: String?
        /// The server's own metadata for a version, such as an ETag or a `CKRecord`'s system fields. An upload has that of the
        /// version it changes, which the server must still hold for the change to be saved, or nil to create the value.
        public let tag: Data?
        /// The files of the value's assets, by property. Empty for an upload until the database stores assets.
        public let assets: [String: URL]
        /// The upload this is and its row's id, which its answer names; nil for a download.
        let pending: (id: Row.ID, upload: Row.Upload)?

        /// A value downloaded from the server, or its deletion when `json` is nil.
        ///
        /// Many services write a `UUID` in lowercase, which is another id here: pass its `uuidString`.
        /// - Parameters:
        ///   - tag: What the server needs to tell this version from the next, handed back with the next upload. Empty for a
        ///     server that keeps none.
        ///   - assets: The downloaded files of the value's assets, by property.
        public init(type: String, id: String, json: String?, tag: Data, assets: [String: URL] = [:]) {
            self.type = type
            self.id = id
            self.json = json
            self.tag = tag
            self.assets = assets
            serverJSON = nil
            pending = nil
        }

        /// A downloaded `relationship`, for a server that keeps it in a form of its own, such as a column of the book:
        ///
        ///     let author: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann)
        ///     try Database.Snapshot(author, tag: etag)
        ///
        /// - Throws: `EncodingError` when its date is not a finite number.
        public init(_ relationship: Relationship, tag: Data) throws {
            self.init(type: Relationship.table, id: relationship.id.uuidString, json: try JSONRepresentation(relationship).description, tag: tag)
        }

        /// The upload that `row`, of the table `type`, has in flight, as ``Context/fetchPending(type:limit:)`` hands it out: what
        /// was sent, which the row's value may have moved past since. Nil when none is.
        /// - Throws: `DecodingError` when what is stored is not valid.
        init?(type: String, row: Row) throws {
            guard let upload: Row.Upload = row.upload else { return nil }
            self.type = type
            id = row.id.text
            json = try upload.json
            serverJSON = try row.theirs.map { (theirs: Data) throws -> String in try JSONBDecoder().decode(JSONRepresentation.self, from: theirs).description }
            tag = upload.expected
            assets = [:]
            pending = (id: row.id, upload: upload)
        }

        /// Whether the value was deleted.
        public var isDeleted: Bool { json == nil }

        /// For an upload, an id the server saves with the value. When its answer is lost, the same upload is sent again with the
        /// same id, so the server sees it already saved it and does not save it twice. Nil for a download.
        public var uploadID: UUID? { pending?.upload.key }

        /// The relationship this is, saved or deleted, or nil for a value of the app's.
        ///
        ///     if let relationship: Database.Relationship = snapshot.relationship {
        ///         // Book E621's "author" is now Author 7, or no longer is when snapshot.isDeleted.
        ///     }
        ///
        /// A `@Reference` or `@References` is saved apart from the value it belongs to, whose snapshot never mentions it. A server
        /// may keep each as a record like any other, and never ask.
        public var relationship: Relationship? {
            // A deletion has no JSON, so only what the server had tells which values it was between.
            guard type == Relationship.table, let json: String = json ?? serverJSON else { return nil }
            return try? JSONDecoder().decode(Relationship.self, from: Data(json.utf8))
        }
    }
}
