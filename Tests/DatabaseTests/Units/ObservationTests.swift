@testable import Database
import Foundation
import Observation
import Synchronization
import Testing
import Versioning

/// What a context tells whoever observes the values read through it, as a SwiftUI view's `body` does. On the main
/// thread, as views are: a change made on another thread is told twice, the second time later.
@MainActor @Suite struct ObservationTests {
    /// Whether what `read` reads has changed since, as a view that called it would be told.
    final class Watch: Sendable {
        private let told: Atomic<Bool> = Atomic(false)
        var isTold: Bool { told.load(ordering: .sequentiallyConsistent) }

        init(_ read: () throws -> Void) throws {
            // Observation takes no reading that throws.
            try withObservationTracking { Result { try read() } } onChange: { [weak self] in self?.told.store(true, ordering: .sequentiallyConsistent) }.get()
        }
    }

    @Test func everyReadIsToldOfAnInsertAndADelete() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let reads: [@Sendable () throws -> Void] = [
            { _ = try context.fetch(Note.self, id: "n1") },
            { _ = try context.fetch(Note.self) },
            { _ = try context.fetchCount(Note.self) },
            { _ = try context.failure(of: Note.self, id: "n1") },
            { _ = try context.failures(of: Note.self) },
            { _ = try context.refresh(Note.self, id: "n1") },
        ]
        for read: @Sendable () throws -> Void in reads {
            let inserted: Watch = try Watch(read)
            #expect(!inserted.isTold)
            context.insert(Note(id: "n1", title: "Title"))
            #expect(inserted.isTold)
            let deleted: Watch = try Watch(read)
            context.delete(Note.self, id: "n1")
            #expect(deleted.isTold)
        }
    }

    @Test func anotherTypeIsNotTold() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let people: Watch = try Watch { _ = try context.fetch(Person.self) }
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        #expect(!people.isTold)
        context.insert(DatabaseTests.person)
        #expect(people.isTold)
    }

    @Test func aValueReadByIDIsToldOnlyOfItsOwnChanges() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        // Ids share signals, and hash differently in each run: take a second one that does not share the first's.
        let slot: Int = Database.Signals.slot(of: .string("n1"))
        let apart: String = try #require((2..<100).map { (index: Int) -> String in "n\(index)" }.first { (id: String) -> Bool in Database.Signals.slot(of: .string(id)) != slot })
        for id: String in ["n1", apart] { context.insert(Note(id: id, title: "Title")) }
        try context.save()
        func watch(_ id: String) throws -> Watch { try Watch { _ = try context.fetch(Note.self, id: id) } }

        var (first, second): (Watch, Watch) = (try watch("n1"), try watch(apart))
        context.insert(Note(id: "n1", title: "Drafted"))
        #expect(first.isTold && !second.isTold)
        (first, second) = (try watch("n1"), try watch(apart))
        other.insert(Note(id: apart, title: "Saved elsewhere"))
        try other.save()
        #expect(!first.isTold && second.isTold)
        // A rollback, a refresh and a save that merges each tell of the drafts they touch.
        (first, second) = (try watch("n1"), try watch(apart))
        context.rollback()
        #expect(first.isTold)
        (first, second) = (try watch("n1"), try watch(apart))
        context.insert(Note(id: "n1", title: "Title", body: "Mine"))
        other.insert(Note(id: "n1", title: "Theirs"))
        try other.save()
        first = try watch("n1")
        try context.refresh()
        #expect(first.isTold && !second.isTold)
    }

    @Test func aSaveReachesEveryContextAndADraftOnlyItsOwn() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        let elsewhere: Watch = try Watch { _ = try other.fetch(Note.self) }
        context.insert(Note(id: "n1", title: "Title"))
        #expect(!elsewhere.isTold)
        let here: Watch = try Watch { _ = try context.fetch(Note.self) }
        try context.save()
        #expect(elsewhere.isTold)
        #expect(here.isTold)
        #expect(try other.fetch(Note.self, id: "n1")?.title == "Title")

        // A save that writes nothing tells the others nothing.
        let again: Watch = try Watch { _ = try other.fetch(Note.self) }
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        #expect(!again.isTold)
    }

    @Test func aFailedSaveTellsOnlyThatTheDraftIsStuck() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        context.delete(Note.self, id: "n1")
        other.insert(Note(id: "n1", title: "Edited"))
        try other.save()
        let here: Watch = try Watch { _ = try context.failures(of: Note.self) }
        let elsewhere: Watch = try Watch { _ = try other.fetch(Note.self) }
        let changes: Watch = try Watch { _ = context.hasChanges }
        #expect(throws: Database.Failure.localMergeConflict) { try context.save() }
        #expect(here.isTold)
        #expect(!elsewhere.isTold)
        #expect(!changes.isTold)
    }

    @Test func refreshAndRollbackTellTheirOwnContext() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        context.insert(Note(id: "n1", title: "Title", body: "Mine"))
        other.insert(Note(id: "n1", title: "Theirs"))
        try other.save()

        let refreshed: Watch = try Watch { _ = try context.fetch(Note.self, id: "n1") }
        let elsewhere: Watch = try Watch { _ = try other.fetch(Note.self, id: "n1") }
        try context.refresh()
        #expect(refreshed.isTold)
        // Nothing moved since, so refreshing again tells no one.
        let settled: Watch = try Watch { _ = try context.fetch(Note.self, id: "n1") }
        try context.refresh()
        #expect(!settled.isTold)
        context.rollback()
        #expect(settled.isTold)
        #expect(!elsewhere.isTold)
    }

    @Test func hasChangesIsToldOnlyWhenItMayMove() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let first: Watch = try Watch { _ = context.hasChanges }
        _ = try context.fetch(Note.self)
        #expect(!first.isTold)
        context.insert(Note(id: "n1", title: "Title"))
        #expect(first.isTold)
        // Typing on changes the note, not whether there is anything to save.
        let second: Watch = try Watch { _ = context.hasChanges }
        context.insert(Note(id: "n1", title: "Titles"))
        #expect(!second.isTold)
        try context.save()
        #expect(second.isTold)
    }

    @Test func whatTheServerSendsIsTold() throws {
        let database: Database = try Database()
        let inbox: Database.Context = Database.Context(database)
        let shown: Watch = try Watch { _ = try database.mainContext.fetch(Note.self) }
        let received: Watch = try Watch { _ = try inbox.fetch(Note.self, id: "n1") }
        try inbox.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        #expect(received.isTold)
        #expect(!shown.isTold)
        try inbox.save()
        #expect(shown.isTold)
        // The same page again changes nothing.
        let again: Watch = try Watch { _ = try database.mainContext.fetch(Note.self) }
        try inbox.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        try inbox.save()
        #expect(!again.isTold)
    }

    /// An observer may read, and even write, the moment it is told: no lock is held then.
    @Test func anObserverMayUseTheContextAtOnce() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        let titles: Mutex<[String?]> = Mutex([])
        func watch(_ watched: Database.Context) {
            withObservationTracking { _ = try? watched.fetch(Note.self) } onChange: {
                let title: String? = try? watched.fetch(Note.self, id: "n1")?.title
                titles.withLock { (titles: inout [String?]) -> Void in titles.append(title) }
                watched.insert(DatabaseTests.person)
            }
        }
        watch(context)
        context.insert(Note(id: "n1", title: "Inserted"))
        watch(other)
        watch(context)
        try context.save()
        let seen: [String?] = titles.withLock { (titles: inout [String?]) -> [String?] in titles }
        #expect(seen == ["Inserted", "Inserted", "Inserted"])
    }

    @Test func aContextThatIsGoneIsForgotten() throws {
        let database: Database = try Database()
        for _ in 0..<100 { _ = try Database.Context(database).fetch(Note.self) }
        _ = database.mainContext
        let count: Int = database.observers.withLock { (observers: inout [Database.Observer]) -> Int in observers.count }
        #expect(count <= 2)
    }

    /// A save on another thread while a view's `body` runs, after it read: Observation is not listening yet, and the
    /// view must still hear of it.
    @Test func aSaveWhileAViewReadsIsNotMissed() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let told: Atomic<Bool> = Atomic(false)
        withObservationTracking {
            _ = try? context.fetch(Note.self)
            let saved: DispatchSemaphore = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                let background: Database.Context = Database.Context(database)
                background.insert(Note(id: "n1", title: "Title"))
                try? background.save()
                saved.signal()
            }
            saved.wait()
        } onChange: { told.store(true, ordering: .sequentiallyConsistent) }
        for _ in 0..<200 where !told.load(ordering: .sequentiallyConsistent) { try await Task.sleep(for: .milliseconds(5)) }
        let isTold: Bool = told.load(ordering: .sequentiallyConsistent)
        #expect(isTold)
        #expect(try context.fetch(Note.self).count == 1)
    }

    @Test func anObservationsSequenceFollowsAContext() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let counts: Observations<Int, Never> = Observations { (try? context.fetchCount(Note.self)) ?? -1 }
        var seen: [Int] = []
        for await count: Int in counts {
            seen.append(count)
            if count == 3 { break }
            context.insert(Note(id: "n\(count)", title: "Title"))
        }
        #expect(seen == [0, 1, 2, 3])
    }
}
