extension Database {
    /// Why a row is stuck: a failure that outlives the call that met it, kept on the row so the app can show it
    /// beside that row. Stored by raw value in the row's `failure` column.
    ///
    /// Failures of the database itself, such as a disk error, are not about one row and are thrown as
    /// ``DatabaseError`` instead.
    public enum Failure: String, Error, Sendable {
        // MARK: Commit (draft to disk)

        /// The draft and the disk row both changed the same property, so swift-versioning could not merge them.
        case localMergeConflict
        /// The file of an `@Asset` property was gone when the value was saved, such as one the app moved or deleted. The property keeps the
        /// file it had, or none, and everything else is saved. It uploads once the app saves the value again, with another file or as it is.
        ///
        /// Or the server named a file and did not send it. The property reads as nil, and the failure goes once the file arrives. When the
        /// file must merge with one saved here, the value stays as it is here until then, or until the app saves it again.
        case missingFile

        // MARK: Reading the stored value

        /// The value, merged with the disk's, does not decode as the current type, so saving it would write data the
        /// app cannot read back.
        case schemaMismatch
        /// The stored value is broken whatever the app's type: an object with a key twice, or an identified array
        /// with an element id twice, or a server's version that is not JSON, beside which the last one that was is kept. An app
        /// update never reads it, so the app fetches the record again or writes a
        /// new value over it.
        case invalidData

        // MARK: Upload (disk to server)

        /// The server's newer version and the local change could not be merged.
        case serverMergeConflict
        /// The row was edited here but deleted on the server.
        case deletedOnServer
        /// The server allows no writes to this record, as in a read-only share.
        case permissionDenied
        /// The server rejected the value's contents.
        case serverValidationFailed
        /// The value exceeds the server's size limit for one record.
        case recordTooLarge
        /// The server refused the record for a reason of its own.
        case serverRejected

        // MARK: Download (server to disk)

        // A version from the server that is not JSON is `invalidData`.
    }
}
