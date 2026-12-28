@testable import Database
import Foundation
import Observation
import Synchronization
import Testing
import Versioning

/// What a save, from any context, does to the main one: its drafts merge with what was saved, and its observers are told.
/// On the main thread, as views are.
@MainActor @Suite struct MainContextTests {
    /// Whether anything observed as `read` ran has changed since, as a view that called it would be told.
    final class Watch: Sendable {
        private let told: Atomic<Bool> = Atomic(false)
        var isTold: Bool { told.load(ordering: .sequentiallyConsistent) }

        init(_ read: () throws -> Void) throws {
            // Observation takes no reading that throws.
            try withObservationTracking { Result { try read() } } onChange: { [weak self] in self?.told.store(true, ordering: .sequentiallyConsistent) }.get()
        }
    }

    /// Lets the main thread do what waits for it, such as merging a save.
    func turn() async { await withCheckedContinuation { (turned: CheckedContinuation<Void, Never>) -> Void in DispatchQueue.main.async { turned.resume() } } }

    /// Saves `note` through a context of its own on another thread, holding this one until it has.
    func save(_ note: Note, onAnotherThreadOf database: Database) {
        let saved: DispatchSemaphore = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let background: Database.Context = Database.Context(database)
            background.insert(note)
            try? background.save()
            saved.signal()
        }
        saved.wait()
    }

    /// A server's transaction outside of any sync, such as after a push, tells the main context as a save does.
    @Test func aServersTransactionTellsTheMainContext() async throws {
        let database: Database = try Database()
        func receive(_ json: String, tag: UInt8) throws {
            var batch: Database.Batch = Database.Batch()
            batch.insert(json: json, type: "Note", id: "n1", tag: Data([tag]))
            try database.save(batch)
        }
        try receive(#"{"id":"n1","title":"Trip","body":"","likes":0}"#, tag: 1)
        let context: Database.Context = database.mainContext
        context.insert(Note(id: "n1", title: "Ski trip"))
        let watch: Watch = try Watch { _ = context.fetch(Note.self, id: "n1") }
        try receive(#"{"id":"n1","title":"Trip","body":"Pack","likes":0}"#, tag: 2)
        await turn()
        #expect(watch.isTold)
        #expect(context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Ski trip", body: "Pack"))
        #expect(context.hasChanges)
    }

    /// A note is being edited here when the server sends another device's edit of it: the draft takes that edit under its
    /// own, before anything is saved, and saving then writes both.
    @Test func aServersChangeAppearsUnderADraft() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let inbox: Inbox = Inbox(database)
        inbox.insert(json: #"{"id":"n1","title":"Trip","body":"Pack","likes":0}"#, id: "n1", tag: Data([1]), type: "Note")
        try inbox.save()
        await turn()
        context.insert(Note(id: "n1", title: "Trip", body: "Pack boots"))
        let watch: Watch = try Watch { _ = context.fetch(Note.self, id: "n1") }

        inbox.insert(json: #"{"id":"n1","title":"Ski trip","body":"Pack","likes":2}"#, id: "n1", tag: Data([2]), type: "Note")
        try inbox.save()
        await turn()
        #expect(watch.isTold)
        let merged: Note = Note(id: "n1", title: "Ski trip", body: "Pack boots", likes: 2)
        #expect(context.fetch(Note.self, id: "n1") == merged)
        #expect(context.hasChanges)
        // Typing on starts from the merged note, and a second change from the server merges as the first did.
        context.insert(Note(id: "n1", title: "Ski trip", body: "Pack boots, skis", likes: 2))
        inbox.insert(json: #"{"id":"n1","title":"Ski trip in May","body":"Pack","likes":2}"#, id: "n1", tag: Data([3]), type: "Note")
        try inbox.save()
        await turn()
        let last: Note = Note(id: "n1", title: "Ski trip in May", body: "Pack boots, skis", likes: 2)
        #expect(context.fetch(Note.self, id: "n1") == last)
        try context.save()
        #expect(Database.Context(database).fetch(Note.self, id: "n1") == last)
    }

    @Test func everyReadIsToldOfASave() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        let reads: [@Sendable () throws -> Void] = [
            { _ = context.fetch(Note.self, id: "n1") },
            { _ = context.fetch(Note.self) },
            { _ = context.fetchCount(Note.self) },
            { _ = context.failure(of: Note.self, id: "n1") },
            { _ = context.failures(of: Note.self) },
            { _ = context.hasChanges },
        ]
        for (index, read): (Int, @Sendable () throws -> Void) in reads.enumerated() {
            let elsewhere: Watch = try Watch(read)
            other.insert(Note(id: "n1", title: "Elsewhere \(index)"))
            try other.save()
            await turn()
            #expect(elsewhere.isTold)
            let here: Watch = try Watch(read)
            context.insert(Note(id: "n1", title: "Here \(index)"))
            try context.save()
            await turn()
            #expect(here.isTold)
        }
    }

    /// Before one, only of values more or less, as `EditObservationTests` tests.
    @Test func aCountIsToldOfASaveAndNoEdit() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        await turn()

        let here: Watch = try Watch { _ = context.fetchCount(Note.self) }
        let elsewhere: Watch = try Watch { _ = other.fetchCount(Note.self) }
        context.insert(Note(id: "n1", title: "A draft"))
        // Saves that write nothing: nothing waits, or what waits changes nothing.
        try other.save()
        other.insert(Note(id: "n1", title: "Title"))
        try other.save()
        await turn()
        #expect(!here.isTold)
        // A context that is not the main one tells no one.
        other.insert(Note(id: "n1", title: "Edited"))
        try other.save()
        await turn()
        #expect(here.isTold)
        #expect(!elsewhere.isTold)
    }

    /// The main context's drafts merge only once the main thread is free, and any other context's only as it saves.
    @Test func aDraftNeverMovesUnderTheCodeThatEditsIt() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "A", body: "Body"))
        try context.save()
        context.insert(Note(id: "n1", title: "A", body: "Mine"))
        other.insert(Note(id: "n1", title: "A", body: "Other"))

        var note: Note = try #require(context.fetch(Note.self, id: "n1"))
        save(Note(id: "n1", title: "B", body: "Body"), onAnotherThreadOf: database)
        note.body = "Mine, edited"
        context.insert(note)
        await turn()
        #expect(context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "B", body: "Mine, edited"))
        #expect(other.fetch(Note.self, id: "n1") == Note(id: "n1", title: "A", body: "Other"))
        try other.save()
        #expect(other.fetch(Note.self, id: "n1") == Note(id: "n1", title: "B", body: "Other"))
    }

    /// A save on another thread while a view's `body` runs, after it read: Observation is not listening yet, and the
    /// view must still hear of it.
    @Test func aSaveWhileAViewReadsIsNotMissed() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let watch: Watch = try Watch {
            _ = context.fetch(Note.self)
            save(Note(id: "n1", title: "Title"), onAnotherThreadOf: database)
        }
        await turn()
        #expect(watch.isTold)
        #expect(context.fetch(Note.self).count == 1)
    }

    /// An edit here of a value that changed elsewhere to what the app cannot read does not merge: it is known at once, before saving throws it.
    @Test func aConflictIsKnownBeforeSaving() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        context.insert(Note(id: "n1", title: "Edited"))
        let watch: Watch = try Watch { _ = context.failures(of: Note.self) }
        try Inbox.receive(#"{"id":"n1","title":"Title","body":"","likes":0}"#, #"{"id":"n1","title":"Title","body":5,"likes":0}"#, id: "n1", in: database)
        await turn()
        #expect(watch.isTold)
        #expect(context.failures(of: Note.self) == ["n1": .schemaMismatch])
    }

    @Test func aDatabaseGoneBeforeItsMainContextMergesIsLetGo() async throws {
        weak var gone: Database?
        do {
            let database: Database = try Database()
            gone = database
            database.mainContext.insert(Note(id: "n1", title: "Draft"))
            let other: Database.Context = Database.Context(database)
            other.insert(Note(id: "n1", title: "Saved"))
            try other.save()
        }
        #expect(gone == nil)
        await turn()
    }
}
