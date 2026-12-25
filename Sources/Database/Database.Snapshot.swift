public import Foundation
public import Versioning

extension Database {
    /// One value as a server sends or receives it: the book, author or relationship to save, or that was saved elsewhere.
    ///
    /// A server turns each snapshot it uploads into the record its service keeps:
    ///
    ///     guard case .object(let fields)? = snapshot.value else { return delete(snapshot.id) }
    ///     for (key, value) in fields { record[key] = … }
    ///
    /// and each record it downloads into a snapshot:
    ///
    ///     Database.Snapshot(type: "Book", id: .number("7"), value: ["id": 7, "title": "Emma"], tag: etag)
    ///
    /// JSON text is `snapshot.value?.description`, and `try JSONRepresentation(parsing: text)` reads it. A type of the server's
    /// own is `try snapshot.value?.decode(BookRequest.self)`.
    ///
    /// What one value refers to is a snapshot of its own: see ``relationship``.
    public struct Snapshot: Sendable {
        /// The name of the value's type, without its module: `"Book"`, or `"Order.Line"` for a nested type.
        public let type: String
        /// The value's id as JSON: `.string("n1")`, `.number("42")`, or a `UUID` in uppercase, as Swift writes it.
        public let id: JSONRepresentation
        /// The value, every field included, ones this version of the app does not know among them; nil when it was deleted.
        public let value: JSONRepresentation?
        /// For an upload, the value the server is known to have, such as to send only the fields that changed. Nil when it has
        /// none, and for a download.
        public let serverValue: JSONRepresentation?
        /// The server's own metadata for a version, such as an ETag or a `CKRecord`'s system fields. An upload has that of the
        /// version it changes, which the server must still hold for the change to be saved, or nil to create the value.
        public let tag: Data?
        /// The files of the value's assets, by property. Empty for an upload until the database stores assets.
        public let assets: [String: URL]
        /// The upload this is, which its answer names; nil for a download.
        let pending: Row.Upload?

        /// A value downloaded from the server, or its deletion when `value` is nil, or JSON's null.
        ///
        /// Many services write a `UUID` in lowercase, which is another id here. Make the id from the `UUID` itself:
        /// `try JSONRepresentation(uuid)`.
        /// - Parameters:
        ///   - tag: What the server needs to tell this version from the next, handed back with the next upload. Empty for a
        ///     server that keeps none.
        ///   - assets: The downloaded files of the value's assets, by property.
        public init(type: String, id: JSONRepresentation, value: JSONRepresentation?, tag: Data, assets: [String: URL] = [:]) {
            self.type = type
            self.id = id
            // No value is JSON's null, which is also what Swift makes of a `nil` it takes for a `JSONRepresentation`.
            self.value = value == .null ? Optional.none : value
            self.tag = tag
            self.assets = assets
            serverValue = nil
            pending = nil
        }

        /// A downloaded `value`, of a type the app stores or a ``Relationship``, whose type and id are its own.
        ///
        ///     let author: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann)
        ///     try Database.Snapshot(author, tag: etag)
        ///
        /// What `value` refers to is not in it, as it never is.
        /// - Throws: `EncodingError` when `value` or its id does not encode as JSON.
        public init<T: Codable & Identifiable>(_ value: T, tag: Data, assets: [String: URL] = [:]) throws where T.ID: Codable {
            self.init(type: Database.tableName(for: T.self), id: try JSONRepresentation(id: value.id), value: try JSONRepresentation(value), tag: tag, assets: assets)
        }

        /// The upload that `row`, of the table `type`, has in flight, as ``Context/fetchPending(type:limit:)`` hands it out: what
        /// was sent, which the row's value may have moved past since. Nil when none is.
        /// - Throws: `DecodingError` when what is stored is not valid.
        init?(type: String, row: Row) throws {
            guard let upload: Row.Upload = row.upload else { return nil }
            let decoder: JSONBDecoder = JSONBDecoder()
            self.type = type
            id = row.id
            // Spelled out, as `nil` in a ternary beside a `JSONRepresentation` is its `.null`.
            value = upload.sent == Row.tombstone ? Optional.none : try decoder.decode(JSONRepresentation.self, from: upload.sent)
            serverValue = try row.theirs.map { (theirs: Data) throws -> JSONRepresentation in try decoder.decode(JSONRepresentation.self, from: theirs) }
            tag = upload.expected
            assets = [:]
            pending = upload
        }

        /// Whether the value was deleted.
        public var isDeleted: Bool { value == nil }

        /// For an upload, an id the server saves with the value. When its answer is lost, the same upload is sent again with the
        /// same id, so the server sees it already saved it and does not save it twice. Nil for a download.
        public var uploadID: UUID? { pending?.key }

        /// The relationship this is, saved or deleted, or nil for a value of the app's.
        ///
        ///     if let relationship: Database.Relationship = snapshot.relationship {
        ///         // Book E621's "author" is now Author 7, or no longer is when snapshot.isDeleted.
        ///     }
        ///
        /// A `@Reference` or `@References` is saved apart from the value it belongs to, whose snapshot never mentions it. A server
        /// may keep each as a record like any other, and never ask.
        public var relationship: Relationship? {
            guard type == Relationship.table else { return nil }
            // A deletion has no value, so only what the server had tells which values it was between.
            return try? (value ?? serverValue)?.decode(Relationship.self)
        }
    }
}
