public import Foundation
public import Versioning

extension Database {
    /// One stored value as a server sends or receives it, whatever its type, independent of how the database stores it.
    ///
    /// A server turns a snapshot into the record its service keeps, and a record it fetches into a snapshot. It reads the
    /// value in whichever form suits it, and only that form is made:
    ///
    ///     let fields: JSONRepresentation? = try snapshot.value         // by key, as a `CKRecord` takes them
    ///     let text: String? = try snapshot.value?.description          // JSON text, as an HTTP body takes it
    ///     let book: BookRequest = try snapshot.decode()                // a type of the server's own
    ///
    /// A relationship made with `@Reference` or `@References` has no form of its own. It is a snapshot as any value is, which
    /// ``isRelationship`` tells apart and which decodes as a ``Relationship``. The snapshots of the values it relates never
    /// mention it.
    public struct Snapshot: Sendable {
        /// The name of the value's type, without its module: `"Book"`, or `"Order.Line"` for a nested type.
        public let type: String
        /// The value's id as JSON: `.string("n1")`, `.number("42")`, or a `UUID` in uppercase, as Swift writes it.
        public let id: JSONRepresentation
        /// The server's metadata for a version, such as an ETag or a `CKRecord`'s system fields. For an upload, the version the
        /// change was made from, which the server must still hold for the change to be saved, or nil to create the value.
        public let tag: Data?
        /// The files of the value's assets, by property. Empty for an upload until the database stores assets.
        public let assets: [String: URL]
        /// The value as JSONB, or nil for a deletion.
        private let document: Data?
        /// The server's version stored beside an upload, and its tag.
        private let stored: (document: Data, tag: Data?)?
        /// The upload this is, which its answer names; nil for a server's version.
        let pending: Row.Upload?

        private init(type: String, id: JSONRepresentation, tag: Data?, assets: [String: URL] = [:], document: Data?, stored: (document: Data, tag: Data?)? = nil, pending: Row.Upload? = nil) {
            self.type = type
            self.id = id
            self.tag = tag
            self.assets = assets
            self.document = document
            self.stored = stored
            self.pending = pending
        }

        /// The upload that `row`, of the table `type`, has in flight, as ``Context/fetchPending(type:limit:)`` hands it out: what
        /// was sent, which the row's value may have moved past since. Nil when none is.
        init?(type: String, row: Row) {
            guard let upload: Row.Upload = row.upload else { return nil }
            self.init(type: type, id: row.id, tag: upload.expected, document: upload.sent == Row.tombstone ? nil : upload.sent,
                      stored: row.theirs.map { (theirs: Data) -> (document: Data, tag: Data?) in (document: theirs, tag: row.tag) }, pending: upload)
        }

        /// The server's version of a value, by its fields, or its deletion when `value` is nil.
        ///
        ///     try Database.Snapshot(type: "Book", id: .number("7"), value: .object(fields), tag: etag)
        ///
        /// Many services write a `UUID` in lowercase, which is another id here. Make its id from the `UUID` itself:
        /// `try JSONRepresentation(uuid)`.
        /// - Parameters:
        ///   - tag: What the server needs to tell this version from the next, handed back with the next upload. Empty for a
        ///     server that keeps none.
        ///   - assets: The downloaded files of the value's assets, by property.
        /// - Throws: `EncodingError` when `value` holds a number that is not one in JSON.
        public init(type: String, id: JSONRepresentation, value: JSONRepresentation?, tag: Data, assets: [String: URL] = [:]) throws {
            self.init(type: type, id: id, tag: tag, assets: assets, document: try value.map { (value: JSONRepresentation) throws -> Data in try JSONBEncoder().encode(value) })
        }

        /// The server's version of a value, as JSON text, which is read once and never made into fields.
        /// - Throws: `DecodingError` when `json` is not JSON.
        public init(type: String, id: JSONRepresentation, json: String, tag: Data, assets: [String: URL] = [:]) throws {
            self.init(type: type, id: id, tag: tag, assets: assets, document: try JSONBEncoder().encode(parsing: json))
        }

        /// The server's version of `value`, of a type the app stores or a ``Relationship``, whose type and id are its own.
        ///
        ///     let author: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann)
        ///     try Database.Snapshot(author, tag: etag)
        ///
        /// The relationships of `value` are not in it, as they never are.
        /// - Throws: `EncodingError` when `value` or its id does not encode as JSON.
        public init<T: Codable & Identifiable>(_ value: T, tag: Data, assets: [String: URL] = [:]) throws where T.ID: Codable {
            self.init(type: Database.tableName(for: T.self), id: try JSONRepresentation(id: value.id), tag: tag, assets: assets, document: try JSONBEncoder().encode(value))
        }

        /// Whether the value was deleted, so there is none to read.
        public var isDeleted: Bool { document == nil }

        /// Whether this is a ``Relationship``, or the deletion of one, and not a value of the app's.
        public var isRelationship: Bool { type == Relationship.table }

        /// The value as JSON, every field included, ones this version of the app does not know among them, or nil for a deletion.
        /// Read afresh each time.
        /// - Throws: `DecodingError` when what is stored is not valid.
        public var value: JSONRepresentation? {
            get throws {
                try document.map { (document: Data) throws -> JSONRepresentation in try JSONBDecoder().decode(JSONRepresentation.self, from: document) }
            }
        }

        /// Decodes the value as `type`, which need not be the one the app stores, without making its ``value`` first.
        ///
        ///     let relationship: Database.Relationship = try snapshot.decode()
        ///
        /// A `Date` is read as the seconds since 2001 the app's own are stored as.
        /// - Throws: `DecodingError.valueNotFound` for a deletion, or the decoder's error.
        public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
            guard let document else {
                throw DecodingError.valueNotFound(type, .init(codingPath: [], debugDescription: "The \(self.type) \(id) is deleted."))
            }
            return try JSONBDecoder().decode(type, from: document)
        }

        /// For an upload, the server's version stored here, with its own tag, such as to send only what changed. Nil when there is
        /// none, and for a server's version.
        ///
        /// A deletion has no value, so this is what tells a server which values a deleted ``Relationship`` was between:
        ///
        ///     if snapshot.isRelationship, snapshot.isDeleted, let relationship: Database.Relationship = try snapshot.theirs?.decode() { … }
        ///
        /// It is the version ``tag`` names, unless a later one arrived while the upload waited for its answer.
        public var theirs: Snapshot? {
            stored.map { (stored: (document: Data, tag: Data?)) -> Snapshot in Snapshot(type: type, id: id, tag: stored.tag, document: stored.document) }
        }

        /// For an upload, the key the server keeps with the version it saves: one sent again after a lost answer has the same key,
        /// so the server answers it as it did, and saves nothing twice. Nil for a server's version.
        public var upload: UUID? { pending?.key }
    }
}
