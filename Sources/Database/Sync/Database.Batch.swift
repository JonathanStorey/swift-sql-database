public import Foundation
import Versioning

extension Database {
    /// What a server downloaded, and its answers to uploads, saved together by ``Session/transaction(_:)``.
    ///
    /// Nothing here throws for one record's sake, so that none holds up the rest: what is wrong with one is a ``Failure`` on its
    /// row, kept as text, which the app reads with ``Context/failures(of:)``.
    ///
    /// Later changes to a value follow earlier ones, and an answer to an upload is taken before or after a download of the same
    /// value, as they were given.
    public struct Batch {
        /// One change, as ``Session`` makes it.
        enum Change {
            /// The server's version of a value, as JSONB, its deletion for nil, or why it cannot be read, with the files that came with it.
            case download(Result<Data?, Failure>, type: String, id: String, tag: Data, assets: [String: URL] = [:])
            case answer(Upload.Answer, upload: Upload)
            case replacement(targets: [Relationship.End], property: String, source: Relationship.End, timestamp: Timestamp, tag: Data)
            /// Forgets the tag of one value, or for nil of every value, and the token.
            case removal((type: String, id: String)?)
        }

        private(set) var changes: [Change] = []
        /// The token to save with the last of the changes: nil for none given, `.some(nil)` to forget the saved one.
        private(set) var token: Data?? = nil

        // MARK: Downloads

        /// The server's version of a value, new to this device or not.
        ///
        ///     batch.insert(json: #"{"id":7,"title":"Emma"}"#, type: "Book", id: "7", tag: etag)
        ///
        /// Many services write a `UUID` in lowercase, which is another id here: pass its `uuidString`.
        ///
        /// Text that is not JSON leaves the value as it was, with a ``Failure/invalidData``, until the server has a new version or the
        /// app saves the value again.
        /// - Parameters:
        ///   - json: The value as `JSONDecoder` reads it by default, a `Date` in it as the seconds since 2001.
        ///   - type: The name of the value's type, as its ``Upload`` has it.
        ///   - id: The value's id as text, as its ``Upload`` has it.
        ///   - tag: What the server needs to tell this version from the next, handed back with the next upload, such as an ETag.
        ///     Empty for a server that keeps none.
        ///   - assets: The files of its `@Asset` properties, by property, as its ``Upload`` had them. Each is copied, so a temporary one may go
        ///     once ``Session/transaction(_:)`` returns. Give those that ``Session/hasAsset(_:)`` does not find, or all. A value whose file is
        ///     neither given nor here is saved, with a ``Failure/missingFile`` until a later call for it gives the file.
        public mutating func insert(json: String, type: String, id: String, tag: Data, assets: [String: URL] = [:]) {
            let theirs: Data? = try? JSONBEncoder().encode(parsing: json)
            // `null` is no value, nor the deletion that `delete(type:id:tag:)` is.
            let isValue: Bool = theirs != nil && theirs != Row.tombstone
            changes.append(.download(isValue ? .success(theirs) : .failure(.invalidData), type: type, id: id, tag: tag, assets: assets))
        }

        /// The server's version of a relationship, for one that keeps each as a record but not as its JSON. One that does not keep
        /// them as records replaces a property's with ``insert(_:replacing:of:timestamp:tag:)``.
        ///
        ///     let author: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann, timestamp: timestamp)
        ///     batch.insert(author, tag: etag)
        public mutating func insert(_ relationship: Relationship, tag: Data) {
            let theirs: Data? = try? JSONBEncoder().encode(relationship)
            changes.append(.download(theirs == nil ? .failure(.invalidData) : .success(theirs), type: Relationship.table, id: relationship.id.uuidString, tag: tag))
        }

        /// Everything a property of `source` refers to on the server, for one that keeps it as a column such as `author_id`.
        ///
        ///     let book: Database.Relationship.End = .init(type: "Book", id: row.id)
        ///     batch.insert([.init(type: "Author", id: row.authorID)], replacing: "author", of: book, timestamp: row.timestamp, tag: etag)
        ///
        /// What the server no longer lists is removed here, but not what was made on this device and is still to upload.
        /// - Parameters:
        ///   - targets: The values it refers to, in order: none, or one for a `@Reference`. Give each property with each version of
        ///     `source`, also one that refers to nothing, or what it referred to before stays here.
        ///   - property: The name of the property in the JSON of `source`, the side with no `from:`.
        ///   - timestamp: The latest of the relationships uploaded for this property, which the server keeps with the column, as a `UUID` or text.
        ///     Where two devices gave one `@Reference` different values, the later wins.
        public mutating func insert(_ targets: [Relationship.End], replacing property: String, of source: Relationship.End, timestamp: Timestamp, tag: Data) {
            changes.append(.replacement(targets: targets, property: property, source: source, timestamp: timestamp, tag: tag))
        }

        /// The server's deletion of a value. One edited here meanwhile is kept, with a ``Failure/deletedOnServer``.
        public mutating func delete(type: String, id: String, tag: Data) {
            changes.append(.download(.success(nil), type: type, id: id, tag: tag))
        }

        // MARK: Answers

        /// The server's answer to `upload`. One already answered is left as it is.
        public mutating func insert(_ answer: Upload.Answer, for upload: Upload) {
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
        public mutating func removeTag(type: String, id: String) {
            changes.append(.removal((type: type, id: id)))
        }
    }
}

extension Database.Upload {
    /// What a server did with an upload.
    ///
    /// Any but the first two refuse it for good. The value stays as the app has it, with the ``Database/Failure`` of the same name
    /// for the app to show, and is sent again only once it changes. A server that cannot be reached refused nothing: throw that
    /// error, and the upload is sent again by the next ``Database/Context/sync()``.
    public enum Answer: Hashable, Sendable {
        /// Saved, as the version `tag` names. Empty for a server that keeps none, or for a deletion that made none.
        case saved(tag: Data)
        /// Not saved, as the server has another version than the one the upload changes. The database fetches that version, merges
        /// and sends again.
        case conflict
        /// The server allows no writes to this record.
        case permissionDenied
        /// The server does not accept what the value holds.
        case serverValidationFailed
        /// The value exceeds the server's size limit for one record.
        case recordTooLarge
        /// Refused for any other reason.
        case serverRejected

        /// Why the upload was refused, nil when it was not.
        var failure: Database.Failure? {
            switch self {
            case .saved, .conflict: nil
            case .permissionDenied: .permissionDenied
            case .serverValidationFailed: .serverValidationFailed
            case .recordTooLarge: .recordTooLarge
            case .serverRejected: .serverRejected
            }
        }
    }
}
