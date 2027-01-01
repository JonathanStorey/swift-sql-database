public import Foundation
import Versioning

extension Database {
    /// A group of changes from a server, which ``Session/transaction(_:)`` saves together.
    ///
    /// Add the values you downloaded, the server's answers to uploads and the new token. They're applied in the order you add them.
    ///
    /// A problem with one record doesn't affect the others. It's kept as a ``Failure`` of that value, which your app reads with
    /// ``Context/failures(of:)``.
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

        /// Adds the server's version of a value.
        ///
        ///     batch.insert(json: #"{"id":7,"title":"Emma"}"#, type: "Book", id: "7", tag: etag)
        ///
        /// If the text isn't valid JSON, the value keeps its current version and has the failure ``Failure/invalidData``.
        ///
        /// - Parameters:
        ///   - json: The value, in the format that `JSONDecoder` reads by default, with dates as seconds since 2001.
        ///   - type: The name of the value's type, as in ``Upload/type``.
        ///   - id: The value's id as text, as in ``Upload/id``. Pass a `UUID` as its `uuidString`, which is uppercase.
        ///   - tag: The server's identifier for this version, such as an ETag, or empty data if it has none.
        ///   - assets: The files of the value's ``Asset`` properties, by property name. Each file is copied. Leave out the files that
        ///     ``Session/hasAsset(_:)`` finds. If a file is neither here nor on the device, the value has the failure
        ///     ``Failure/missingFile`` until the file arrives.
        public mutating func insert(json: String, type: String, id: String, tag: Data, assets: [String: URL] = [:]) {
            let theirs: Data? = try? JSONBEncoder().encode(parsing: json)
            // `null` is no value, nor the deletion that `delete(type:id:tag:)` is.
            let isValue: Bool = theirs != nil && theirs != Row.tombstone
            changes.append(.download(isValue ? .success(theirs) : .failure(.invalidData), type: type, id: id, tag: tag, assets: assets))
        }

        /// Adds a relationship that the server stores as a record.
        ///
        ///     let author: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann, timestamp: timestamp)
        ///     batch.insert(author, tag: etag)
        ///
        /// If your server stores the JSON of the relationship, you can use ``insert(json:type:id:tag:assets:)`` instead. If it stores
        /// relationships as columns, use ``insert(_:replacing:of:timestamp:tag:)``.
        public mutating func insert(_ relationship: Relationship, tag: Data) {
            let theirs: Data? = try? JSONBEncoder().encode(relationship)
            changes.append(.download(theirs == nil ? .failure(.invalidData) : .success(theirs), type: Relationship.table, id: relationship.id.uuidString, tag: tag))
        }

        /// Replaces everything that a property refers to, for a server that stores relationships as columns such as `author_id`.
        ///
        ///     let book: Database.Relationship.End = .init(type: "Book", id: row.id)
        ///     batch.insert(
        ///         [.init(type: "Author", id: row.authorID)],
        ///         replacing: "author", of: book, timestamp: row.timestamp, tag: row.etag
        ///     )
        ///
        /// Call this for every relationship of each value you download, including empty ones. Relationships created on this device that
        /// haven't been uploaded yet are kept.
        ///
        /// - Parameters:
        ///   - targets: The related values, in order. Pass an empty array if there are none.
        ///   - property: The name of the property. When both types have a property for the relationship, use the one without `from:`.
        ///   - source: The value that the property belongs to.
        ///   - timestamp: The latest ``Relationship/timestamp`` uploaded for this property. Store it as a UUID or as text, because a rounded
        ///     date loses the order of relationships.
        ///   - tag: The server's identifier for this version, or empty data if it has none.
        public mutating func insert(_ targets: [Relationship.End], replacing property: String, of source: Relationship.End, timestamp: Timestamp, tag: Data) {
            changes.append(.replacement(targets: targets, property: property, source: source, timestamp: timestamp, tag: tag))
        }

        /// Adds the server's deletion of a value.
        ///
        /// A value that was edited on this device in the meantime is kept, and has the failure ``Failure/deletedOnServer``.
        public mutating func delete(type: String, id: String, tag: Data) {
            changes.append(.download(.success(nil), type: type, id: id, tag: tag))
        }

        // MARK: Answers

        /// Adds the server's answer to an upload.
        public mutating func insert(_ answer: Upload.Answer, for upload: Upload) {
            changes.append(.answer(answer, upload: upload))
        }

        // MARK: Tokens and tags

        /// Adds the token that marks the end of the downloaded changes.
        ///
        /// The next ``SyncableServer/fetchChanges(_:)`` reads it from ``Session/token``.
        public mutating func insert(token: Data) {
            self.token = .some(token)
        }

        /// Removes the token, so that the next sync downloads everything again.
        ///
        /// Use this when the server reports that the token has expired.
        public mutating func removeToken() {
            token = .some(nil)
        }

        /// Removes every tag and the token, so that every value is uploaded again.
        ///
        /// Use this when the server has lost all of its data. Values that the server still has are merged. Deletions that haven't been
        /// uploaded are forgotten.
        public mutating func removeTags() {
            // Any token before this belongs to what is forgotten.
            token = nil
            changes.append(.removal(nil))
        }

        /// Removes the tag of one value, so that it's uploaded again.
        ///
        /// Use this when the server answers an update by reporting that it has no such record.
        public mutating func removeTag(type: String, id: String) {
            changes.append(.removal((type: type, id: id)))
        }
    }
}

extension Database.Upload {
    /// The server's response to an upload.
    ///
    /// If the server can't be reached, throw an error instead of answering. The upload is sent again during the next
    /// ``Database/Context/sync()``.
    ///
    /// When the server refuses an upload, the value is kept on the device with the ``Database/Failure`` of the same name. It's sent again
    /// after your app inserts or changes it.
    public enum Answer: Hashable, Sendable {
        /// The server saved the change as the version that `tag` identifies.
        ///
        /// Use empty data if the server has no tags, or after a deletion.
        case saved(tag: Data)
        /// The server has a different version than the one that was changed.
        ///
        /// The database downloads that version, merges the two and uploads the result.
        case conflict
        /// The server doesn't allow changes to this value.
        case permissionDenied
        /// The server didn't accept the contents of the value.
        case serverValidationFailed
        /// The value is larger than the server allows.
        case recordTooLarge
        /// The server refused the value for another reason.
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
