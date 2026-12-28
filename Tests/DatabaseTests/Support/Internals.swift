@testable import Database
import Foundation
import Synchronization

extension Database.Row {
    /// Whether the row holds a change the server has not seen: it was never uploaded, or it was edited since.
    var needsUpload: Bool { ours != nil }
}

extension PredicateSQL {
    /// `predicate` as SQL, by the types a context that has used `Input` knows.
    init<Input: Codable>(_ predicate: Predicate<Input>, on document: String, isPage: Bool = false) throws {
        var types: [String: Database.Schema] = [:]
        _ = types[Input.self]
        try self.init(predicate, on: document, isPage: isPage, types: types)
    }
}

extension Database.Context {
    /// Has every list and count fetched run its query the next time, for a test or a benchmark of the query itself.
    func forgetLists() { drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in drafts.followed.removeAll() } }
}
