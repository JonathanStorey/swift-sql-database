public import Foundation
import Versioning

extension Database {
    /// What a server downloaded, and its answers to uploads, saved together by ``Session/transaction(_:)``.
    ///
    /// Later changes to a value follow earlier ones, and an answer to an upload is taken before or after a download of the same
    /// value, as they were given.
    public struct Batch {
        /// One change, as ``Session`` makes it.
        enum Change {
            /// The server's version of a value, as JSONB, or its deletion for nil.
            case download(theirs: Data?, type: String, id: String, tag: Data)
            case answer(Upload.Answer, upload: Upload)
            case replacement(targets: [Relationship.End], property: String, source: Relationship.End, added: Date, tag: Data)
            /// Forgets the tag of one value, or for nil of every value, and the token.
            case removal((type: String, id: String)?)
        }

        /// The context that will save this.
        let context: Context
        private(set) var changes: [Change] = []
        /// The token to save with the last of the changes: nil for none given, `.some(nil)` to forget the saved one.
        private(set) var token: Data?? = nil

        init(_ context: Context) {
            self.context = context
        }

        // MARK: Downloads

        /// The server's version of a value, new to this device or not.
        ///
        ///     try batch.insert(json: #"{"id":7,"title":"Emma"}"#, type: "Book", id: "7", tag: etag)
        ///
        /// Many services write a `UUID` in lowercase, which is another id here: pass its `uuidString`.
        /// - Parameters:
        ///   - json: The value as `JSONDecoder` reads it by default, a `Date` in it as the seconds since 2001.
        ///   - type: The name of the value's type, as its ``Upload`` has it.
        ///   - id: The value's id as text, as its ``Upload`` has it.
        ///   - tag: What the server needs to tell this version from the next, handed back with the next upload, such as an ETag.
        ///     Empty for a server that keeps none.
        /// - Throws: `DecodingError` when `json` is not JSON, or a ``DatabaseError`` when it is `null` or `type` is no type's name.
        public mutating func insert(json: String, type: String, id: String, tag: Data) throws {
            try context.validate(type)
            let theirs: Data = try JSONBEncoder().encode(parsing: json)
            guard theirs != Row.tombstone else { throw DatabaseError.misuse("\(type) \(id) is null. Use delete(type:id:tag:) for a value the server deleted.") }
            changes.append(.download(theirs: theirs, type: type, id: id, tag: tag))
        }

        /// The server's version of a relationship, for one that keeps each as a record but not as its JSON. One that does not keep
        /// them as records replaces a property's with ``insert(_:replacing:of:added:tag:)``.
        ///
        ///     let author: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann, added: date)
        ///     try batch.insert(author, tag: etag)
        public mutating func insert(_ relationship: Relationship, tag: Data) throws {
            changes.append(.download(theirs: try JSONBEncoder().encode(relationship), type: Relationship.table, id: relationship.id.uuidString, tag: tag))
        }

        /// Everything a property of `source` refers to on the server, for one that keeps it as a column such as `author_id`.
        ///
        ///     let book: Database.Relationship.End = .init(type: "Book", id: row.id)
        ///     try batch.insert([.init(type: "Author", id: row.authorID)], replacing: "author", of: book, added: row.updated, tag: etag)
        ///
        /// What the server no longer lists is removed here, but not what was made on this device and is still to upload.
        /// - Parameters:
        ///   - targets: The values it refers to, in order: none, or one for a `@Reference`.
        ///   - property: The name of the property in the JSON of `source`, the side with no `from:`.
        ///   - added: When the server's list last changed. Where two devices gave one `@Reference` different values, the later wins.
        public mutating func insert(_ targets: [Relationship.End], replacing property: String, of source: Relationship.End, added: Date, tag: Data) throws {
            changes.append(.replacement(targets: targets, property: property, source: source, added: added, tag: tag))
        }

        /// The server's deletion of a value. One edited here meanwhile is kept, with a ``Failure/deletedOnServer``.
        public mutating func delete(type: String, id: String, tag: Data) throws {
            try context.validate(type)
            changes.append(.download(theirs: nil, type: type, id: id, tag: tag))
        }

        // MARK: Answers

        /// The server's answer to `upload`. One already answered is left as it is.
        public mutating func insert(_ answer: Upload.Answer, for upload: Upload) throws {
            changes.append(.answer(answer, upload: upload))
        }

        // MARK: Tokens and tags

        /// Where the server's changes end, for the next ``Session/token``. It is saved with the last change of this batch, never
        /// before.
        public mutating func insert(token: Data) {
            self.token = .some(token)
        }

        /// Forgets the token, so the next fetch starts from the beginning, as when a server says that its token expired.
        ///
        /// Values deleted on the server in the meantime stay here unless it still lists their deletions.
        public mutating func removeToken() {
            token = .some(nil)
        }

        /// Forgets what the server is known to have, tags and token both, as when all its data was reset. Every value here is new
        /// to it again and is uploaded, or merges with the server's own when that has one with its id.
        ///
        /// A deletion not uploaded yet is forgotten too, as there is no version left for it to delete.
        public mutating func removeTags() {
            // Any token before this belongs to what is forgotten.
            token = nil
            changes.append(.removal(nil))
        }

        /// Forgets that the server has one value, which is new to it again and is uploaded: for one that answers an update with
        /// "no such record" and never told of a deletion.
        public mutating func removeTag(type: String, id: String) throws {
            try context.validate(type)
            changes.append(.removal((type: type, id: id)))
        }
    }
}

extension Database.Upload {
    /// What a server did with an upload.
    public enum Answer: Hashable, Sendable {
        /// Saved, as the version `tag` names. Empty for a server that keeps none, or for a deletion that made none.
        case saved(tag: Data)
        /// Not saved, as the server has another version than the one the upload changes. The database fetches that version, merges
        /// and sends again.
        case conflict
        /// Refused for good, such as `.recordTooLarge`. The app sees why, and it is not sent again until the value changes.
        ///
        /// A server that cannot be reached refused nothing: throw that error instead.
        case refused(Database.Failure)
    }
}
