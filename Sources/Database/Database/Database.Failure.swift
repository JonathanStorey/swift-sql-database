public import Foundation

extension Database {
    /// The reason that one value can't be saved or synced.
    ///
    ///     if let failure: Database.Failure = context.failure(of: Note.self, id: note.id) {
    ///         // Show a message beside the note.
    ///     }
    ///
    /// A failure stays with its value, across launches, until it's resolved. Read it with ``Context/failure(of:id:)`` or
    /// ``Context/failures(of:)``. To resolve it, insert the value again to keep it, or delete it, and then save.
    ///
    /// Errors that affect the whole database are thrown as a ``DatabaseError`` instead.
    public enum Failure: String, Error, Sendable {
        // MARK: Commit (draft to disk)

        /// The file of an ``Asset`` property is missing.
        ///
        /// If the file was gone when the value was saved, the property keeps the file it had before, and everything else is saved. To
        /// resolve the failure, insert the value again, with another file or as it is.
        ///
        /// If a server listed a file that it didn't deliver, the property is nil, and the failure clears when the file arrives.
        case missingFile

        // MARK: Reading the stored value

        /// The value, merged with other changes, can't be decoded as its type.
        case schemaMismatch
        /// The stored value is damaged, or the server sent something that isn't valid JSON.
        case invalidData

        // MARK: Upload (disk to server)

        /// The server's version and the local change couldn't be merged.
        case serverMergeConflict
        /// The value was edited on this device and deleted on the server.
        case deletedOnServer
        /// The server doesn't allow changes to this value.
        case permissionDenied
        /// The server didn't accept the contents of the value.
        case serverValidationFailed
        /// The value is larger than the server allows.
        case recordTooLarge
        /// The server refused the value for another reason.
        case serverRejected
    }
}

extension Database.Failure: LocalizedError {
    /// A message to show beside the value, in English, which `localizedDescription` returns.
    public var errorDescription: String? {
        switch self {
        case .missingFile: "A file of this item is missing."
        case .schemaMismatch: "This item can't be read after combining its changes."
        case .invalidData: "The data of this item is damaged."
        case .serverMergeConflict: "Your changes to this item couldn't be combined with those on the server."
        case .deletedOnServer: "This item was deleted on the server after you changed it."
        case .permissionDenied: "You don't have permission to change this item."
        case .serverValidationFailed: "The server didn't accept the contents of this item."
        case .recordTooLarge: "This item is too large for the server."
        case .serverRejected: "The server refused this item."
        }
    }
}
