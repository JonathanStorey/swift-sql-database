#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// What a context learned of a type, applied to what a server's changes left waiting for it.
@Suite struct LearningTests {
    /// The app's context already knows the type when another connection, which knows none,
    /// brings in a new server version. The pending sum should become 3 + 2 + 1 = 6.
    private func withPendingMerge(_ exercise: (Database, SyncTests) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }
        let sync = SyncTests()
        let writer = try Database(at: url)
        try sync.download(sync.original, tag: 1, in: writer)
        var local = sync.original
        local.views.rawValue = 5
        try sync.edit(local, in: writer)
        let peer = try Database(at: url)
        var remote = sync.original
        remote.views.rawValue = 4
        try sync.download(remote, tag: 2, in: peer)
        #expect(try sync.stored(in: writer)?.needsMerge == true)
        try exercise(writer, sync)
    }

    @Test func aMergeThatFailsToCommitIsMadeAgain() throws {
        try withPendingMerge { writer, sync in
            writer.connection.withLock { connection in
                _ = sqlite3_commit_hook(connection.handle, { _ in 1 }, nil)
            }
            #expect(throws: DatabaseError.self) { try writer.learn(Person.self, SyncTests.Tally.self) }
            writer.connection.withLock { connection in
                _ = sqlite3_commit_hook(connection.handle, nil, nil)
            }
            #expect(try sync.stored(in: writer)?.needsMerge == true)
            try writer.learn(SyncTests.Tally.self)
            let settled = try #require(try sync.stored(in: writer))
            #expect(!settled.needsMerge)
            #expect(try settled.decode(SyncTests.Tally.self).views.rawValue == 6)
        }
    }

    @Test(arguments: [false, true])
    func savingAnotherRecordWritesTheMerge(download: Bool) throws {
        try withPendingMerge { writer, sync in
            var other = sync.original
            other.id = 2
            if download {
                try sync.download(other, tag: 3, in: writer)
            } else {
                try sync.edit(other, in: writer)
            }
            let settled = try #require(try sync.stored(in: writer))
            #expect(!settled.needsMerge)
            #expect(try settled.decode(SyncTests.Tally.self).views.rawValue == 6)
            #expect(try sync.pending(in: writer).count == (download ? 1 : 2))
        }
    }
}

extension LearningTests {
    /// A save that fails and rolls back leaves other contexts what they learned.
    @Test func anotherContextsFailureForgetsNothing() async throws {
        let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Scenarios.Editing.synced()
        try phone.learn()
        let stale: Database.Context = Database.Context(phone.database)
        stale.insert(Note(id: "n2", title: "Stale"))
        let server: Inbox = Inbox(phone.database)
        server.insert(json: #"{"id":"another"}"#, id: "n2", tag: Data([1]), type: "Note")
        try server.save()
        try phone.edit(note: "n1") { $0.title = "mine" }
        #expect(throws: Database.Failure.schemaMismatch) { try stale.save() }
        stale.rollback()
        try mac.edit(note: "n1") { $0.body = "remote" }
        try await mac.sync()
        try await phone.sync()
        #expect(try mac.server.note("n1")?.title == "mine")
        #expect(try phone.row("n1")?.needsMerge == false)
    }
}
