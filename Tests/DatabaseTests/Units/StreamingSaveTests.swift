import Dispatch
import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

@Suite struct StreamingSaveTests {
    @Test func tokenFailureRollsBackMixedTablesAndRetryReplaysEveryRow() throws {
        let db = try Database()
        let inbox = Inbox(db)
        let reader = db.mainContext
        inbox.insert(token: Data([1]))
        try inbox.save()

        inbox.insert(json: #"{"id":"remote","title":"Remote","body":"","likes":0}"#,
                         id: .string("remote"), tag: Data([2]), type: "Note")
        inbox.insert(json: #"{"id":"other"}"#, id: .string("other"), tag: Data([2]), type: "Other")
        inbox.insert(token: Data([2]))
        func execute(_ sql: String) throws {
            try db.connection.withLock { connection in
                let code = sqlite3_exec(connection.handle, sql, nil, nil, nil)
                guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
            }
        }
        try execute("CREATE TEMP TRIGGER reject BEFORE UPDATE ON _server BEGIN SELECT RAISE(ABORT,'stop'); END")
        #expect(throws: DatabaseError.self) { try inbox.save() }
        #expect(reader.fetchCount(Note.self) == 0)
        #expect(try db.fetch(id: .string("other"), in: "Other") == nil)
        #expect(try reader.container.fetchToken() == Data([1]))

        try execute("DROP TRIGGER reject")
        try inbox.save()
        #expect(reader.fetch(Note.self).map(\.id).sorted() == ["remote"])
        #expect(try db.fetch(id: .string("other"), in: "Other")?.tag == Data([2]))
        #expect(try reader.container.fetchToken() == Data([2]))
        #expect(try db.fetchPending().isEmpty)
    }

    @Test func concurrentContextsCommitCompletePages() throws {
        let db = try Database()
        let writers = (0..<4).map { _ in Database.Context(db) }
        for (index, writer) in writers.enumerated() {
            for i in 0..<100 {
                writer.insert(Note(id: "\(index)-\(i)", title: "Page \(index)"))
            }
        }
        DispatchQueue.concurrentPerform(iterations: writers.count) { index in
            do { try writers[index].save() } catch { Issue.record(error) }
        }
        let ids = db.mainContext.fetch(Note.self).map(\.id)
        let expected = writers.indices.flatMap { index in (0..<100).map { "\(index)-\($0)" } }
        #expect(ids.sorted() == expected.sorted())
    }
}
