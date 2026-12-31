@testable import Database
import Foundation
import Synchronization
import Testing
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// A save while another is under way, held by a second connection to the file, as another process has one.
@MainActor @Suite struct WaitingSaveTests {
    private let database: Database
    private let context: Database.Context
    private let other: OpaquePointer

    init() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        database = try Database(at: url)
        context = database.mainContext
        context.insert(Note(id: "note", title: "One"))
        try context.save()
        var handle: OpaquePointer?
        sqlite3_open(url.path, &handle)
        other = try #require(handle)
    }

    private func run(_ sql: String) { #expect(sqlite3_exec(other, sql, nil, nil, nil) == SQLITE_OK) }

    private var saved: String? { Database.Context(database).fetch(Note.self, id: "note")?.title }

    /// The main actor goes on, reads do not wait, and what is typed meanwhile is saved too.
    @Test func theThreadGoesOn() async throws {
        run("BEGIN IMMEDIATE")
        context.insert(Note(id: "note", title: "Two"))
        let saving: Task<Void, any Error> = Task { try await context.save() }
        for _: Int in 0..<10 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(context.fetch(Note.self, id: "note")?.title == "Two" && saved == "One")
        context.insert(Note(id: "note", title: "Typed meanwhile"))
        run("COMMIT")
        try await saving.value
        #expect(saved == "Typed meanwhile" && !context.hasChanges)
        sqlite3_close(other)
    }

    @Test func aCancelledSaveKeepsItsDrafts() async throws {
        run("BEGIN IMMEDIATE")
        context.insert(Note(id: "note", title: "Two"))
        let saving: Task<Void, any Error> = Task { try await context.save() }
        try await Task.sleep(for: .milliseconds(50))
        saving.cancel()
        await #expect(throws: CancellationError.self) { try await saving.value }
        #expect(context.hasChanges && context.fetch(Note.self, id: "note")?.title == "Two")
        run("COMMIT")
        try await context.save()
        #expect(saved == "Two")
        sqlite3_close(other)
    }

    /// As in a button: done on return with nothing in the way, later behind another save, and told what went wrong.
    @Test func aClosureHearsOfTheSave() async throws {
        var log: [String] = []
        func save() {
            context.save { (result: Result<Void, any Error>) in
                switch result {
                case .success: log.append("saved")
                case .failure(let error): log.append(error.localizedDescription)
                }
            }
            log.append("returned")
        }
        context.insert(Note(id: "note", title: "Two"))
        save()
        #expect(log == ["saved", "returned"] && saved == "Two")

        run("BEGIN IMMEDIATE")
        context.insert(Note(id: "note", title: "Three"))
        log = []
        save()
        try await Task.sleep(for: .milliseconds(60))
        #expect(log == ["returned"] && context.hasChanges)
        run("COMMIT")
        while log.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(log == ["returned", "saved"] && saved == "Three")

        // A look at what other processes saved, which this process's own saves bring too, is no save.
        func look() {
            let isLooking: DispatchSemaphore = DispatchSemaphore(value: 0)
            Thread.detachNewThread { [database] in
                database.connection.withLock { (_: inout Database.Connection) -> Void in
                    isLooking.signal()
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            isLooking.wait()
        }
        look()
        context.insert(Note(id: "note", title: "Four"))
        log = []
        save()
        #expect(log == ["saved", "returned"] && saved == "Four")

        try database.close()
        log = []
        save()
        #expect(log == ["The database is closed.", "returned"])
        sqlite3_close(other)
    }

    /// The one that tests use gives up after a second, and saves the next time.
    @Test func aPlainSaveGivesUp() throws {
        run("BEGIN IMMEDIATE")
        context.insert(Note(id: "note", title: "Two"))
        let start: ContinuousClock.Instant = .now
        #expect { try context.save() } throws: { ($0 as? DatabaseError)?.code == SQLITE_BUSY }
        #expect((.seconds(0.9)...(.seconds(3))).contains(ContinuousClock.now - start))
        run("COMMIT")
        try context.save()
        #expect(saved == "Two")
        sqlite3_close(other)
    }

    /// An import on another thread of this process.
    @Test func anImportInTheBackground() async throws {
        let database: Database = database
        let importing: Task<Void, any Error> = Task.detached {
            let background: Database.Context = Database.Context(database)
            background.insert((0..<3_000).map { (index: Int) -> Note in Note(id: "\(index)", title: "Imported") })
            try await background.save()
        }
        context.insert(Note(id: "note", title: "Two"))
        try await context.save()
        try await importing.value
        #expect(saved == "Two" && context.fetchCount(Note.self) == 3_001)
        sqlite3_close(other)
    }
}
