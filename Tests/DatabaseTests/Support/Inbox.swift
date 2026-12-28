import Foundation
@testable import Database
import Synchronization

/// The least of a server: what it downloads and answers, kept until ``save()`` saves it as one batch, as
/// ``Database/Session/transaction(_:)`` does.
///
///     let inbox: Inbox = Inbox(database)
///     inbox.insert(json: text, id: "n1", tag: tag, type: "Note")
///     try inbox.save()
final class Inbox {
    let database: Database
    private var batch: Database.Batch = Database.Batch()

    init(_ database: Database) {
        self.database = database
    }

    /// Receives the server's version of the value with `id` in `type`'s table.
    func insert(json: String, id: Database.Row.ID, tag: Data, type: String) {
        batch.insert(json: json, type: type, id: id, tag: tag)
    }

    /// Receives the server's deletion of the value with `id`.
    func delete(id: Database.Row.ID, tag: Data, type: String) {
        batch.delete(type: type, id: id, tag: tag)
    }

    /// Receives `answer` to the upload of `row`, as ``Database/fetchPending(limit:excluding:)`` handed it out.
    func insert(_ answer: Database.Upload.Answer, for row: Database.Row, type: String) throws {
        guard let upload: Database.Upload = try Database.Upload(type: type, row: row) else { return }
        batch.insert(answer, for: upload)
    }

    /// Receives where the server's changes end, or that it no longer knows.
    func insert(token: Data?) {
        if let token { batch.insert(token: token) } else { batch.removeToken() }
    }

    /// Saves all of it, then lets the app's main context merge what it knows the types of, as ``Database/Context/sync()`` does.
    func save() throws {
        let arrived: [Database.Row.ID] = try database.save(batch)
        batch = Database.Batch()
        try database.main.withLock { (main: inout Database.Context?) -> Database.Context? in main }?.reconcile(arrived: arrived)
    }

    /// Drops all of it.
    func rollback() {
        batch = Database.Batch()
    }

    /// Receives and saves each of `versions` of the note with `id`, one after another. The first brings a note saved here with the same
    /// fields in sync, so that a later one is a change of the server's alone.
    static func receive(_ versions: String..., id: Database.Row.ID, in database: Database) throws {
        try database.learn(Note.self)
        for (index, json): (Int, String) in versions.enumerated() {
            let inbox: Inbox = Inbox(database)
            inbox.insert(json: json, id: id, tag: Data([UInt8(index + 1)]), type: "Note")
            try inbox.save()
        }
    }
}

extension Database {
    /// Lets the app's main context learn `types`, as using them does, and write the merges that waited for them.
    func learn<each T: Codable>(_ types: repeat (each T).Type) throws {
        repeat _ = mainContext.learn(each types)
        try mainContext.reconcile()
    }
}
