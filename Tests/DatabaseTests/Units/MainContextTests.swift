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

    /// A note is being edited here when the server sends another device's edit of it: the draft takes that edit under its
    /// own, before anything is saved, and saving then writes both.
    @Test func aServersChangeAppearsUnderADraft() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let inbox: Database.Context = Database.Context(database)
        try inbox.insert(json: #"{"id":"n1","title":"Trip","body":"Pack","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        try inbox.save()
        await turn()
        context.insert(Note(id: "n1", title: "Trip", body: "Pack boots"))
        let watch: Watch = try Watch { _ = try context.fetch(Note.self, id: "n1") }

        try inbox.insert(json: #"{"id":"n1","title":"Ski trip","body":"Pack","likes":2}"#, id: .string("n1"), tag: Data([2]), type: "Note")
        try inbox.save()
        await turn()
        #expect(watch.isTold)
        let merged: Note = Note(id: "n1", title: "Ski trip", body: "Pack boots", likes: 2)
        #expect(try context.fetch(Note.self, id: "n1") == merged)
        #expect(context.hasChanges)
        // Typing on starts from the merged note, and a second change from the server merges as the first did.
        context.insert(Note(id: "n1", title: "Ski trip", body: "Pack boots, skis", likes: 2))
        try inbox.insert(json: #"{"id":"n1","title":"Ski trip in May","body":"Pack","likes":2}"#, id: .string("n1"), tag: Data([3]), type: "Note")
        try inbox.save()
        await turn()
        let last: Note = Note(id: "n1", title: "Ski trip in May", body: "Pack boots, skis", likes: 2)
        #expect(try context.fetch(Note.self, id: "n1") == last)
        try context.save()
        #expect(try Database.Context(database).fetch(Note.self, id: "n1") == last)
    }

    @Test func everyReadIsToldOfASave() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        let reads: [@Sendable () throws -> Void] = [
            { _ = try context.fetch(Note.self, id: "n1") },
            { _ = try context.fetch(Note.self) },
            { _ = try context.fetchCount(Note.self) },
            { _ = try context.failure(of: Note.self, id: "n1") },
            { _ = try context.failures(of: Note.self) },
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

    @Test func onlyASaveIsTold() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        await turn()

        let here: Watch = try Watch { _ = try context.fetch(Note.self) }
        let elsewhere: Watch = try Watch { _ = try other.fetch(Note.self) }
        context.insert(Note(id: "n2", title: "A draft"))
        context.delete(Note.self, id: "n1")
        context.rollback()
        // Saves that write nothing: nothing waits, or what waits changes nothing.
        try context.save()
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

        var note: Note = try #require(try context.fetch(Note.self, id: "n1"))
        let saved: DispatchSemaphore = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let background: Database.Context = Database.Context(database)
            background.insert(Note(id: "n1", title: "B", body: "Body"))
            try? background.save()
            saved.signal()
        }
        saved.wait()
        note.body = "Mine, edited"
        context.insert(note)
        await turn()
        #expect(try context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "B", body: "Mine, edited"))
        #expect(try other.fetch(Note.self, id: "n1") == Note(id: "n1", title: "A", body: "Other"))
        try other.save()
        #expect(try other.fetch(Note.self, id: "n1") == Note(id: "n1", title: "B", body: "Other"))
    }

    /// A save on another thread while a view's `body` runs, after it read: Observation is not listening yet, and the
    /// view must still hear of it.
    @Test func aSaveWhileAViewReadsIsNotMissed() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let watch: Watch = try Watch {
            _ = try context.fetch(Note.self)
            let saved: DispatchSemaphore = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                let background: Database.Context = Database.Context(database)
                background.insert(Note(id: "n1", title: "Title"))
                try? background.save()
                saved.signal()
            }
            saved.wait()
        }
        await turn()
        #expect(watch.isTold)
        #expect(try context.fetch(Note.self).count == 1)
    }

    /// A deletion here of a value edited elsewhere cannot merge: it is known at once, before saving throws it.
    @Test func aConflictIsKnownBeforeSaving() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        context.delete(Note.self, id: "n1")
        let watch: Watch = try Watch { _ = try context.failures(of: Note.self) }
        other.insert(Note(id: "n1", title: "Edited"))
        try other.save()
        await turn()
        #expect(watch.isTold)
        #expect(try context.failures(of: Note.self) == ["n1": .localMergeConflict])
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
