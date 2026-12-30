#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import Database
import Foundation
import Synchronization
import Testing

/// One file opened twice, as an app and its extension do, each with its own database: what reads a value the other saved is told, and no other.
@MainActor @Suite struct OtherProcessTests {
    typealias Watch = MainContextTests.Watch
    typealias Author = LiveListTests.Author
    typealias Book = LiveListTests.Book

    private func turn() async { await MainContextTests().turn() }

    /// Runs `body` with the app's database and the extension's, both on one new file.
    private func play(_ body: (_ app: Database, _ widget: Database) async throws -> Void) async throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix)) } }
        let app: Database = try Database(at: url)
        app.mainContext.insert([Note(id: "n1", title: "One"), Note(id: "n2", title: "Two")])
        try await app.mainContext.save()
        await turn()
        try await body(app, Database(at: url))
    }

    /// Whether the file keeps what each save changes, as `database` sees it.
    private func keeps(_ database: Database) -> Bool { database.connection.withLock { (connection: inout Database.Connection) -> Bool in connection.log.last != nil } }

    @Test func theFirstSaveTellsAllAndTheNextOnlyWhatReadsTheValue() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            let context: Database.Context = app.mainContext
            func watches() throws -> (first: [Watch], others: [Watch]) {
                for _: Int in 0..<2 { _ = context.fetch(Note.self, sortedBy: [SortDescriptor(\.id)]) }
                return (first: [try Watch { _ = context.fetch(Note.self, id: "n1") }, try Watch { _ = context.fetch(Note.self, sortedBy: [SortDescriptor(\.id)]) }],
                        others: [try Watch { _ = context.fetch(Note.self, id: "n2") }, try Watch { _ = context.fetchCount(Note.self) }, try Watch { _ = context.hasChanges }])
            }
            // Its own saves are none of it, and a file one process saves to keeps nothing.
            app.followOthers()
            #expect(!keeps(app))
            for (round, title): (Int, String) in ["First", "Second", "Third", "Fourth"].enumerated() {
                let (first, others): ([Watch], [Watch]) = try watches()
                widget.mainContext.insert(Note(id: "n1", title: title))
                try await widget.mainContext.save()
                app.followOthers()
                await turn()
                #expect(first.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
                // The app has the file keep them from the first on, and the extension once it has seen that.
                // There, where the file tells of a save, the extension may have seen it before its next one.
                if round != 1 { #expect(others.contains { (watch: Watch) -> Bool in watch.isTold } == (round == 0)) }
                #expect(context.fetch(Note.self, id: "n1")?.title == title)
                widget.followOthers()
                #expect(keeps(app) && keeps(widget))
            }
            // Nothing since, so no one is told.
            let (first, others): ([Watch], [Watch]) = try watches()
            app.followOthers()
            await turn()
            #expect(!(first + others).contains { (watch: Watch) -> Bool in watch.isTold })
        }
    }

    /// The main context's drafts follow the save, keeping the app's edits, as they follow one of its own process.
    @Test func aDraftMergesWithIt() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            app.mainContext.insert(Note(id: "n1", title: "One", body: "Mine"))
            widget.mainContext.insert(Note(id: "n1", title: "Theirs"))
            try await widget.mainContext.save()
            app.followOthers()
            await turn()
            #expect(app.mainContext.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Theirs", body: "Mine"))
        }
    }

    /// Saves of both that cross are neither missed nor taken for one's own.
    @Test func savesThatCrossAreAllTold() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            try start(app, widget)
            await turn()
            let n1: Watch = try Watch { _ = app.mainContext.fetch(Note.self, id: "n1") }
            let n2: Watch = try Watch { _ = app.mainContext.fetch(Note.self, id: "n2") }
            let n3: Watch = try Watch { _ = app.mainContext.fetch(Note.self, id: "n3") }
            widget.mainContext.insert(Note(id: "n1", title: "Theirs"))
            try await widget.mainContext.save()
            // Before the app looks.
            app.mainContext.insert(Note(id: "n4", title: "Mine"))
            try await app.mainContext.save()
            widget.mainContext.insert(Note(id: "n2", title: "Theirs"))
            try await widget.mainContext.save()
            app.followOthers()
            await turn()
            #expect(n1.isTold && n2.isTold && !n3.isTold)
        }
    }

    /// An app suspended for long finds more saves than the file keeps, so all it shows may have changed.
    @Test func moreSavesThanTheFileKeepsTellAll() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            try start(app, widget)
            await turn()
            let n2: Watch = try Watch { _ = app.mainContext.fetch(Note.self, id: "n2") }
            for number: Int in 0..<120 {
                widget.mainContext.insert(Note(id: "n1", title: "Title \(number)"))
                try await widget.mainContext.save()
            }
            app.followOthers()
            await turn()
            #if !canImport(Darwin)
            // There the app may have looked in between, as it is told at once.
            #expect(n2.isTold)
            #endif
            let kept: Int64 = try app.connection.withLock { (connection: inout Database.Connection) throws -> Int64 in
                let count: OpaquePointer = try connection.statement(#"SELECT count(*) FROM main."_changes""#)
                defer { sqlite3_reset(count) }
                try connection.step(count)
                return sqlite3_column_int64(count, 0)
            }
            #expect(kept == 100)
        }
    }

    /// Both have seen a save of the other, so the file keeps what each changes.
    private func start(_ app: Database, _ widget: Database) throws {
        widget.mainContext.insert(Note(id: "n9", title: "Start"))
        try widget.mainContext.save()
        app.followOthers()
        widget.followOthers()
        app.followOthers()
        #expect(keeps(app) && keeps(widget))
    }

    /// A save made before the extension knows that the file keeps them is told too, beside one made after.
    @Test func aSaveTheFileDoesNotNameIsTold() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            widget.mainContext.insert(Note(id: "n9", title: "Start"))
            try await widget.mainContext.save()
            app.followOthers()
            await turn()
            let n1: Watch = try Watch { _ = app.mainContext.fetch(Note.self, id: "n1") }
            widget.mainContext.insert(Note(id: "n1", title: "Before"))
            try await widget.mainContext.save()
            widget.followOthers()
            widget.mainContext.insert(Note(id: "n2", title: "After"))
            try await widget.mainContext.save()
            app.followOthers()
            await turn()
            #expect(n1.isTold)
        }
    }

    /// Random saves of both, against reads of every kind in the app: each was told whenever what it shows changed.
    @Test func noReadMissesASaveOfAnotherProcess() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            let (ours, theirs): (Database.Context, Database.Context) = (app.mainContext, widget.mainContext)
            func book(_ id: Int) -> Book { Book(id: id, title: ["a", "b", "c"].randomElement()!, rank: Int.random(in: 0..<30), isDone: .random()) }
            ours.insert((0..<12).map(book))
            ours.insert([Author(id: 0, name: "Ann", city: "x"), Author(id: 1, name: "Bob", city: "y")])
            try await ours.save()
            try widget.learn(Author.self, Book.self)
            await turn()
            let reads: [(name: String, fetch: () -> [String])] = LiveListTests.reads(in: ours) + [
                (name: "by id", fetch: { () -> [String] in (0..<14).map { (id: Int) -> String in "\(String(describing: ours.fetch(Book.self, id: id)))" } }),
                (name: "author", fetch: { () -> [String] in (0..<14).map { (id: Int) -> String in ours.fetch(Book.self, id: id).flatMap { (book: Book) -> Author? in ours.fetch(book.author) }?.name ?? "-" } }),
                (name: "count", fetch: { () -> [String] in ["\(ours.fetchCount(Book.self))"] }),
            ]
            for round: Int in 0..<60 {
                let before: [(shown: [String], watch: Watch)] = try reads.map { (read: (name: String, fetch: () -> [String])) throws -> (shown: [String], watch: Watch) in
                    var shown: [String] = []
                    let watch: Watch = try Watch { shown = read.fetch() }
                    return (shown: shown, watch: watch)
                }
                for _: Int in 0..<Int.random(in: 1...3) {
                    let context: Database.Context = Int.random(in: 0..<3) == 0 ? ours : theirs
                    let id: Int = Int.random(in: 0..<14)
                    switch (Int.random(in: 0..<6), context.fetch(Book.self, id: id)) {
                    case (0, _): context.delete(Book.self, id: id)
                    case (1...2, let held?): context.insert(Author(id: Int.random(in: 0..<2), name: ["Ann", "Bob"].randomElement()!, city: "x"), into: held.author)
                    default: context.insert(book(id))
                    }
                    try await context.save()
                    if .random() { widget.followOthers() }
                }
                app.followOthers()
                await turn()
                await turn()
                for (index, read): (Int, (name: String, fetch: () -> [String])) in reads.enumerated() {
                    let now: (shown: [String], found: [String]) = LiveListTests.read(in: ours, read.fetch)
                    #expect(now.shown == now.found, "\(read.name), round \(round)")
                    #expect(before[index].watch.isTold || now.found == before[index].shown, "\(read.name) was not told, round \(round)")
                }
            }
        }
    }

    /// One that finds the other saving waits for it.
    @Test nonisolated func savesAtTheSameMomentBothLand() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix)) } }
        let databases: [Database] = [try Database(at: url), try Database(at: url)]
        let failures: Mutex<[String]> = Mutex([])
        DispatchQueue.concurrentPerform(iterations: 2) { (index: Int) -> Void in
            let context: Database.Context = Database.Context(databases[index])
            for number: Int in 0..<300 {
                context.insert(Note(id: "n\(index)", title: "\(number)"))
                do { try context.save() } catch { failures.withLock { (failures: inout [String]) -> Void in failures.append("\(error)") } }
                if number % 10 == 0 { databases[index].followOthers() }
            }
        }
        #expect(failures.withLock { (failures: inout [String]) -> [String] in failures }.isEmpty)
        // An optimized build may let go of them before the fetch is done.
        withExtendedLifetime(databases) { #expect(databases[0].mainContext.fetch(Note.self).map(\.title) == ["299", "299"]) }
    }

    /// An app and its extension that start together both make the file.
    @Test nonisolated func aNewFileOpensTwiceAtTheSameMoment() throws {
        let failures: Mutex<[String]> = Mutex([])
        for _: Int in 0..<40 {
            let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
            defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix)) } }
            DispatchQueue.concurrentPerform(iterations: 2) { (_: Int) -> Void in
                do { _ = try Database(at: url) } catch { failures.withLock { (failures: inout [String]) -> Void in failures.append("\(error)") } }
            }
        }
        #expect(failures.withLock { (failures: inout [String]) -> [String] in failures }.isEmpty)
    }

    #if canImport(Darwin)
    /// The file itself tells of the save.
    @Test func theFileTellsOfTheSave() async throws {
        try await play { (app: Database, widget: Database) async throws -> Void in
            for title: String in ["First", "Second"] {
                let watch: Watch = try Watch { _ = app.mainContext.fetch(Note.self, id: "n1") }
                widget.mainContext.insert(Note(id: "n1", title: title))
                try await widget.mainContext.save()
                for _: Int in 0..<200 where !watch.isTold { try await Task.sleep(for: .milliseconds(10)) }
                #expect(watch.isTold && app.mainContext.fetch(Note.self, id: "n1")?.title == title)
            }
        }
    }
    #endif
}
